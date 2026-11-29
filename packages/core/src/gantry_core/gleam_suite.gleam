//// Plan a Gleam package's tests as one unit per test module.
////
//// A unit is a module under the package's `test` directory that defines a
//// `pub fn …_test` function. Its inputs are the package manifests, the
//// module, the test entry module (`test/<name>_test.gleam`, which `gleam
//// test` calls), and every module they reach by import across the package
//// and its path dependencies. gleeunit runs every test module it finds in
//// the staged `test` directory, so staging only a unit's closure is what
//// selects the unit, and no runner argument is needed.
////
//// ## Flow
////
//// `plan` reads the suite's manifest with `package`, follows path
//// dependencies with `packages`, indexes every module and its `imports`
//// with `modules`, and builds one unit per test module with `units`,
//// which follows imports with `reach` and joins sorted lists with `merge`.
//// `index` reads every source once beforehand: `imports` and
//// `defines_test` both find their lines with `lines_after`, which reads a
//// name after `skip_spaces`, and records each module's `externals` and
//// whether it `mentions` the private directory, so `support` and `needed`
//// stage only the foreign files and private assets a unit's modules use.
////
//// ## Rules
////
//// Gleam compiles a package's foreign files without an import naming them,
//// so each package the closure touches stages all of its non-Gleam source
//// files and its `priv` directory (`support`). A path dependency the
//// closure never reaches is staged whole (`untouched`), since the build
//// still compiles it.
////
//// Every rule errs toward staging more. An import left out fails the build
//// loudly, and the planner widens the suite when it cannot name a file.
////
//// | Observation | Decision |
//// | --- | --- |
//// | No `gleam.toml` at the suite root, or no `name` | refuse the manifest |
//// | A path dependency outside the repository or without `gleam.toml` | widen |
//// | Two packages define the same module | widen |
//// | A path that cannot be staged | widen, naming the path |

import gantry_core/graph
import gantry_core/tree.{type Tree, Unit}
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/order
import gleam/result
import gleam/set.{type Set}
import gleam/string

/// Whether the planner needs a file's contents.
///
/// ## Examples
///
/// ```gleam
/// assert gleam_suite.wants("src/app.gleam")
/// assert !gleam_suite.wants("src/app_ffi.erl")
/// ```
pub fn wants(path: String) -> Bool {
  string.ends_with(path, ".gleam")
  || tree.base(path) == "gleam.toml"
  || foreign_kind(path) != Error(Nil)
}

/// The two kinds of foreign source a Gleam package compiles.
type Foreign {
  ErlangSource
  JavascriptSource
}

/// Whether a file mentions the package's `priv` directory.
type Mentions {
  MentionsPriv
  Silent
}

/// The kind of foreign source a file is, by its extension.
fn foreign_kind(path: String) -> Result(Foreign, Nil) {
  let erlang = [".erl", ".hrl", ".ex", ".exs"]
  let javascript = [".mjs", ".js", ".cjs", ".ts", ".mts"]
  let has = fn(suffixes) { list.any(suffixes, string.ends_with(path, _)) }

  // Any other file is no source the compiler reads.
  case has(erlang), has(javascript) {
    True, _ -> Ok(ErlangSource)
    False, True -> Ok(JavascriptSource)
    False, False -> Error(Nil)
  }
}

/// What a file says about `priv`.
fn mentions(text: String) -> Mentions {
  case string.contains(text, "priv") {
    True -> MentionsPriv
    False -> Silent
  }
}

/// A package directory, the subdirectories that hold its modules, and the
/// path dependencies its manifest names. Each dependency is resolved to a
/// repository directory, or kept as written when it leaves the repository.
type Package {
  Package(
    dir: String,
    name: String,
    sources: List(String),
    deps: List(Result(String, String)),
  )
}

/// A module, the package directory it belongs to, its file, and the modules
/// it imports.
type Module {
  Module(package: String, path: String, imports: List(String))
}

/// Which dependency tables of a manifest apply.
type Scope {
  /// The suite's own package: runtime and development dependencies, and
  /// modules under `src`, `test`, and `dev`.
  Development

  /// A dependency: only its runtime dependencies and its `src` modules.
  Production
}

