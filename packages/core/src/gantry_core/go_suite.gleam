//// Plan a Go module's tests as one unit per package.
////
//// A unit is a package directory that holds a `_test.go` file. Its inputs
//// are the module files (`go.mod`, `go.sum`, a root `vendor`), its own
//// files, and the files of every module-local package it reaches by import.
//// The unit's own test files contribute imports, and a dependency's test
//// files neither contribute imports nor are staged.
////
//// The planner reads import blocks itself instead of running `go list`, so
//// the controller never runs repository code or a toolchain. It ignores
//// build constraints, which can only add inputs, never drop one. A package's
//// own files are the files directly in its directory, plus each
//// subdirectory that holds no package (`testdata`, embedded assets). Go's
//// embed patterns cannot leave the package directory, so they are covered.
////
//// ## Flow
////
//// `plan` reads the module file (`module_path`, `replacements`), finds the
//// module's `package_dirs` outside any nested module, reads each file's
//// `imports` with `parse_packages`, and builds one unit per tested package
//// with `units`. A unit's inputs are its `own_files` and those of every
//// package in its import `closure`.
////
//// ## Rules
////
//// Every rule errs toward staging more. An input left out fails loudly in
//// the worker, which stages only declared inputs and has no network, and a
//// planner that cannot attribute a file widens the suite instead of guessing.
////
//// | Observation | Decision |
//// | --- | --- |
//// | No `go.mod` at the suite root, or no `module` line | refuse the manifest |
//// | A `.go` file whose import block does not parse | widen, naming the file |
//// | A local `replace` outside the repository | widen |
//// | A local `replace` inside the repository | stage that directory in every unit |
//// | A path that cannot be staged | stage the package directory whole |
//// | A package directory that cannot be staged | widen |

import gantry_core/graph
import gantry_core/tree.{type Tree, Unit}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import gleam/set.{type Set}
import gleam/string

/// Whether the planner needs a file's contents.
///
/// ## Examples
///
/// ```gleam
/// assert go_suite.wants("pkg/a/a.go")
/// assert !go_suite.wants("pkg/a/testdata/in.txt")
/// ```
pub fn wants(path: String) -> Bool {
  string.ends_with(path, ".go") || tree.base(path) == "go.mod"
}

/// Which of a package's files a reader of the package needs.
type Part {
  /// The package under test: every file, tests included.
  WithTests

  /// A dependency: its test files are neither compiled nor staged.
  WithoutTests
}

/// A module-local package and the local imports of its files.
type Package {
  Package(dir: String, imports: List(String), test_imports: List(String))
}

/// Plan the units of a Go module rooted at `root`.
///
/// ## Examples
///
/// ```gleam
/// // go_suite.plan(tree, ".")
/// ```
pub fn plan(tree: Tree, root: String) -> Result(tree.Plan, String) {
  use text <- result.try(
    tree.read(tree, tree.join(root, "go.mod"))
    |> result.map_error(fn(_) { "go suite root has no go.mod: " <> root }),
  )
  use module <- result.try(
    module_path(text) |> result.replace_error("go.mod has no module line"),
  )
  let planned = {
    use replaced <- result.try(replacements(root, text))
    let nested = nested_modules(tree, root)
    let dirs = package_dirs(tree, root, nested)
    use packages <- result.try(parse_packages(tree, root, module, dirs))
    units(tree, root, replaced, nested, packages)
  }

  // A module the planner cannot read in full runs as one action.
  case planned {
    Ok(units) -> Ok(tree.Units(units))
    Error(reason) -> Ok(tree.Widened(reason))
  }
}

