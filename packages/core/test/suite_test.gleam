import gantry_core/gleam_suite
import gantry_core/go_suite
import gantry_core/graph
import gantry_core/suite
import gantry_core/tree
import gleam/dict
import gleam/list

/// A tree whose every file was read, with the given contents.
fn files(entries: List(#(String, String))) -> tree.Tree {
  tree.new(list.map(entries, fn(e) { e.0 }), dict.from_list(entries))
}

fn go_repo() -> tree.Tree {
  files([
    #("go.mod", "module example.com/m\n\ngo 1.22\n"),
    #("go.sum", ""),
    #("README.md", "docs"),
    #(
      "util/util.go",
      "// Package util is shared.\npackage util\n\nimport \"strings\"\n",
    ),
    #("util/util_test.go", "package util\n\nimport \"testing\"\n"),
    #(
      "api/api.go",
      "package api\n\nimport (\n\t\"fmt\"\n\tu \"example.com/m/util\"\n)\n",
    ),
    #(
      "api/api_test.go",
      "package api_test\n\nimport (\n\t\"testing\"\n\t\"example.com/m/api\"\n\t\"example.com/m/testkit\"\n)\n",
    ),
    #("api/testdata/golden.json", "{}"),
    #("api/internal/inner.go", "package inner\n"),
    #("testkit/kit.go", "package testkit\n\nimport \"example.com/m/util\"\n"),
    #("cmd/tool/main.go", "package main\n\nimport _ \"example.com/m/api\"\n"),
    #("tools/go.mod", "module example.com/m/tools\n"),
    #("tools/x/x_test.go", "package x\n"),
  ])
}

/// Plan a Gleam suite over a tree that indexes its own sources.
fn gleam_plan(t: tree.Tree, root: String) -> Result(tree.Plan, String) {
  gleam_suite.plan(t, gleam_suite.index(t), root)
}

/// The files a unit's inputs stage in a tree.
fn staged(t: tree.Tree, unit: tree.Unit) -> List(String) {
  tree.select(t, unit.inputs)
}

fn units(plan: tree.Plan) -> List(tree.Unit) {
  let assert tree.Units(units) = plan as "planned"
  units
}

pub fn go_units_are_packages_with_tests_test() {
  let assert Ok(plan) = go_suite.plan(go_repo(), ".")
  assert list.map(units(plan), fn(u) { u.id }) == ["api", "util"]
}

pub fn go_unit_stages_its_closure_and_nothing_else_test() {
  let assert Ok(plan) = go_suite.plan(go_repo(), ".")
  let assert Ok(api) = list.find(units(plan), fn(u) { u.id == "api" })

  // The test-only import of testkit is staged, and so is util through both
  // api and testkit. The nested package, the binary, the nested module, and
  // util's own test are not.
  assert staged(go_repo(), api)
    == [
      "api/api.go",
      "api/api_test.go",
      "api/testdata/golden.json",
      "go.mod",
      "go.sum",
      "testkit/kit.go",
      "util/util.go",
    ]

  // A directory whose every file is staged is named once.
  assert list.contains(api.inputs, "testkit")
}

pub fn go_dependency_test_files_do_not_widen_a_unit_test() {
  let assert Ok(plan) = go_suite.plan(go_repo(), ".")
  let assert Ok(util) = list.find(units(plan), fn(u) { u.id == "util" })
  assert staged(go_repo(), util)
    == ["go.mod", "go.sum", "util/util.go", "util/util_test.go"]
}

pub fn go_imports_read_every_spec_form_test() {
  let text =
    "// +build linux\n\n/* header */ package p; import \"a\"\nimport (\n  . \"b\" // dot\n  _ `c`\n  d \"e\";\n)\nimport \"f\"\n\nfunc main() {}\nimport \"never\"\n"
  assert go_suite.imports(text) == Ok(["a", "b", "c", "e", "f"])
}

pub fn go_unparseable_file_widens_test() {
  let repo =
    files([
      #("go.mod", "module m\n"),
      #("a/a_test.go", "package a\nimport ( \"x\"\n/* open"),
    ])
  assert go_suite.plan(repo, ".")
    == Ok(tree.Widened("cannot parse imports in a/a_test.go"))
}