/// How a manifest section relates to dependencies.
type Section {
  /// `[dependencies]`: each key is a dependency with an inline table.
  Table

  /// `[dependencies.x]`: the keys describe one dependency.
  Entry

  /// Any other section.
  Other
}

/// The packages read so far, and the dependency lists still to read.
type Walk =
  #(Dict(String, Package), List(List(Result(String, String))))

/// Plan the units of the Gleam package rooted at `root`.
///
/// ## Examples
///
/// ```gleam
/// // gleam_suite.plan(tree, gleam_suite.index(tree), "packages/core")
/// ```
pub fn plan(
  tree: Tree,
  index: Index,
  root: String,
) -> Result(tree.Plan, String) {
  use text <- result.try(
    tree.read(tree, tree.join(root, "gleam.toml"))
    |> result.map_error(fn(_) { "gleam suite root has no gleam.toml: " <> root }),
  )
  use top <- result.try(
    package(root, text, Development)
    |> result.replace_error("gleam.toml has no name"),
  )
  let planned = {
    use all <- result.try(packages(
      tree,
      [top.deps],
      dict.from_list([#(root, top)]),
    ))
    use table <- result.try(modules(tree, index, dict.values(all)))
    units(tree, index, top, all, table)
  }

  // A package the planner cannot read in full runs as one action.
  case planned {
    Ok(units) -> Ok(tree.Units(units))
    Error(reason) -> Ok(tree.Widened(reason))
  }
}

/// Assemble one unit per test module that defines a test.
fn units(
  tree: Tree,
  index: Index,
  top: Package,
  all: Dict(String, Package),
  table: Dict(String, Module),
) -> Result(List(tree.Unit), String) {
  let tests = tree.join(top.dir, "test/")
  let tested =
    dict.to_list(table)
    |> list.filter(fn(pair) {
      let #(_, module) = pair
      string.starts_with(module.path, tests)
      && dict.get(index.sources, module.path)
      |> result.map(fn(source) { source.tests == Tests })
      |> result.unwrap(False)
    })
    |> list.map(fn(pair) { pair.0 })
    |> list.sort(string.compare)

  // Every unit stages every manifest, since `gleam` resolves them all.
  let manifests =
    dict.keys(all)
    |> list.map(tree.join(_, "gleam.toml"))
    |> list.append(
      [tree.join(top.dir, "manifest.toml")] |> list.filter(tree.exists(tree, _)),
    )
  let entry = top.name <> "_test"
  let bad = index.unstageable

  // What each package stages besides its modules is the same for every
  // unit, so it is listed once.
  let extras =
    dict.values(all)
    |> list.map(fn(package) {
      #(package.dir, #(support(tree, index, package), untouched(tree, package)))
    })

  // Every module in path order, so a unit's files come out sorted by
  // filtering this list rather than sorting each unit's own.
  let ordered =
    dict.to_list(table)
    |> list.sort(fn(a, b) { string.compare({ a.1 }.path, { b.1 }.path) })
  let others =
    dict.to_list(table)
    |> list.any(fn(pair) {
      string.starts_with({ pair.1 }.path, tests) && pair.0 != entry
    })

  // A test directory with modules but no test the planner recognises may
  // hold tests in a form it cannot read, so the suite runs whole rather
  // than selecting nothing.
  use <- bool.guard(
    tested == [] && others,
    Error("no test function found in the test modules"),
  )
  list.try_map(tested, fn(name) {
    let seen = reach(table, [name, entry], set.new())
    let files = list.filter(ordered, fn(pair) { set.contains(seen, pair.0) })
    let touched =
      set.from_list(list.map(files, fn(pair) { { pair.1 }.package }))
    let foreign =
      list.flat_map(extras, fn(extra) {
        let #(dir, #(support, untouched_files)) = extra
        let reached =
          list.filter_map(files, fn(pair) {
            case { pair.1 }.package == dir {
              True -> dict.get(index.sources, { pair.1 }.path)
              False -> Error(Nil)
            }
          })

        // A touched package stages what its reached modules need, and an
        // untouched one builds whole.
        case set.contains(touched, dir) {
          True -> needed(support, reached)
          False -> untouched_files
        }
      })
    let inputs =
      list.map(files, fn(pair) { { pair.1 }.path })
      |> merge(list.sort(list.append(manifests, foreign), string.compare))

    // A name Gantry cannot stage would silently drop a file, so it widens.
    let refused = case set.is_empty(bad) {
      True -> Error(Nil)
      False -> list.find(inputs, set.contains(bad, _))
    }

    // A path Gantry cannot stage widens the suite.
    case refused {
      Ok(path) -> Error("cannot stage Gleam path " <> path)
      Error(Nil) -> Ok(Unit(string.replace(name, "/", "."), name, inputs))
    }
  })
}

/// Follow imports breadth first from a set of modules. An import of a
/// module that is not in the table (a Hex dependency, or a typo that fails
/// the build) adds nothing.
fn reach(
  table: Dict(String, Module),
  frontier: List(String),
  seen: Set(String),
) -> Set(String) {
  case frontier {
    [] -> seen
    [name, ..rest] ->
      case set.contains(seen, name), dict.get(table, name) {
        True, _ -> reach(table, rest, seen)
        False, Ok(module) ->
          reach(
            table,
            list.append(module.imports, rest),
            set.insert(seen, name),
          )
        False, Error(Nil) -> reach(table, rest, seen)
      }
  }
}

/// Merge two sorted lists without duplicates.
fn merge(a: List(String), b: List(String)) -> List(String) {
  merge_loop(a, b, [])
}

/// Take the smaller head of two sorted lists until both are empty.
fn merge_loop(
  a: List(String),
  b: List(String),
  acc: List(String),
) -> List(String) {
  case a, b {
    [], _ -> list.append(list.reverse(acc), b)
    _, [] -> list.append(list.reverse(acc), a)
    [x, ..xs], [y, ..ys] ->
      case string.compare(x, y) {
        order.Lt -> merge_loop(xs, b, [x, ..acc])
        order.Gt -> merge_loop(a, ys, [y, ..acc])
        order.Eq -> merge_loop(xs, ys, [x, ..acc])
      }
  }
}

/// Every path of the tree Gantry cannot stage: each such file and each of
/// its directories that is itself unstageable. A directory above a
/// stageable file is stageable, so no other path can fail. Checking each
/// path once keeps a plan linear in the tree rather than in its units.
fn unstageable(tree: Tree) -> Set(String) {
  tree.files_under(tree, ".")
  |> list.filter(fn(path) { !graph.valid_path(path) })
  |> list.flat_map(fn(path) { [path, ..tree.ancestors(path)] })
  |> list.filter(fn(path) { path != "." && !graph.valid_path(path) })
  |> set.from_list
}

/// What a touched package may stage besides its modules: its foreign
/// source by kind, whether any of each kind mentions `priv`, and the `priv`
/// directory when there is one.
type Support {
  Support(
    erlang: List(String),
    javascript: List(String),
    erlang_priv: Mentions,
    javascript_priv: Mentions,
    priv: List(String),
  )
}

/// Sort a touched package's foreign files by kind. A file that is neither,
/// such as a stylesheet beside the modules, is not compiled and is not
/// staged; a test that reads one at run time fails without it.
fn support(tree: Tree, index: Index, package: Package) -> Support {
  let files =
    list.flat_map(package.sources, fn(sub) {
      tree.files_under(tree, tree.join(package.dir, sub))
    })
  let of = fn(kind) {
    list.filter(files, fn(path) { foreign_kind(path) == Ok(kind) })
  }
  let erlang = of(ErlangSource)
  let javascript = of(JavascriptSource)

  // Whether any file of one kind reads the package's private assets.
  let foreign_priv = index.foreign_priv
  let said = fn(paths) {
    case list.any(paths, set.contains(foreign_priv, _)) {
      True -> MentionsPriv
      False -> Silent
    }
  }
  let priv = tree.join(package.dir, "priv")
  Support(
    erlang,
    javascript,
    said(erlang),
    said(javascript),
    list.filter([priv], tree.is_dir(tree, _)),
  )
}

/// The foreign files and `priv` a unit's reached modules of one package
/// need: the foreign source of each kind their `@external`s name, and
/// `priv` when a reached module or a staged foreign file mentions it.
fn needed(support: Support, reached: List(Source)) -> List(String) {
  let kinds = list.flat_map(reached, fn(source) { source.foreign })
  let erlang = list.contains(kinds, ErlangSource)
  let javascript = list.contains(kinds, JavascriptSource)
  let priv =
    list.any(reached, fn(source) { source.priv == MentionsPriv })
    || { erlang && support.erlang_priv == MentionsPriv }
    || { javascript && support.javascript_priv == MentionsPriv }
  list.flatten([
    case erlang {
      True -> support.erlang
      False -> []
    },
    case javascript {
      True -> support.javascript
      False -> []
    },
    case priv {
      True -> support.priv
      False -> []
    },
  ])
}

/// A path dependency the closure never reaches still builds, so its source
/// and `priv` are staged whole.
fn untouched(tree: Tree, package: Package) -> List(String) {
  ["src", "priv"]
  |> list.map(tree.join(package.dir, _))
  |> list.filter(tree.is_dir(tree, _))
}

/// Every Gleam source file of a revision, read once: the modules it
/// imports and whether it defines a test. Suites that share path
/// dependencies share these reads.
pub opaque type Index {
  Index(
    sources: Dict(String, Source),
    unstageable: Set(String),
    foreign_priv: Set(String),
  )
}

/// What one Gleam file declares.
type Source {
  Source(
    imports: List(String),
    tests: Tests,
    foreign: List(Foreign),
    priv: Mentions,
  )
}

/// Whether a module defines a function gleeunit runs.
type Tests {
  Tests
  NoTests
}

/// Read every Gleam file in the tree once.
///
/// ## Examples
///
/// ```gleam
/// // gleam_suite.index(tree)
/// ```
pub fn index(tree: Tree) -> Index {
  let all = tree.files_under(tree, ".")
  let sources =
    all
    |> list.filter(string.ends_with(_, ".gleam"))
    |> list.map(fn(path) {
      let text = result.unwrap(tree.read(tree, path), "")

      // A module that defines a test function is a unit.
      let tests = case defines_test(text) {
        True -> Tests
        False -> NoTests
      }

      #(path, Source(imports(text), tests, externals(text), mentions(text)))
    })
    |> dict.from_list
  let foreign_priv =
    list.filter(all, fn(path) {
      foreign_kind(path) != Error(Nil)
      && mentions(result.unwrap(tree.read(tree, path), "")) == MentionsPriv
    })
    |> set.from_list
  Index(sources, unstageable(tree), foreign_priv)
}

/// The kinds of foreign source a module's `@external` attributes name.
fn externals(text: String) -> List(Foreign) {
  lines_after(text, "@external(", [])
  |> list.filter_map(fn(target) {
    case target {
      "erlang" -> Ok(ErlangSource)
      "javascript" -> Ok(JavascriptSource)
      _ -> Error(Nil)
    }
  })
  |> list.unique
}

/// Whether a module defines a public function whose name ends in `_test`
/// or `_test_`, the tests and test generators gleeunit runs through EUnit. `gleam format` starts every top-level
/// definition at the first column, so only a line that begins with `pub fn`
/// is read.
fn defines_test(text: String) -> Bool {
  lines_after("\n" <> text, "\npub fn ", [])
  |> list.any(fn(name) {
    string.ends_with(name, "_test") || string.ends_with(name, "_test_")
  })
}

/// Index every module of every package by name, each package reading its
/// own source directories.
fn modules(
  tree: Tree,
  index: Index,
  all: List(Package),
) -> Result(Dict(String, Module), String) {
  use acc, package <- list.try_fold(all, dict.new())
  use acc, sub <- list.try_fold(package.sources, acc)
  let base = tree.join(package.dir, sub)
  tree.files_under(tree, base)
  |> list.filter(string.ends_with(_, ".gleam"))
  |> list.try_fold(acc, fn(acc, path) {
    let name = module_name(path, base)
    let found =
      dict.get(index.sources, path)
      |> result.map(fn(source) { source.imports })
      |> result.unwrap([])

    // Gleam refuses a module name defined twice, so the plan cannot pick one.
    case dict.has_key(acc, name) {
      True -> Error("two packages define the Gleam module " <> name)
      False -> Ok(dict.insert(acc, name, Module(package.dir, path, found)))
    }
  })
}

/// The module a file under a source directory defines: its path below the
/// directory without `.gleam`. Sliced by bytes, since both are ASCII-led
/// paths and counting graphemes would cost more than the rest of a plan.
fn module_name(path: String, base: String) -> String {
  let bytes = <<path:utf8>>
  let start = string.byte_size(base) + 1
  let length = bit_array.byte_size(bytes) - start - 6
  bit_array.slice(bytes, start, length)
  |> result.try(bit_array.to_string)
  |> result.unwrap(path)
}

/// Read path dependencies breadth first. Only the suite's own package
/// contributes development dependencies, as in Gleam.
fn packages(
  tree: Tree,
  frontier: List(List(Result(String, String))),
  found: Dict(String, Package),
) -> Result(Dict(String, Package), String) {
  // Each round reads one level of path dependencies.
  case frontier {
    [] -> Ok(found)
    [dirs, ..rest] -> {
      use #(found, next) <- result.try(
        list.try_fold(dirs, #(found, []), fn(acc, resolved) {
          use dir <- result.try(
            result.map_error(resolved, fn(path) {
              "path dependency outside the repository: " <> path
            }),
          )
          dependency(tree, acc, dir)
        }),
      )
      packages(tree, list.append(rest, next), found)
    }
  }
}