/// Assemble one unit per package that has a compiled test file.
fn units(
  tree: Tree,
  root: String,
  replaced: List(String),
  nested: Set(String),
  packages: Dict(String, Package),
) -> Result(List(tree.Unit), String) {
  let blocked = set.union(nested, set.from_list(dict.keys(packages)))
  let shared =
    [tree.join(root, "go.mod"), tree.join(root, "go.sum")]
    |> list.filter(tree.exists(tree, _))
    |> list.append(
      list.filter([tree.join(root, "vendor")], tree.is_dir(tree, _)),
    )
    |> list.append(replaced)
  let tested =
    dict.values(packages)
    |> list.filter(fn(package) {
      tree.files_in(tree, package.dir)
      |> list.any(fn(path) {
        string.ends_with(path, "_test.go") && source(path)
      })
    })
    |> list.sort(fn(a, b) { string.compare(a.dir, b.dir) })
  list.try_map(tested, fn(package) {
    use own <- result.try(own_files(tree, package.dir, blocked, WithTests))
    use inputs <- result.map(
      list.try_fold(closure(packages, package), own, fn(acc, dir) {
        use files <- result.map(own_files(tree, dir, blocked, WithoutTests))
        list.append(files, acc)
      }),
    )
    Unit(
      unit_id(root, package.dir),
      argument(root, package.dir),
      tree.compact(tree, list.append(shared, inputs)),
    )
  })
}

/// The identifier of a package's unit: its directory below the root with
/// `/` written as `.`. The root package is `_root`, a name Go ignores as a
/// directory, so it cannot collide with a package.
fn unit_id(root: String, dir: String) -> String {
  case dir == root, root {
    True, _ -> "_root"
    False, "." -> string.replace(dir, "/", ".")
    False, _ ->
      string.replace(string.drop_start(dir, string.length(root) + 1), "/", ".")
  }
}

/// The argument that names a package to `go test`, relative to the suite
/// root. It is built from the directory itself, since a directory name may
/// hold a `.` that the unit's identifier cannot tell from a `/`.
///
/// ## Examples
///
/// ```gleam
/// assert go_suite.argument("svc", "svc/api/v1.2") == "./api/v1.2"
/// assert go_suite.argument("svc", "svc") == "."
/// ```
pub fn argument(root: String, dir: String) -> String {
  case dir == root, root {
    True, _ -> "."
    False, "." -> "./" <> dir
    False, _ -> "./" <> string.drop_start(dir, string.length(root) + 1)
  }
}

/// Every module-local package a unit compiles besides its own, sorted. The
/// unit's test files add imports, and a dependency's do not.
fn closure(packages: Dict(String, Package), start: Package) -> List(String) {
  let first = list.append(start.imports, start.test_imports)
  reach(packages, first, set.from_list([start.dir]))
  |> set.delete(start.dir)
  |> set.to_list
  |> list.sort(string.compare)
}

/// Walk non-test imports breadth first from a frontier of directories.
fn reach(
  packages: Dict(String, Package),
  frontier: List(String),
  seen: Set(String),
) -> Set(String) {
  case frontier {
    [] -> seen
    [dir, ..rest] ->
      case set.contains(seen, dir), dict.get(packages, dir) {
        True, _ -> reach(packages, rest, seen)
        False, Ok(package) ->
          reach(
            packages,
            list.append(package.imports, rest),
            set.insert(seen, dir),
          )

        // An import of a directory with no package fails the build loudly.
        False, Error(Nil) -> reach(packages, rest, seen)
      }
  }
}

/// The files a reader of one package needs: the files directly in its
/// directory, and every subdirectory that holds no package or module. A
/// subdirectory with packages further down is entered, so its loose files
/// (an embedded asset beside a nested package) are still staged.
///
/// A file whose name cannot be staged makes the whole directory the input,
/// which stages more, never less.
fn own_files(
  tree: Tree,
  dir: String,
  blocked: Set(String),
  part: Part,
) -> Result(List(String), String) {
  let files =
    tree.files_in(tree, dir)
    |> list.filter(fn(path) {
      case part {
        WithTests -> True
        WithoutTests -> !string.ends_with(path, "_test.go")
      }
    })
  let paths = list.append(files, loose(tree, dir, blocked))

  // Staging the directory whole covers a file name Gantry cannot stage.
  case list.all(paths, graph.valid_path), graph.valid_path(dir) {
    True, _ -> Ok(paths)
    False, True -> Ok([dir])
    False, False -> Error("cannot stage Go package directory " <> dir)
  }
}