pub fn go_local_replace_is_staged_and_escape_widens_test() {
  let inside =
    files([
      #("go.mod", "module m\n\nreplace x => ./third_party/x\n"),
      #("third_party/x/go.mod", "module x\n"),
      #("a/a_test.go", "package a\n"),
    ])
  let assert Ok(plan) = go_suite.plan(inside, ".")
  let assert [a] = units(plan)
  assert list.contains(staged(inside, a), "third_party/x/go.mod")

  let outside = files([#("go.mod", "module m\nreplace x => ../x\n")])
  let assert Ok(tree.Widened(_)) = go_suite.plan(outside, ".")
}

pub fn go_suite_under_a_subdirectory_test() {
  let repo =
    files([
      #("svc/go.mod", "module example.com/svc\n"),
      #("svc/main_test.go", "package main\n"),
      #("svc/lib/lib_test.go", "package lib\nimport \"example.com/svc\"\n"),
      #("other.go", "package other\n"),
    ])
  let assert Ok(plan) = go_suite.plan(repo, "svc")
  assert list.map(units(plan), fn(u) { #(u.id, u.argument) })
    == [#("_root", "."), #("lib", "./lib")]
}

pub fn go_missing_module_refuses_test() {
  let assert Error(_) =
    go_suite.plan(files([#("a_test.go", "package a\n")]), ".")
}

fn gleam_repo() -> tree.Tree {
  files([
    #(
      "core/gleam.toml",
      "name = \"core\"\n\n[dependencies]\ngleam_stdlib = \">= 1.0.0\"\n",
    ),
    #("core/src/core/a.gleam", "import gleam/list\n"),
    #(
      "core/src/core/b.gleam",
      "import core/a\n@external(erlang, \"core_ffi\", \"f\")\nfn f() -> Int\n",
    ),
    #("core/src/core_ffi.erl", "-module(core_ffi)."),
    #(
      "app/gleam.toml",
      "name = \"app\"\n\n[dependencies]\ncore = { path = \"../core\" }\n\n[dev-dependencies]\ngleeunit = \">= 1.0.0\"\n",
    ),
    #("app/manifest.toml", ""),
    #(
      "app/src/app.gleam",
      "import core/b\npub fn static() { priv_directory() }\n",
    ),
    #("app/src/app/look.css", "body {}\n"),
    #("app/src/app/view.gleam", "pub fn view() { 1 }\n"),
    #(
      "app/test/app_test.gleam",
      "import gleeunit\npub fn main() { gleeunit.main() }\n",
    ),
    #(
      "app/test/app/view_test.gleam",
      "import app/view\nimport helper\n\npub fn view_test() {\n  view.view()\n}\n",
    ),
    #("app/test/helper.gleam", "pub fn fixture() { 1 }\n"),
    #(
      "app/test/app_main_test.gleam",
      "import app\npub fn runs_test() { Nil }\n",
    ),
    #("app/priv/static.txt", "x"),
  ])
}

pub fn gleam_units_are_test_modules_with_tests_test() {
  let assert Ok(plan) = gleam_plan(gleam_repo(), "app")
  assert list.map(units(plan), fn(u) { u.id })
    == ["app.view_test", "app_main_test"]
}

pub fn gleam_unit_stages_its_import_closure_test() {
  let assert Ok(plan) = gleam_plan(gleam_repo(), "app")
  let assert Ok(view) =
    list.find(units(plan), fn(u) { u.id == "app.view_test" })

  // The view test never reaches core's modules, but core still builds as a
  // path dependency, so its source is staged whole.
  assert staged(gleam_repo(), view)
    == [
      "app/gleam.toml",
      "app/manifest.toml",
      "app/src/app/view.gleam",
      "app/test/app/view_test.gleam",
      "app/test/app_test.gleam",
      "app/test/helper.gleam",
      "core/gleam.toml",
      "core/src/core/a.gleam",
      "core/src/core/b.gleam",
      "core/src/core_ffi.erl",
    ]
}

pub fn gleam_unit_crosses_path_dependencies_by_module_test() {
  let assert Ok(plan) = gleam_plan(gleam_repo(), "app")
  let assert Ok(main) =
    list.find(units(plan), fn(u) { u.id == "app_main_test" })
  assert staged(gleam_repo(), main)
    == [
      "app/gleam.toml",
      "app/manifest.toml",
      "app/priv/static.txt",
      "app/src/app.gleam",
      "app/test/app_main_test.gleam",
      "app/test/app_test.gleam",
      "core/gleam.toml",
      "core/src/core/a.gleam",
      "core/src/core/b.gleam",
      "core/src/core_ffi.erl",
    ]
}

pub fn gleam_imports_test() {
  let text =
    "import gleam/list\nimport app/x.{type Y, z} as w\nimport gleam/string as s\nconst s = \"x\"\n"
  assert gleam_suite.imports(text) == ["gleam/list", "app/x", "gleam/string"]

  // `gleam format` never indents an import. One that is indented is missed,
  // so its module is not staged and the unit's build fails loudly.
  assert gleam_suite.imports("  import app/x\n") == []
}

pub fn gleam_dependency_outside_the_repository_widens_test() {
  let repo =
    files([
      #(
        "gleam.toml",
        "name = \"app\"\n[dependencies]\nx = { path = \"../x\" }\n",
      ),
      #("test/a_test.gleam", "pub fn a_test() { Nil }\n"),
    ])
  let assert Ok(tree.Widened(_)) = gleam_plan(repo, ".")
}