/// Read one path dependency's manifest unless it was read already.
fn dependency(tree: Tree, acc: Walk, dir: String) -> Result(Walk, String) {
  let #(found, next) = acc
  use <- bool.guard(dict.has_key(found, dir), Ok(acc))
  use text <- result.try(
    tree.read(tree, tree.join(dir, "gleam.toml"))
    |> result.map_error(fn(_) { "path dependency has no gleam.toml: " <> dir }),
  )
  use dep <- result.map(
    package(dir, text, Production)
    |> result.map_error(fn(_) { "path dependency has no name: " <> dir }),
  )
  #(dict.insert(found, dir, dep), [dep.deps, ..next])
}

/// Read a package's name and the directories of its path dependencies from
/// its `gleam.toml`. Only the subset of TOML that Gleam manifests use for
/// these keys is read: a `name = "…"` line, inline `{ path = "…" }` tables,
/// and `[dependencies.x]` tables with a `path` key.
fn package(dir: String, text: String, scope: Scope) -> Result(Package, Nil) {
  let #(_, name, paths) =
    string.split(text, "\n")
    |> list.fold(#("", "", []), fn(acc, raw) { manifest_line(acc, raw, scope) })

  // Only the suite's own package has test and dev modules.
  let sources = case scope {
    Development -> ["src", "test", "dev"]
    Production -> ["src"]
  }

  let deps =
    list.map(list.reverse(paths), fn(path) {
      tree.resolve(dir, path) |> result.replace_error(path)
    })

  // A manifest without a name is not a Gleam package.
  case name {
    "" -> Error(Nil)
    _ -> Ok(Package(dir, name, sources, deps))
  }
}

/// Fold one manifest line into the current section, the package name, and
/// the dependency paths seen so far.
fn manifest_line(
  acc: #(String, String, List(String)),
  raw: String,
  scope: Scope,
) -> #(String, String, List(String)) {
  let #(section, name, paths) = acc
  let line = string.trim(raw)
  let pair = key_value(line)

  // A header opens a section, and a key matters only in a known section.
  case string.starts_with(line, "["), section, pair {
    True, _, _ -> #(header(line), name, paths)
    False, "", Ok(#("name", value)) -> #(section, unquote(value), paths)
    False, _, Ok(#(key, value)) -> {
      // A table key names a dependency inline, and an entry has a path key.
      let found = case dependency_table(section, scope), key {
        Table, _ -> inline_path(value)
        Entry, "path" -> Ok(unquote(value))
        Entry, _ | Other, _ -> Error(Nil)
      }

      // Only a path dependency is a repository directory.
      let paths = case found {
        Ok(path) -> [path, ..paths]
        Error(Nil) -> paths
      }

      #(section, name, paths)
    }
    False, _, Error(Nil) -> acc
  }
}

/// Classify a section name against the dependency tables that apply.
fn dependency_table(section: String, scope: Scope) -> Section {
  // Development reads both dependency tables.
  let names = case scope {
    Development -> ["dependencies", "dev-dependencies", "dev_dependencies"]
    Production -> ["dependencies"]
  }

  let entry = list.any(names, fn(n) { string.starts_with(section, n <> ".") })

  // A table names dependencies by key, and an entry describes one.
  case list.contains(names, section), entry {
    True, _ -> Table
    False, True -> Entry
    False, False -> Other
  }
}

/// The name inside a `[section]` header line.
fn header(line: String) -> String {
  line
  |> string.drop_start(1)
  |> string.split_once("]")
  |> result.map(fn(pair) { string.trim(pair.0) })
  |> result.unwrap("")
}

/// Split a `key = value` line, skipping comment lines.
fn key_value(line: String) -> Result(#(String, String), Nil) {
  use <- bool.guard(string.starts_with(line, "#"), Error(Nil))
  use #(key, value) <- result.map(string.split_once(line, "="))
  #(unquote(string.trim(key)), string.trim(value))
}

/// The `path` of an inline table such as `{ path = "../core" }`.
fn inline_path(value: String) -> Result(String, Nil) {
  use <- bool.guard(!string.starts_with(value, "{"), Error(Nil))
  value
  |> string.drop_start(1)
  |> string.split(",")
  |> list.find_map(fn(part) {
    case key_value(string.trim(string.replace(part, "}", ""))) {
      Ok(#("path", path)) -> Ok(unquote(path))
      Ok(_) | Error(Nil) -> Error(Nil)
    }
  })
}

/// A TOML string value without its quotes or a trailing comment. A `#`
/// inside the quotes is kept.
fn unquote(text: String) -> String {
  let text = string.trim(text)
  let quoted = string.starts_with(text, "\"")
  let inside = string.split_once(string.drop_start(text, 1), "\"")

  // A quoted value ends at its closing quote, and a bare one at a comment.
  case quoted, inside, string.split_once(text, "#") {
    True, Ok(#(body, _)), _ -> body
    True, Error(Nil), _ -> text
    False, _, Ok(#(before, _)) -> string.trim(before)
    False, _, Error(Nil) -> text
  }
}

/// The modules a Gleam source file imports. `gleam format` starts every
/// import at the first column, so only a line that begins with `import` is
/// read, and the module is the path before any `.{…}` or `as`. An import
/// written elsewhere is missed and fails the unit's build loudly, and a
/// string that happens to hold such a line only adds an input.
///
/// ## Examples
///
/// ```gleam
/// assert gleam_suite.imports("import gleam/list\nimport app/x.{y} as z\n")
///   == ["gleam/list", "app/x"]
/// ```
pub fn imports(text: String) -> List(String) {
  lines_after("\n" <> text, "\nimport ", []) |> list.unique
}

/// The name after `marker` at each place it occurs, in order. Each search
/// runs from the end of the last match with the runtime's substring search,
/// so a module is read once however many lines it has.
fn lines_after(
  text: String,
  marker: String,
  found: List(String),
) -> List(String) {
  // The scan ends when no marker remains.
  case string.split_once(text, marker) {
    Error(Nil) -> list.reverse(found)
    Ok(#(_, rest)) -> {
      let #(name, _) = take_name(skip_spaces(<<rest:utf8>>), <<>>)

      // An empty or unreadable name is not recorded.
      let found = case bit_array.to_string(name) {
        Ok("") | Error(Nil) -> found
        Ok(text) -> [text, ..found]
      }

      lines_after(rest, marker, found)
    }
  }
}

/// Skip spaces and tabs.
fn skip_spaces(bytes: BitArray) -> BitArray {
  case bytes {
    <<32, rest:bits>> | <<9, rest:bits>> -> skip_spaces(rest)
    _ -> bytes
  }
}

/// Take the longest prefix of name bytes: lowercase letters, digits, `_`,
/// and `/`, which covers module paths and function names.
fn take_name(bytes: BitArray, acc: BitArray) -> #(BitArray, BitArray) {
  case bytes {
    <<c, rest:bits>>
      if { c >= 48 && c <= 57 } || { c >= 97 && c <= 122 } || c == 95 || c == 47
    -> take_name(rest, <<acc:bits, c>>)
    _ -> #(acc, bytes)
  }
}