/// The subdirectories of `dir` that belong to its package.
fn loose(tree: Tree, dir: String, blocked: Set(String)) -> List(String) {
  list.flat_map(tree.dirs_in(tree, dir), fn(child) {
    let inner =
      set.to_list(blocked)
      |> list.any(fn(other) { string.starts_with(other, child <> "/") })

    // A package or module is its own reader's input. A directory with one
    // further down is entered for its loose files.
    case set.contains(blocked, child), inner {
      True, _ -> []
      False, False -> [child]
      False, True ->
        list.append(tree.files_in(tree, child), loose(tree, child, blocked))
    }
  })
}

/// Whether the Go tool compiles a file: a `.go` name that does not start
/// with `_` or `.`.
fn source(path: String) -> Bool {
  let name = tree.base(path)
  string.ends_with(name, ".go")
  && !string.starts_with(name, "_")
  && !string.starts_with(name, ".")
}

/// Directories below the root that start their own module.
fn nested_modules(tree: Tree, root: String) -> Set(String) {
  tree.files_under(tree, root)
  |> list.filter(fn(path) { tree.base(path) == "go.mod" })
  |> list.map(tree.parent)
  |> list.filter(fn(dir) { dir != root })
  |> set.from_list
}

/// Directories the Go tool treats as packages of this module: a compiled
/// `.go` file, no ignored component (`testdata`, `vendor`, `_x`, `.x`), and
/// not inside a nested module.
fn package_dirs(tree: Tree, root: String, nested: Set(String)) -> List(String) {
  tree.files_under(tree, root)
  |> list.filter(source)
  |> list.map(tree.parent)
  |> list.unique
  |> list.filter(fn(dir) {
    // Components below the root decide whether Go ignores the directory.
    let rel = case dir == root, root {
      True, _ -> []
      False, "." -> string.split(dir, "/")
      False, _ ->
        string.split(string.drop_start(dir, string.length(root) + 1), "/")
    }

    let ignored =
      list.any(rel, fn(part) {
        part == "testdata"
        || part == "vendor"
        || string.starts_with(part, "_")
        || string.starts_with(part, ".")
      })
    let inside =
      set.to_list(nested)
      |> list.any(fn(module) {
        dir == module || string.starts_with(dir, module <> "/")
      })
    !ignored && !inside
  })
}

/// Read every package's imports, keeping only module-local ones as
/// directories.
fn parse_packages(
  tree: Tree,
  root: String,
  module: String,
  dirs: List(String),
) -> Result(Dict(String, Package), String) {
  list.try_fold(dirs, dict.new(), fn(acc, dir) {
    let files = list.filter(tree.files_in(tree, dir), source)
    use found <- result.map(
      list.try_map(files, fn(path) {
        use text <- result.try(
          tree.read(tree, path)
          |> result.map_error(fn(_) { "cannot read " <> path }),
        )
        use paths <- result.map(
          imports(text)
          |> result.map_error(fn(_) { "cannot parse imports in " <> path }),
        )
        #(
          string.ends_with(path, "_test.go"),
          list.filter_map(paths, local(root, module, _)),
        )
      }),
    )
    let #(tests, plain) = list.partition(found, fn(entry) { entry.0 })
    let flat = fn(entries: List(#(Bool, List(String)))) {
      list.flat_map(entries, fn(entry) { entry.1 }) |> list.unique
    }
    dict.insert(acc, dir, Package(dir, flat(plain), flat(tests)))
  })
}

/// The directory of a module-local import path.
fn local(root: String, module: String, path: String) -> Result(String, Nil) {
  let below = string.starts_with(path, module <> "/")

  // The module itself is the root, and a path below it is a directory.
  case path == module, below {
    True, _ -> Ok(root)
    False, True ->
      Ok(tree.join(root, string.drop_start(path, string.length(module) + 1)))
    False, False -> Error(Nil)
  }
}

