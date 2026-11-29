//// A read-only view of one revision's files, for planning test suites.
////
//// The controller lists every regular file of a revision and reads only the
//// files a planner asks for (`go_suite.wants`, `gleam_suite.wants`). The
//// planners are pure functions of this view, so the same revision always
//// yields the same units, on either target.
////
//// Paths are relative to the repository root and use `/`. A directory is
//// known only through the files under it, as in Git, so an empty directory
//// does not exist here either.

import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{None, Some}
import gleam/set.{type Set}
import gleam/string

/// The files of one revision, and the contents of the ones that were read.
pub opaque type Tree {
  Tree(
    files: Set(String),
    contents: Dict(String, String),
    direct: Dict(String, List(String)),
    children: Dict(String, Set(String)),
  )
}

/// One test unit a planner found: its stable identifier and the paths that
/// must be staged for it to build and run. An identifier never contains `/`.
pub type Unit {
  Unit(id: String, inputs: List(String))
}

/// What a planner decided for a suite.
pub type Plan {
  /// One action per unit. The list may be empty when the suite has no tests.
  Units(units: List(Unit))

  /// The planner could not attribute files to units, so the suite runs as
  /// one action over its whole root. The reason is shown to the user.
  Widened(reason: String)
}

/// Build a view from the revision's file paths and the contents read so far.
/// A path is a file; its parent directories are derived.
///
/// ## Examples
///
/// ```gleam
/// let t = tree.new(["a/b.go"], dict.new())
/// assert tree.files_in(t, "a") == ["a/b.go"]
/// ```
pub fn new(paths: List(String), contents: Dict(String, String)) -> Tree {
  let files = set.from_list(paths)
  let #(direct, children) =
    set.fold(files, #(dict.new(), dict.new()), fn(acc, path) {
      let #(direct, children) = acc
      let dir = parent(path)
      let direct =
        dict.upsert(direct, dir, fn(existing) {
          [path, ..option.unwrap(existing, [])]
        })
      #(direct, link(children, dir))
    })
  Tree(
    files,
    contents,
    dict.map_values(direct, fn(_, l) { list.sort(l, string.compare) }),
    children,
  )
}

/// Record every ancestor link from a directory up to the root.
fn link(
  children: Dict(String, Set(String)),
  dir: String,
) -> Dict(String, Set(String)) {
  // Linking stops at the root.
  case dir {
    "." -> children
    _ -> {
      let up = parent(dir)
      let known = dict.get(children, up) |> option.from_result

      // A known link means every ancestor is linked already.
      case known {
        Some(set) ->
          case set.contains(set, dir) {
            True -> children
            False -> link(dict.insert(children, up, set.insert(set, dir)), up)
          }
        None -> link(dict.insert(children, up, set.from_list([dir])), up)
      }
    }
  }
}

/// The directory that holds a path, `"."` at the top.
///
/// ## Examples
///
/// ```gleam
/// assert tree.parent("a/b/c.go") == "a/b"
/// assert tree.parent("c.go") == "."
/// ```
pub fn parent(path: String) -> String {
  case list.reverse(string.split(path, "/")) {
    [_] | [] -> "."
    [_, ..rest] -> string.join(list.reverse(rest), "/")
  }
}

/// Join a directory and a relative path, treating `"."` as the root.
///
/// ## Examples
///
/// ```gleam
/// assert tree.join(".", "go.mod") == "go.mod"
/// assert tree.join("svc", "go.mod") == "svc/go.mod"
/// ```
pub fn join(dir: String, path: String) -> String {
  case dir, path {
    ".", _ -> path
    _, "." -> dir
    _, _ -> dir <> "/" <> path
  }
}

/// The last component of a path.
///
/// ## Examples
///
/// ```gleam
/// assert tree.base("a/b_test.go") == "b_test.go"
/// ```
pub fn base(path: String) -> String {
  case list.last(string.split(path, "/")) {
    Ok(name) -> name
    Error(Nil) -> path
  }
}

/// Resolve `.` and `..` components of a path relative to a directory. A path
/// that climbs above the repository root has no resolution.
///
/// ## Examples
///
/// ```gleam
/// assert tree.resolve("packages/server", "../core") == Ok("packages/core")
/// assert tree.resolve(".", "../out") == Error(Nil)
/// ```
pub fn resolve(dir: String, path: String) -> Result(String, Nil) {
  // The root has no components to start from.
  let start = case dir {
    "." -> []
    _ -> string.split(dir, "/")
  }

  let parts =
    list.try_fold(string.split(path, "/"), list.reverse(start), fn(acc, part) {
      // Each component either stays, is dropped, or pops one level.
      case part, acc {
        "", _ | ".", _ -> Ok(acc)
        "..", [_, ..rest] -> Ok(rest)
        "..", [] -> Error(Nil)
        _, _ -> Ok([part, ..acc])
      }
    })

  // An empty result is the root itself.
  case parts {
    Ok([]) -> Ok(".")
    Ok(rest) -> Ok(string.join(list.reverse(rest), "/"))
    Error(Nil) -> Error(Nil)
  }
}