const go_manifest =
  "{
  \"actions\": [
    {\"name\": \"lint\", \"argv\": [\"true\"], \"inputs\": [\"go.mod\"]},
    {\"name\": \"report\", \"argv\": [\"true\"], \"after\": [\"unit\"]}
  ],
  \"suites\": [
    {\"name\": \"unit\", \"language\": \"go\", \"argv\": [\"go\", \"test\", \"{unit}\"],
     \"inputs\": [\"tools.txt\"], \"after\": [\"lint\"], \"timeout\": 120}
  ],
  \"targets\": {\"check\": [\"report\"], \"units\": [\"unit\"], \"lint\": [\"lint\"]}
}"

fn expansions(
  manifest: graph.Manifest,
  target: String,
  repo: tree.Tree,
) -> dict.Dict(String, List(graph.Action)) {
  let assert Ok(suites) = graph.target_suites(manifest, target)
  list.map(suites, fn(s) {
    let assert Ok(expansion) = suite.expand(s, suite.context([s], repo))
    #(s.name, expansion.actions)
  })
  |> dict.from_list
}

pub fn suite_expands_into_unit_actions_test() {
  let assert Ok(manifest) = graph.parse(go_manifest)
  let assert Ok(actions) =
    graph.select(manifest, "check", expansions(manifest, "check", go_repo()))

  // Each unit inherits the suite's ordering edge and shared input, and the
  // suite name in `report`'s edges stands for every unit.
  assert list.map(actions, fn(a) { a.name })
    == ["lint", "unit.api", "unit.util", "report"]
  let assert Ok(api) = list.find(actions, fn(a) { a.name == "unit.api" })
  assert api.argv == ["go", "test", "./api"]
  assert api.after == ["lint"]
  assert api.timeout == 120
  assert list.contains(api.inputs, "tools.txt")
  let assert Ok(report) = list.find(actions, fn(a) { a.name == "report" })
  assert report.after == ["unit.api", "unit.util"]
}

pub fn target_without_suites_needs_no_plan_test() {
  let assert Ok(manifest) = graph.parse(go_manifest)
  assert graph.target_suites(manifest, "lint") == Ok([])
  let assert Ok(["lint"]) =
    graph.select(manifest, "lint", dict.new())
    |> fn(r) {
      case r {
        Ok(actions) -> Ok(list.map(actions, fn(a) { a.name }))
        Error(e) -> Error(e)
      }
    }
}

pub fn unplanned_suite_is_refused_test() {
  let assert Ok(manifest) = graph.parse(go_manifest)
  assert graph.select(manifest, "units", dict.new())
    == Error("suite was not planned")
}

pub fn suite_name_cannot_shadow_an_action_test() {
  let text =
    "{\"actions\": [{\"name\": \"unit\", \"argv\": [\"true\"]}],
      \"suites\": [{\"name\": \"unit\", \"language\": \"go\", \"argv\": [\"go\"]}],
      \"targets\": {\"check\": [\"unit\"]}}"
  let assert Error(_) = graph.parse(text)
}

