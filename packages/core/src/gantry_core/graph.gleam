//// Compile declared targets into an ordered action closure. An ordering edge
//// gates dispatch, while an input edge also supplies upstream output bytes.
//// `valid_path` reads a path's bytes once with `scan_path`, `advance`, and
//// `closes`, since a plan checks every staged path of every unit.

import gantry_core/sandbox
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleam/set
import gleam/string

/// The Git metadata an action reads from its workspace. `Shallow` stages a
/// `.git` holding the action's commit with its parents cut off. The default,
/// `NoGit`, stages none and leaves the action's cache key as it was before
/// this field existed.
pub type Metadata {
  NoGit
  Shallow
}

/// A persistent directory an action may share with later actions on the
/// same worker slot, mounted at `/cache/<name>`: a compiler's or a package
/// manager's cache. It lives outside the cache key, so what an action writes
/// there must not change its result. A manifest names it, and preparation
/// fills in `scope`, the repository whose actions share it, only when the
/// operator allows that repository caches. An empty scope is never mounted.
pub type Cache {
  Cache(name: String, scope: String)
}

/// An action before source inputs and executor policy have been resolved.
pub type Action {
  Action(
    name: String,
    argv: List(String),
    inputs: List(String),
    outputs: List(String),
    dependencies: List(String),
    after: List(String),
    timeout: Int,
    git: Metadata,
    caches: List(Cache),
  )
}

/// An action that stages no Git metadata.
///
/// ## Examples
///
/// ```gleam
/// graph.action("check", ["make"], ["."], [], [], [], 60).git == graph.NoGit
/// ```
pub fn action(
  name name: String,
  argv argv: List(String),
  inputs inputs: List(String),
  outputs outputs: List(String),
  dependencies dependencies: List(String),
  after after: List(String),
  timeout timeout: Int,
) -> Action {
  Action(name, argv, inputs, outputs, dependencies, after, timeout, NoGit, [])
}

/// The language a suite's planner reads.
pub type Language {
  /// A Go module: one unit per package with tests (`gantry_core/go_suite`).
  Go

  /// A Gleam package: one unit per test module (`gantry_core/gleam_suite`).
  Gleam
}

/// A manifest entry that the controller expands into one action per test
/// unit. `template` carries the fields every unit shares. Its `inputs` are
/// staged in every unit beside the unit's own, and `{unit}` in its argv is
/// replaced by the unit's argument (see `gantry_core/suite`).
pub type Suite {
  Suite(name: String, language: Language, root: String, template: Action)
}

/// A decoded manifest: its actions, its suites, and its targets.
pub opaque type Manifest {
  Manifest(
    actions: List(Action),
    suites: List(Suite),
    targets: dict.Dict(String, List(String)),
  )
}

/// Decode a manifest and check its suites. Actions and targets are checked
/// when a target is selected, after suites are expanded.
///
/// ## Examples
///
/// ```gleam
/// graph.parse("{}") == Error("invalid build manifest")
/// ```
pub fn parse(manifest: String) -> Result(Manifest, String) {
  use #(actions, suites, targets) <- result.try(
    json.parse(manifest, manifest_decoder())
    |> result.replace_error("invalid build manifest"),
  )
  let action_names = set.from_list(list.map(actions, fn(a) { a.name }))
  let suite_names = list.map(suites, fn(s) { s.name })
  let valid =
    list.all(suites, fn(suite) {
      validate_action(suite.template) == Ok(Nil)
      && suite.template.outputs == []
      && { suite.root == "." || valid_path(suite.root) }
      && !set.contains(action_names, suite.name)
    })
    && list.unique(suite_names) == suite_names

  // A suite must stand apart from every action and from every other suite.
  case valid {
    True -> Ok(Manifest(actions, suites, targets))
    False -> Error("invalid suite name, root, argv, paths, outputs, or timeout")
  }
}

