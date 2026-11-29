import gantry/config
import gantry/prepare
import gantry/support
import gantry_core/graph
import gantry_core/queue
import gantry_core/request
import gleam/dict
import gleam/list
import gleam/option
import gleam/string
import simplifile

const manifest =
  "{
  \"actions\": [{\"name\": \"vet\", \"argv\": [\"true\"], \"inputs\": [\"go.mod\"]}],
  \"suites\": [
    {\"name\": \"go\", \"language\": \"go\", \"argv\": [\"go\", \"test\", \"{unit}\"],
     \"after\": [\"vet\"]},
    {\"name\": \"gleam\", \"language\": \"gleam\", \"root\": \"app\",
     \"argv\": [\"sh\", \"-ec\", \"cd app && gleam test\"]}
  ],
  \"targets\": {\"check\": [\"go\", \"gleam\"], \"vet\": [\"vet\"]}
}"

/// Write files into the work clone, commit them, push `main`, and return
/// the commit.
fn commit(r: support.Remote, files: List(#(String, String))) -> String {
  list.each(files, fn(file) {
    let #(name, contents) = file
    let path = r.work <> "/" <> name
    let dir = string.split(path, "/") |> list.reverse |> list.drop(1)
    let assert Ok(Nil) =
      simplifile.create_directory_all(string.join(list.reverse(dir), "/"))
    let assert Ok(Nil) = simplifile.write(path, contents)
    support.git(r.work, ["add", name])
  })
  support.git(r.work, ["commit", "-q", "-m", "files"])
  support.git(r.work, ["push", "--quiet", r.remote, "main"])
  support.git(r.work, ["rev-parse", "HEAD"])
}

fn fixture() -> List(#(String, String)) {
  [
    #("gantry.json", manifest),
    #("go.mod", "module example.com/m\n\ngo 1.22\n"),
    #("util/util.go", "package util\n"),
    #("util/util_test.go", "package util\n\nimport \"testing\"\n"),
    #("api/api.go", "package api\n\nimport \"example.com/m/util\"\n"),
    #("api/api_test.go", "package api\n"),
    #("cli/cli_test.go", "package cli\n"),
    #("app/gleam.toml", "name = \"app\"\n"),
    #("app/src/app.gleam", "pub fn one() { 1 }\n"),
    #("app/src/app/other.gleam", "pub fn two() { 2 }\n"),
    #("app/test/app_test.gleam", "pub fn main() { Nil }\n"),
    #(
      "app/test/one_test.gleam",
      "import app\npub fn one_test() { app.one() }\n",
    ),
    #(
      "app/test/two_test.gleam",
      "import app/other\npub fn two_test() { other.two() }\n",
    ),
  ]
}