/// Whether a file exists in the revision.
///
/// ## Examples
///
/// ```gleam
/// assert tree.exists(tree.new(["go.mod"], dict.new()), "go.mod")
/// ```
pub fn exists(tree: Tree, path: String) -> Bool {
  set.contains(tree.files, path)
}

/// The contents of a file the caller read, or `Error(Nil)` for a file that
/// is absent or was not read.
///
/// ## Examples
///
/// ```gleam
/// let t = tree.new(["go.mod"], dict.from_list([#("go.mod", "module m")]))
/// assert tree.read(t, "go.mod") == Ok("module m")
/// ```
pub fn read(tree: Tree, path: String) -> Result(String, Nil) {
  dict.get(tree.contents, path)
}

/// The files directly in a directory, sorted.
///
/// ## Examples
///
/// ```gleam
/// let t = tree.new(["a/x", "a/b/y"], dict.new())
/// assert tree.files_in(t, "a") == ["a/x"]
/// ```
pub fn files_in(tree: Tree, dir: String) -> List(String) {
  dict.get(tree.direct, dir) |> option.from_result |> option.unwrap([])
}

/// The directories directly in a directory, sorted.
///
/// ## Examples
///
/// ```gleam
/// let t = tree.new(["a/x", "a/b/y"], dict.new())
/// assert tree.dirs_in(t, "a") == ["a/b"]
/// ```
pub fn dirs_in(tree: Tree, dir: String) -> List(String) {
  dict.get(tree.children, dir)
  |> option.from_result
  |> option.map(set.to_list)
  |> option.unwrap([])
  |> list.sort(string.compare)
}

/// Whether a directory holds any file, at any depth.
///
/// ## Examples
///
/// ```gleam
/// assert tree.is_dir(tree.new(["a/b/y"], dict.new()), "a")
/// ```
pub fn is_dir(tree: Tree, dir: String) -> Bool {
  dir == "."
  || dict.has_key(tree.children, dir)
  || dict.has_key(tree.direct, dir)
}

/// Every file at any depth under a directory, sorted.
///
/// ## Examples
///
/// ```gleam
/// let t = tree.new(["a/x", "a/b/y", "c"], dict.new())
/// assert tree.files_under(t, "a") == ["a/b/y", "a/x"]
/// ```
pub fn files_under(tree: Tree, dir: String) -> List(String) {
  let own = files_in(tree, dir)
  list.flat_map(dirs_in(tree, dir), fn(child) { files_under(tree, child) })
  |> list.append(own)
  |> list.sort(string.compare)
}

/// Drop every path that another path in the list already contains, and sort
/// the rest. Staging a directory stages everything below it, so the shorter
/// list stages the same files and keeps a unit's recipe stable.
///
/// ## Examples
///
/// ```gleam
/// assert tree.minimal(["a/b", "a", "c", "c"]) == ["a", "c"]
/// ```
pub fn minimal(paths: List(String)) -> List(String) {
  let sorted =
    list.unique(
      list.sort(paths, fn(a, b) { string.compare(a <> "/", b <> "/") }),
    )

  // Staging the root stages everything.
  case list.contains(sorted, ".") {
    True -> ["."]
    False ->
      list.fold(sorted, [], fn(kept, path) {
        // Sorting with a trailing slash puts a directory before its contents.
        case kept {
          [last, ..] ->
            case string.starts_with(path, last <> "/") {
              True -> kept
              False -> [path, ..kept]
            }
          [] -> [path]
        }
      })
      |> list.sort(string.compare)
  }
}

/// Whether staging `inputs` stages a file. `"."` stages every file, and a
/// directory stages everything below it.
///
/// ## Examples
///
/// ```gleam
/// assert tree.covers(["pkg/a"], "pkg/a/a.go")
/// assert !tree.covers(["pkg/a"], "pkg/ab/b.go")
/// ```
pub fn covers(inputs: List(String), path: String) -> Bool {
  list.any(inputs, fn(input) {
    input == "." || path == input || string.starts_with(path, input <> "/")
  })
}