/// The suites a target reaches, directly or through an action's edges. Only
/// these need planning.
///
/// ## Examples
///
/// ```gleam
/// // graph.target_suites(manifest, "check")
/// ```
pub fn target_suites(
  manifest: Manifest,
  target: String,
) -> Result(List(Suite), String) {
  use roots <- result.try(
    dict.get(manifest.targets, target) |> result.replace_error("unknown target"),
  )
  let actions =
    list.map(manifest.actions, fn(a) { #(a.name, edges(a)) }) |> dict.from_list
  let suites =
    list.map(manifest.suites, fn(s) { #(s.name, s) }) |> dict.from_list
  let reached =
    reach_names(roots, set.new(), fn(name) {
      case dict.get(actions, name), dict.get(suites, name) {
        Ok(next), _ -> next
        _, Ok(suite) -> edges(suite.template)
        Error(Nil), Error(Nil) -> []
      }
    })
  Ok(list.filter(manifest.suites, fn(s) { set.contains(reached, s.name) }))
}

/// Every name reachable from a frontier through `next`.
fn reach_names(
  frontier: List(String),
  seen: set.Set(String),
  next: fn(String) -> List(String),
) -> set.Set(String) {
  case frontier {
    [] -> seen
    [name, ..rest] ->
      case set.contains(seen, name) {
        True -> reach_names(rest, seen, next)
        False ->
          reach_names(
            list.append(next(name), rest),
            set.insert(seen, name),
            next,
          )
      }
  }
}

/// Compile the closure of a named target from a manifest with no suites.
///
/// ## Examples
///
/// ```gleam
/// graph.compile("{}", "check") == Error("invalid build manifest")
/// ```
pub fn compile(
  manifest: String,
  target: String,
) -> Result(List(Action), String) {
  use parsed <- result.try(parse(manifest))
  select(parsed, target, dict.new())
}

/// Select a target's ordered action closure once its suites are expanded.
/// Each suite name, in a target or in an action's edges, stands for every
/// action in its expansion. A suite the target reaches without an expansion
/// is an error, so an unplanned suite can never select nothing.
///
/// ## Examples
///
/// ```gleam
/// // graph.select(manifest, "check", dict.from_list([#("unit", actions)]))
/// ```
pub fn select(
  manifest: Manifest,
  target: String,
  expansions: dict.Dict(String, List(Action)),
) -> Result(List(Action), String) {
  use needed <- result.try(target_suites(manifest, target))
  use <- bool.guard(
    !list.all(needed, fn(s) { dict.has_key(expansions, s.name) }),
    Error("suite was not planned"),
  )
  let suite_names = set.from_list(list.map(manifest.suites, fn(s) { s.name }))

  // A suite with no units stands for no actions, and an unknown name is
  // left for validation to report.
  let expand = fn(names: List(String)) {
    list.flat_map(names, fn(name) {
      case set.contains(suite_names, name), dict.get(expansions, name) {
        True, Ok(units) -> list.map(units, fn(a) { a.name })
        True, Error(Nil) -> []
        False, _ -> [name]
      }
    })
  }
  let rewrite = fn(action: Action) {
    Action(
      ..action,
      dependencies: expand(action.dependencies),
      after: expand(action.after),
    )
  }

  // The planned units join the declared actions, and every edge that named
  // a suite now names its units.
  let generated =
    list.flat_map(needed, fn(s) {
      dict.get(expansions, s.name) |> result.unwrap([])
    })
  let actions = list.map(list.append(manifest.actions, generated), rewrite)
  use roots <- result.try(
    dict.get(manifest.targets, target) |> result.replace_error("unknown target"),
  )
  let named = list.any(roots, fn(name) { set.contains(suite_names, name) })
  let roots = expand(roots)

  // A target made only of suites with no tests selects nothing to run.
  use Nil <- result.try(case roots, named {
    [], True -> Ok(Nil)
    _, _ -> {
      // Planned units are checked by the planner that made them, so only
      // the declared actions are checked path by path here.
      use _ <- result.try(list.try_map(manifest.actions, validate_action))
      structure(actions, roots)
    }
  })

  use ordered <- result.try(order(actions, [], set.new()))

  // Walk from dependents to prerequisites so each newly selected edge is
  // encountered later in the same pass.
  let selected =
    list.fold(list.reverse(ordered), set.from_list(roots), fn(seen, action) {
      case set.contains(seen, action.name) {
        True -> list.fold(edges(action), seen, set.insert)
        False -> seen
      }
    })
  Ok(list.filter(ordered, fn(action) { set.contains(selected, action.name) }))
}

/// Check a path before it can be staged into an executor workspace.
///
/// ## Examples
///
/// ```gleam
/// graph.valid_path("../secret") == False
/// ```
pub fn valid_path(path: String) -> Bool {
  string.byte_size(path) <= 240 && scan_path(<<path:utf8>>, Empty)
}

/// How much of a component a path scan has read, as far as the rules need:
/// whether it is still empty, `.`, `..`, or a prefix of `.git`.
type Component {
  Empty
  Dot
  DotDot
  DotG
  DotGi
  DotGit
  Named
}

/// Scan a path's bytes once, with no substring search. Every allowed
/// character is ASCII, so a byte outside the set, including any byte of a
/// multi-byte character, refuses the path. A `/` or the end closes a
/// component, which must not be empty, `.`, `..`, or `.git`.
fn scan_path(rest: BitArray, part: Component) -> Bool {
  case rest {
    <<>> -> closes(part)
    <<47, rest:bits>> -> closes(part) && scan_path(rest, Empty)
    <<c, rest:bits>> ->
      case
        { c >= 48 && c <= 57 }
        || { c >= 65 && c <= 90 }
        || { c >= 97 && c <= 122 }
        || c == 45
        || c == 46
        || c == 95
      {
        True -> scan_path(rest, advance(part, c))
        False -> False
      }
    _ -> False
  }
}

/// Read one allowed byte into the component state.
fn advance(part: Component, c: Int) -> Component {
  case part, c {
    Empty, 46 -> Dot
    Dot, 46 -> DotDot
    Dot, 103 -> DotG
    DotG, 105 -> DotGi
    DotGi, 116 -> DotGit
    _, _ -> Named
  }
}

/// Whether a finished component may be staged.
fn closes(part: Component) -> Bool {
  case part {
    Empty | Dot | DotDot | DotGit -> False
    DotG | DotGi | Named -> True
  }
}

/// Validate an ad hoc action using the same staging rules as a manifest.
///
/// ## Examples
///
/// ```gleam
/// // graph.validate_action(graph.Action("adhoc", ["make"], ["."], [], [], [], 60))
/// ```
pub fn validate_action(action: Action) -> Result(Nil, String) {
  let valid_inputs =
    action.inputs == ["."] || list.all(action.inputs, valid_path)
  let valid_outputs = list.all(action.outputs, valid_path)
  let valid_names =
    valid_path(action.name) && !string.contains(action.name, "/")
  let cache_names = list.map(action.caches, fn(cache) { cache.name })
  let valid_caches =
    list.unique(cache_names) == cache_names
    && list.all(cache_names, fn(name) {
      valid_path(name) && !string.contains(name, "/")
    })

  // Only complete path components cross into Git and the filesystem.
  case
    valid_inputs
    && valid_outputs
    && valid_names
    && valid_caches
    && action.argv != []
    && list.all(action.argv, fn(arg) { !string.contains(arg, "\u{0000}") })
    && action.timeout > 0
    && action.timeout <= 3600
  {
    True -> Ok(Nil)
    False -> Error("invalid action name, argv, paths, or timeout")
  }
}

/// Decode both indexes before constructing an action graph.
///
/// ## Examples
///
/// ```gleam
/// // json.parse(manifest, manifest_decoder())
/// ```
fn manifest_decoder() {
  use actions <- decode.field("actions", decode.list(action_decoder()))
  use suites <- decode.optional_field(
    "suites",
    [],
    decode.list(suite_decoder()),
  )
  use targets <- decode.field(
    "targets",
    decode.dict(decode.string, decode.list(decode.string)),
  )
  decode.success(#(actions, suites, targets))
}

/// Decode a suite. Its shared fields read as an action's do, except that
/// `inputs` defaults to none, since each unit names its own.
fn suite_decoder() -> decode.Decoder(Suite) {
  use language <- decode.field("language", language_decoder())
  use root <- decode.optional_field("root", ".", decode.string)
  use extra <- decode.optional_field("inputs", [], decode.list(decode.string))
  use template <- decode.then(action_decoder())
  decode.success(Suite(
    template.name,
    language,
    root,
    Action(..template, inputs: extra),
  ))
}

/// Decode a planner name. Only the known names decode.
fn language_decoder() -> decode.Decoder(Language) {
  use word <- decode.then(decode.string)

  // An unknown language is refused rather than planned as something else.
  case word {
    "go" -> decode.success(Go)
    "gleam" -> decode.success(Gleam)
    _ -> decode.failure(Go, "\"go\" or \"gleam\"")
  }
}

/// Decode the representation used by the manifest and durable queue.
///
/// ## Examples
///
/// ```gleam
/// // json.parse(body, graph.action_decoder())
/// ```
pub fn action_decoder() -> decode.Decoder(Action) {
  use name <- decode.field("name", decode.string)
  use argv <- decode.field("argv", decode.list(decode.string))
  use inputs <- decode.optional_field(
    "inputs",
    ["."],
    decode.list(decode.string),
  )
  use outputs <- decode.optional_field(
    "outputs",
    [],
    decode.list(decode.string),
  )

  use dependencies <- decode.optional_field(
    "deps",
    [],
    decode.list(decode.string),
  )
  use after <- decode.optional_field("after", [], decode.list(decode.string))
  use timeout <- decode.optional_field("timeout", 300, decode.int)
  use git <- decode.optional_field("git", NoGit, metadata_decoder())
  use caches <- decode.optional_field(
    "caches",
    [],
    decode.list(cache_decoder()),
  )
  decode.success(Action(
    name,
    argv,
    inputs,
    outputs,
    dependencies,
    after,
    timeout,
    git,
    caches,
  ))
}

/// The text whose SHA-256 is an action's recipe, the cache key's first part.
///
/// A strict action that asks for no Git metadata hashes exactly the array it
/// did before profiles and metadata existed, so its key moves only when its
/// source or policy does. A wider sandbox profile is appended by name, so a
/// proof made under it can never satisfy a strict task. An action that asks
/// for `Shallow` also hashes the commit it is built from, since the commit
/// object (parents, message, dates) is what the staged `.git` exposes. The
/// pack bytes are not hashed, because Git may encode the same objects
/// differently from run to run.
///
/// ## Examples
///
/// ```gleam
/// // graph.identity("declared", "o/r", "linux", "img", source, action,
/// //   sandbox.Strict, commit)
/// ```
pub fn identity(
  scope: String,
  repo: String,
  pool: String,
  image: String,
  source: String,
  action: Action,
  profile: sandbox.Profile,
  commit: String,
) -> String {
  let base = [
    json.string("gantry-action-v1"),
    json.string(scope),
    json.string(repo),
    json.string(pool),
    json.string(image),
    json.string(source),
    encode_action(action),
  ]

  // A strict task keeps the identity it had before profiles existed.
  let profiled = case profile {
    sandbox.Strict -> base
    sandbox.Userns -> list.append(base, [json.string(sandbox.name(profile))])
  }

  // Only a declared metadata request makes the commit part of the identity.
  let parts = case action.git {
    NoGit -> profiled
    Shallow ->
      list.append(profiled, [
        json.string("git-shallow-v1"),
        json.string(commit),
      ])
  }

  json.to_string(json.preprocessed_array(parts))
}

/// Decode a cache: a bare name in a manifest, or the name and scope that
/// preparation recorded, on the wire and in the queue.
fn cache_decoder() -> decode.Decoder(Cache) {
  let scoped = {
    use name <- decode.field("name", decode.string)
    use scope <- decode.field("scope", decode.string)
    decode.success(Cache(name, scope))
  }
  decode.one_of(decode.map(decode.string, Cache(_, "")), [scoped])
}

/// Decode the spelling of a metadata request. Only the two known words
/// decode, so a misspelling cannot silently stage nothing.
fn metadata_decoder() -> decode.Decoder(Metadata) {
  use word <- decode.then(decode.string)

  // Only the two documented spellings name a request.
  case word {
    "none" -> decode.success(NoGit)
    "shallow" -> decode.success(Shallow)
    _ -> decode.failure(NoGit, "\"none\" or \"shallow\"")
  }
}

/// Encode an action with explicit defaults for reproducible identity. The
/// `git` key is written only when it asks for metadata, so an action that
/// does not hashes to the same recipe it did before the key existed.
///
/// ## Examples
///
/// ```gleam
/// // graph.encode_action(action) |> json.to_string
/// ```
pub fn encode_action(action: Action) -> json.Json {
  // An absent key and `NoGit` encode alike, which keeps old recipes valid.
  let git = case action.git {
    NoGit -> []
    Shallow -> [#("git", json.string("shallow"))]
  }

  // An action without caches encodes as it did before the key existed.
  let caches = case action.caches {
    [] -> []
    caches -> [
      #(
        "caches",
        json.array(caches, fn(cache) {
          json.object([
            #("name", json.string(cache.name)),
            #("scope", json.string(cache.scope)),
          ])
        }),
      ),
    ]
  }

  json.object(list.append(
    [
      #("name", json.string(action.name)),
      #("argv", json.array(action.argv, json.string)),
      #("inputs", json.array(action.inputs, json.string)),
      #("outputs", json.array(action.outputs, json.string)),
      #("deps", json.array(action.dependencies, json.string)),
      #("after", json.array(action.after, json.string)),
      #("timeout", json.int(action.timeout)),
    ],
    list.append(git, caches),
  ))
}

/// Reject ambiguous ownership and references before topological sorting.
///
/// ## Examples
///
/// ```gleam
/// // structure(actions, ["check"])
/// ```
fn structure(
  actions: List(Action),
  roots: List(String),
) -> Result(Nil, String) {
  let names = list.map(actions, fn(action) { action.name })
  let known = set.from_list(names)
  let outputs = list.flat_map(actions, fn(action) { action.outputs })

  let missing =
    list.append(roots, list.flat_map(actions, edges))
    |> list.any(fn(name) { !set.contains(known, name) })

  // A logical path names one producer, including directory prefixes.
  case
    !missing
    && roots != []
    && list.unique(names) == names
    && !overlapping(
      list.sort(outputs, fn(a, b) { string.compare(a <> "/", b <> "/") }),
    )
  {
    True -> Ok(Nil)
    False ->
      Error(
        "empty target, unknown action, duplicate action or overlapping output",
      )
  }
}

/// Detect duplicate paths and file-directory collisions in sorted output paths.
fn overlapping(paths: List(String)) -> Bool {
  case paths {
    [first, second, ..rest] ->
      first == second
      || string.starts_with(second, first <> "/")
      || overlapping([second, ..rest])
    [] | [_] -> False
  }
}

fn edges(action: Action) -> List(String) {
  list.append(action.dependencies, action.after)
}

/// Remove ready nodes in declaration order until only a cycle remains.
///
/// ## Examples
///
/// ```gleam
/// // order(actions, [], set.new())
/// ```
fn order(
  remaining: List(Action),
  ordered: List(Action),
  known: set.Set(String),
) -> Result(List(Action), String) {
  let #(ready, blocked) =
    list.partition(remaining, fn(action) {
      list.all(edges(action), fn(name) { set.contains(known, name) })
    })

  // No node can become ready after a pass that resolves no edge.
  case ready, blocked {
    [], [] -> Ok(ordered)
    [], [_, ..] -> Error("cycle in action graph")
    [_, ..], _ -> {
      let known =
        list.fold(ready, known, fn(seen, action) {
          set.insert(seen, action.name)
        })
      order(blocked, list.append(ordered, ready), known)
    }
  }
}