fn tasks(
  r: support.Remote,
  commit: String,
  target: String,
) -> dict.Dict(String, queue.Task) {
  let #(cfg, repo) =
    support.config_for(r, "owner/project", queue.Retention(200, 1000))
  let assert Ok(build) =
    request.build("b-" <> commit, "owner/project", commit, target, option.None)
  let assert Ok(tasks) = prepare.build(cfg, repo, build)
  list.map(tasks, fn(task) { #(task.action.name, task) }) |> dict.from_list
}

fn recipe(tasks: dict.Dict(String, queue.Task), name: String) -> String {
  let assert Ok(task) = dict.get(tasks, name)
  task.recipe
}

pub fn suites_expand_into_unit_actions_test() {
  let r = support.remote()
  let head = commit(r, fixture())
  let staged = tasks(r, head, "check")

  // The target names two suites, and the ordering edge pulls in `vet`.
  assert list.sort(dict.keys(staged), string.compare)
    == [
      "gleam.one_test", "gleam.two_test", "go.api", "go.cli", "go.util", "vet",
    ]
  let assert Ok(api) = dict.get(staged, "go.api")
  assert api.action.argv == ["go", "test", "./api"]
  assert api.action.inputs == ["api", "go.mod", "util/util.go"]
  assert api.action.after == ["vet"]
  let assert Ok(one) = dict.get(staged, "gleam.one_test")
  assert one.action.inputs
    == [
      "app/gleam.toml", "app/src/app.gleam", "app/test/app_test.gleam",
      "app/test/one_test.gleam",
    ]
}

pub fn an_edit_changes_only_the_units_that_reach_it_test() {
  let r = support.remote()
  let first = commit(r, fixture())
  let second =
    commit(r, [
      #("util/util.go", "package util\n\nfunc Changed() {}\n"),
      #("app/src/app/other.gleam", "pub fn two() { 3 }\n"),
      #("docs.md", "unrelated"),
    ])
  let before = tasks(r, first, "check")
  let after = tasks(r, second, "check")
  let moved =
    dict.keys(before)
    |> list.filter(fn(name) { recipe(before, name) != recipe(after, name) })
    |> list.sort(string.compare)

  // util and its importer api move, cli does not. Only the Gleam test that
  // imports the edited module moves.
  assert moved == ["gleam.two_test", "go.api", "go.util"]
}

pub fn a_target_without_suites_reads_no_tree_test() {
  let r = support.remote()
  let head =
    commit(r, [#("gantry.json", manifest), #("go.mod", "not a go.mod")])
  assert dict.keys(tasks(r, head, "vet")) == ["vet"]
}

pub fn a_widened_suite_runs_its_whole_root_test() {
  let r = support.remote()
  let head =
    commit(r, [
      #("gantry.json", manifest),
      #("go.mod", "module m\n\nreplace x => ../outside\n"),
      #("a/a_test.go", "package a\n"),
      #("app/gleam.toml", "name = \"app\"\n"),
    ])
  let staged = tasks(r, head, "check")
  let assert Ok(all) = dict.get(staged, "go._all")
  assert all.action.argv == ["go", "test", "./..."]
  assert all.action.inputs == ["."]
}

pub fn an_unchanged_unit_reuses_its_archive_and_survives_a_lost_one_test() {
  let r = support.remote()
  let first = commit(r, fixture())
  let second = commit(r, [#("util/util.go", "package util\n\nfunc B() {}\n")])
  let before = tasks(r, first, "check")
  let assert Ok(cli) = dict.get(before, "go.cli")

  // Losing the stored archive turns the note into a miss, and the archive
  // is rebuilt with the same bytes.
  let #(cfg, _) =
    support.config_for(r, "owner/project", queue.Retention(200, 1000))
  let assert Ok(Nil) =
    simplifile.delete(
      cfg.blobs <> "/objects/" <> queue.input_digest(cli.source),
    )
  let after = tasks(r, second, "check")
  let assert Ok(cli_after) = dict.get(after, "go.cli")
  assert cli_after.source == cli.source
  assert cli_after.recipe == cli.recipe
  let assert Ok(notes) = simplifile.read_directory(cfg.blobs <> "/inputs")
  assert list.length(notes) >= 6
}

pub fn a_cold_build_shares_no_recipe_with_a_shared_one_test() {
  let r = support.remote()
  let head = commit(r, fixture())
  let #(cfg, repo) =
    support.config_for(r, "owner/project", queue.Retention(200, 1000))
  let assert Ok(shared) =
    request.build("shared", "owner/project", head, "check", option.None)
  let assert Ok(cold) =
    request.build("cold", "owner/project", head, "check", option.None)
  let assert Ok(warm_tasks) = prepare.build(cfg, repo, shared)
  let assert Ok(cold_tasks) = prepare.build(cfg, repo, request.cold(cold))
  let warm = list.map(warm_tasks, fn(t) { t.recipe })
  let cold_recipes = list.map(cold_tasks, fn(t) { t.recipe })

  // The same actions over the same sources, under keys no other run has.
  assert list.map(warm_tasks, fn(t) { t.source })
    == list.map(cold_tasks, fn(t) { t.source })
  assert list.all(cold_recipes, fn(r) { !list.contains(warm, r) })
}

pub fn export_ignore_in_the_repository_cannot_hide_tests_test() {
  let r = support.remote()
  let head =
    commit(r, [
      #(".gitattributes", "/app/test export-ignore\n/util export-ignore\n"),
      ..fixture()
    ])
  let staged = tasks(r, head, "check")

  // The planner reads the files the archive stages, attributes and all, so
  // a fresh mirror plans the same units an earlier one would.
  assert list.contains(dict.keys(staged), "gleam.one_test")
  assert list.contains(dict.keys(staged), "go.util")
}

pub fn caches_are_scoped_only_for_an_allowed_repository_test() {
  let r = support.remote()
  let manifest =
    "{\"actions\": [{\"name\": \"t\", \"argv\": [\"true\"], \"inputs\": [], \"caches\": [\"go\"]}],
      \"targets\": {\"check\": [\"t\"]}}"
  let head = commit(r, [#("gantry.json", manifest)])
  let #(cfg, repo) =
    support.config_for(r, "owner/project", queue.Retention(200, 1000))
  let assert Ok(build) =
    request.build("c-1", "owner/project", head, "check", option.None)
  let assert Ok([refused]) = prepare.build(cfg, repo, build)
  assert refused.action.caches == []
  let allowed = config.Repository(..repo, caches: config.SlotCaches)
  let assert Ok([granted]) = prepare.build(cfg, allowed, build)
  assert granted.action.caches == [graph.Cache("go", "owner/project")]

  // The grant is part of the recipe, so a proof made without caches is not
  // reused by an action that has them.
  assert granted.recipe != refused.recipe
}

pub fn a_yaml_build_file_prepares_and_two_build_files_are_refused_test() {
  let r = support.remote()
  let yaml =
    "# generated\nactions:\n  - name: vet\n    argv: [\"true\"]\n    inputs: []\ntargets:\n  check: [vet]\n"
  support.git(r.work, ["rm", "-q", "gantry.json"])
  let head = commit(r, [#("gantry.yaml", yaml)])
  assert dict.keys(tasks(r, head, "check")) == ["vet"]

  let both = commit(r, [#("gantry.json", manifest)])
  let #(cfg, repo) =
    support.config_for(r, "owner/project", queue.Retention(200, 1000))
  let assert Ok(build) =
    request.build("both", "owner/project", both, "check", option.None)
  let assert Error(_) = prepare.build(cfg, repo, build)
}