/// The module path a `go.mod` declares.
///
/// ## Examples
///
/// ```gleam
/// assert go_suite.module_path("module example.com/m\n\ngo 1.22\n")
///   == Ok("example.com/m")
/// ```
pub fn module_path(text: String) -> Result(String, Nil) {
  string.split(text, "\n")
  |> list.find_map(fn(line) {
    let words =
      string.split(strip_comment(line), " ") |> list.filter(fn(w) { w != "" })

    // Only a `module` directive with one path names the module.
    case words {
      ["module", path] -> Ok(unquote(path))
      _ -> Error(Nil)
    }
  })
}

/// The repository directories that local `replace` directives point at, or
/// the reason the suite cannot be planned when one leaves the repository.
fn replacements(root: String, text: String) -> Result(List(String), String) {
  string.split(text, "\n")
  |> list.filter_map(replace_target)
  |> list.try_map(fn(path) {
    let dir = tree.resolve(root, unquote(path))
    let stageable = result.map(dir, graph.valid_path) |> result.unwrap(False)

    // A target is staged only if it stays inside the repository by a name
    // Gantry can stage.
    case dir, stageable {
      Ok(dir), True -> Ok(dir)
      Ok(_), False ->
        Error("go.mod replaces a module with an unstageable directory")
      Error(Nil), _ ->
        Error(
          "go.mod replaces a module with a directory outside the repository",
        )
    }
  })
}

/// The local directory a `replace` line points at. Both `replace a => ../b`
/// and a line inside a `replace (` block name their target after the arrow,
/// and only a target that starts with `./` or `../` is a directory.
fn replace_target(line: String) -> Result(String, Nil) {
  use #(_, target) <- result.try(string.split_once(strip_comment(line), "=>"))
  use path <- result.try(list.first(string.split(string.trim(target), " ")))
  let relative =
    string.starts_with(path, "./") || string.starts_with(path, "../")

  // Only a relative target is a directory.
  case relative {
    True -> Ok(path)
    False -> Error(Nil)
  }
}