pub fn unknown_language_is_refused_test() {
  let text =
    "{\"actions\": [], \"suites\": [{\"name\": \"u\", \"language\": \"rust\", \"argv\": [\"x\"]}],
      \"targets\": {\"check\": [\"u\"]}}"
  assert graph.parse(text) == Error("invalid build manifest")
}

pub fn widened_suite_runs_once_over_its_root_test() {
  let repo = files([#("go.mod", "module m\nreplace x => ../x\n")])
  let assert Ok(manifest) = graph.parse(go_manifest)
  let assert Ok([unit]) = graph.target_suites(manifest, "units")
  let assert Ok(expansion) = suite.expand(unit, suite.context([unit], repo))
  let assert [action] = expansion.actions
  assert action.name == "unit._all"
  assert action.argv == ["go", "test", "./..."]
  assert action.inputs == ["."]
  let assert Ok(_) = expansion.widened
}

pub fn editing_one_package_changes_only_its_dependents_inputs_test() {
  let assert Ok(before) = go_suite.plan(go_repo(), ".")
  let edited =
    files([
      #("testkit/kit.go", "package testkit\n\nimport \"example.com/m/util\"\n"),
      #("testkit/extra.go", "package testkit\n"),
      ..dict.to_list(contents(go_repo()))
    ])
  let assert Ok(after) = go_suite.plan(edited, ".")
  let pair = fn(t, plan) {
    list.map(units(plan), fn(u) { #(u.id, staged(t, u)) })
  }
  let assert [#("api", api_before), #("util", util_before)] =
    pair(go_repo(), before)
  let assert [#("api", api_after), #("util", util_after)] = pair(edited, after)

  // A new file in testkit reaches api through its test import, never util.
  assert api_before != api_after
  assert util_before == util_after
}

fn contents(t: tree.Tree) -> dict.Dict(String, String) {
  tree.files_under(t, ".")
  |> list.filter_map(fn(path) {
    case tree.read(t, path) {
      Ok(text) -> Ok(#(path, text))
      Error(Nil) -> Error(Nil)
    }
  })
  |> dict.from_list
}

pub fn compact_names_a_wholly_staged_directory_once_test() {
  let t = tree.new(["a/x", "a/y", "b/z", "b/w", "c"], dict.new())
  assert tree.compact(t, ["a/x", "a/y", "b/z"]) == ["a", "b/z"]
  assert tree.compact(t, ["a", "b", "c"]) == ["."]
  assert tree.select(t, tree.compact(t, ["a/x", "b/w"])) == ["a/x", "b/w"]
}

pub fn minimal_drops_contained_paths_test() {
  assert tree.minimal(["a/b", "a", "a-b", "c/d", "c/d"]) == ["a", "a-b", "c/d"]
  assert tree.minimal(["x", "."]) == ["."]
}

pub fn resolve_test() {
  assert tree.resolve("packages/server", "../core") == Ok("packages/core")
  assert tree.resolve("a", "./b/../c") == Ok("a/c")
  assert tree.resolve(".", "../x") == Error(Nil)
}

pub fn go_dotted_directory_keeps_its_argument_test() {
  let repo =
    files([
      #("go.mod", "module m\n"),
      #("api/v1.2/v_test.go", "package v\n"),
      #("api/v1/x.go", "package v1\n"),
    ])
  let assert Ok(plan) = go_suite.plan(repo, ".")
  assert list.map(units(plan), fn(u) { #(u.id, u.argument) })
    == [#("api.v1.2", "./api/v1.2")]
}

pub fn gleam_generator_module_is_a_unit_test() {
  let repo =
    files([
      #("gleam.toml", "name = \"app\"\n"),
      #("test/app_test.gleam", "pub fn main() { Nil }\n"),
      #("test/slow_test.gleam", "pub fn big_test_() { Nil }\n"),
    ])
  let assert Ok(plan) = gleam_plan(repo, ".")
  assert list.map(units(plan), fn(u) { u.id }) == ["slow_test"]
}

pub fn gleam_tests_it_cannot_recognise_widen_rather_than_vanish_test() {
  let repo =
    files([
      #("gleam.toml", "name = \"app\"\n"),
      #("test/app_test.gleam", "pub fn main() { Nil }\n"),
      #("test/odd.gleam", "pub fn\n  weird_test() { Nil }\n"),
    ])
  assert gleam_plan(repo, ".")
    == Ok(tree.Widened("no test function found in the test modules"))
}