/// A `go.mod` line without its trailing `//` comment, trimmed.
fn strip_comment(line: String) -> String {
  case string.split_once(line, "//") {
    Ok(#(before, _)) -> string.trim(before)
    Error(Nil) -> string.trim(line)
  }
}

/// A `go.mod` token without surrounding double quotes.
fn unquote(text: String) -> String {
  case string.starts_with(text, "\"") && string.ends_with(text, "\"") {
    True -> string.drop_end(string.drop_start(text, 1), 1)
    False -> text
  }
}

/// The import paths of a Go source file, read from its package clause and
/// the import declarations that follow it.
///
/// ## Examples
///
/// ```gleam
/// assert go_suite.imports("package a\n\nimport (\n\t\"fmt\"\n\tx \"m/b\"\n)\n")
///   == Ok(["fmt", "m/b"])
/// ```
pub fn imports(text: String) -> Result(List(String), Nil) {
  use rest <- result.try(skip(text))
  use rest <- result.try(keyword(rest, "package"))
  use #(_, rest) <- result.try(identifier(rest))
  declarations(rest, [])
}

/// Read import declarations until the first other declaration.
fn declarations(
  text: String,
  found: List(String),
) -> Result(List(String), Nil) {
  use rest <- result.try(separator(text))
  let after = keyword(rest, "import") |> result.try(skip)

  // Anything other than `import` ends the imports, and a group or a single
  // spec follows the keyword.
  case after, result.map(after, string.starts_with(_, "(")) {
    Error(Nil), _ -> Ok(list.reverse(found))
    Ok(rest), Ok(True) -> {
      use #(paths, rest) <- result.try(group(string.drop_start(rest, 1), []))
      declarations(rest, list.append(list.reverse(paths), found))
    }
    Ok(rest), _ -> {
      use #(path, rest) <- result.try(spec(rest))
      declarations(rest, [path, ..found])
    }
  }
}

/// Skip whitespace, comments, and one optional `;` between declarations.
fn separator(text: String) -> Result(String, Nil) {
  use rest <- result.try(skip(text))

  // Go allows one semicolon between declarations.
  let rest = case string.starts_with(rest, ";") {
    True -> string.drop_start(rest, 1)
    False -> rest
  }

  skip(rest)
}

/// Read the specs of a parenthesised import group.
fn group(
  text: String,
  found: List(String),
) -> Result(#(List(String), String), Nil) {
  use rest <- result.try(separator(text))
  use <- bool.lazy_guard(string.starts_with(rest, ")"), fn() {
    Ok(#(list.reverse(found), string.drop_start(rest, 1)))
  })
  use #(path, rest) <- result.try(spec(rest))
  group(rest, [path, ..found])
}

/// Read one import spec: an optional name (`.`, `_`, or an identifier) and a
/// quoted path.
fn spec(text: String) -> Result(#(String, String), Nil) {
  let quoted = string.starts_with(text, "\"") || string.starts_with(text, "`")

  // An unnamed spec starts with its path.
  let named = case quoted, string.starts_with(text, ".") {
    True, _ -> Ok(text)
    False, True -> Ok(string.drop_start(text, 1))
    False, False -> identifier(text) |> result.map(fn(pair) { pair.1 })
  }

  use rest <- result.try(named)
  use rest <- result.try(skip(rest))
  literal(rest)
}

/// Read an interpreted or raw string literal.
fn literal(text: String) -> Result(#(String, String), Nil) {
  case string.pop_grapheme(text) {
    Ok(#("\"", rest)) -> string.split_once(rest, "\"")
    Ok(#("`", rest)) -> string.split_once(rest, "`")
    _ -> Error(Nil)
  }
}

/// Consume a keyword that is followed by something other than an
/// identifier character.
fn keyword(text: String, word: String) -> Result(String, Nil) {
  use <- bool.guard(!string.starts_with(text, word), Error(Nil))
  let rest = string.drop_start(text, string.length(word))

  // A keyword ends where its identifier ends.
  let joined = case string.pop_grapheme(rest) {
    Ok(#(next, _)) -> ident_char(next)
    Error(Nil) -> False
  }

  use <- bool.guard(joined, Error(Nil))
  Ok(rest)
}

/// Read an identifier, which must be non-empty.
fn identifier(text: String) -> Result(#(String, String), Nil) {
  use rest <- result.try(skip(text))
  let #(name, rest) = take_ident(rest, "")
  use <- bool.guard(name == "", Error(Nil))
  Ok(#(name, rest))
}

/// Take the longest prefix made of identifier characters.
fn take_ident(text: String, acc: String) -> #(String, String) {
  case string.pop_grapheme(text) {
    Ok(#(char, rest)) ->
      case ident_char(char) {
        True -> take_ident(rest, acc <> char)
        False -> #(acc, text)
      }
    Error(Nil) -> #(acc, text)
  }
}

/// Letters, digits, and `_`, including non-ASCII letters, which Go allows.
fn ident_char(char: String) -> Bool {
  // An empty grapheme is no character.
  let n = case string.to_utf_codepoints(char) {
    [point, ..] -> string.utf_codepoint_to_int(point)
    [] -> 0
  }

  { n >= 48 && n <= 57 }
  || { n >= 65 && n <= 90 }
  || { n >= 97 && n <= 122 }
  || n == 95
  || n > 127
}

/// Skip whitespace and comments. An unterminated block comment is an error.
fn skip(text: String) -> Result(String, Nil) {
  let text = string.trim_start(text)

  // A line comment runs to the newline, and a block comment must close.
  case string.starts_with(text, "//"), string.starts_with(text, "/*") {
    True, _ ->
      case string.split_once(text, "\n") {
        Ok(#(_, rest)) -> skip(rest)
        Error(Nil) -> Ok("")
      }
    _, True ->
      case string.split_once(string.drop_start(text, 2), "*/") {
        Ok(#(_, rest)) -> skip(rest)
        Error(Nil) -> Error(Nil)
      }
    False, False -> Ok(text)
  }
}
