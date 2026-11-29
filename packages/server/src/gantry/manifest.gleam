//// Read a revision's build file, `gantry.yaml` or `gantry.json`, as the JSON
//// text `gantry_core/graph` decodes.
////
//// YAML is the readable form a typed `gantry/pipeline` program generates,
//// and JSON is the form a repository may write by hand. A revision holds one
//// of them: two would leave which one governs to a rule nobody reads. The
//// YAML is converted node by node, and anything the schema cannot hold (a
//// map key that is not a string, a key given twice, a float, or more than
//// one document) is refused, so the conversion is total and the core keeps
//// one decoder and one set of rules.
////
//// ## Flow
////
//// `read` lists which build file the revision has, reads it within the
//// size bound, and converts YAML with `to_json`, which walks the nodes with
//// `node`.

import gantry/fault.{type Fault}
import gantry/git
import gantry/internal/ffi_yaml
import gleam/bit_array
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string

/// The most bytes a build file may take.
pub const limit = 1_048_576

/// The manifest JSON of a revision.
///
/// ## Examples
///
/// ```gleam
/// // manifest.read(git.mirror_runner(s), commit)
/// ```
pub fn read(run: git.Runner, revision: String) -> Result(String, Fault) {
  use listed <- result.try(run(
    [
      "ls-tree",
      "--name-only",
      revision <> "^{tree}",
      "--",
      "gantry.yaml",
      "gantry.json",
    ],
    4096,
  ))
  let present =
    bit_array.to_string(listed)
    |> result.unwrap("")
    |> string.split("\n")
    |> list.filter(fn(line) { line != "" })

  // Exactly one build file governs the revision.
  use path <- result.try(case present {
    ["gantry.json"] -> Ok("gantry.json")
    ["gantry.yaml"] -> Ok("gantry.yaml")
    [] -> Error(fault.Invalid("revision has no gantry.yaml or gantry.json"))
    _ -> Error(fault.Invalid("revision has both gantry.yaml and gantry.json"))
  })

  use bytes <- result.try(
    run(["cat-file", "blob", revision <> ":" <> path], limit)
    |> result.map_error(fn(_) {
      fault.Invalid(path <> " is unreadable or larger than 1 MiB")
    }),
  )
  use text <- result.try(
    bit_array.to_string(bytes)
    |> result.map_error(fn(_) { fault.Invalid(path <> " is not UTF-8") }),
  )

  // A JSON build file is already the decoder's input.
  case path {
    "gantry.yaml" -> to_json(text) |> result.map_error(fault.Invalid)
    _ -> Ok(text)
  }
}

/// Convert one YAML document to the JSON text it denotes.
///
/// ## Examples
///
/// ```gleam
/// assert manifest.to_json("targets:\n  check: [a]\n")
///   == Ok("{\"targets\":{\"check\":[\"a\"]}}")
/// ```
pub fn to_json(text: String) -> Result(String, String) {
  use documents <- result.try(
    ffi_yaml.parse(text)
    |> result.map_error(fn(reason) { "gantry.yaml does not parse: " <> reason }),
  )

  // A build file is one document, and an empty file describes nothing.
  case documents {
    [document] ->
      node(document, "")
      |> result.map(json.to_string)
    [] -> Error("gantry.yaml is empty")
    _ -> Error("gantry.yaml holds more than one document")
  }
}

/// Convert one node, naming its place for an error.
fn node(value: ffi_yaml.Node, at: String) -> Result(json.Json, String) {
  // The top level has no path to name.
  let here = case at {
    "" -> "the top level"
    _ -> at
  }

  // Each YAML kind maps to the JSON kind the schema uses, and a float has
  // no place in the schema.
  case value {
    ffi_yaml.Null -> Ok(json.null())
    ffi_yaml.Text(text) -> Ok(json.string(text))
    ffi_yaml.Flag(flag) -> Ok(json.bool(flag))
    ffi_yaml.Whole(number) -> Ok(json.int(number))
    ffi_yaml.Fraction ->
      Error("gantry.yaml has a number with a fraction at " <> here)
    ffi_yaml.Other ->
      Error("gantry.yaml has a value the build schema cannot hold at " <> here)
    ffi_yaml.Sequence(items) ->
      list.index_map(items, fn(item, index) {
        node(item, at <> "[" <> int.to_string(index) <> "]")
      })
      |> result.all
      |> result.map(json.preprocessed_array)
    ffi_yaml.Mapping(pairs) -> {
      use fields <- result.try(
        list.try_map(pairs, fn(pair) {
          case pair.0 {
            ffi_yaml.Text(key) ->
              node(pair.1, at <> "/" <> key) |> result.map(fn(v) { #(key, v) })
            ffi_yaml.Null
            | ffi_yaml.Flag(_)
            | ffi_yaml.Whole(_)
            | ffi_yaml.Fraction
            | ffi_yaml.Sequence(_)
            | ffi_yaml.Mapping(_)
            | ffi_yaml.Other ->
              Error("gantry.yaml has a key that is not a string at " <> here)
          }
        }),
      )
      let keys = list.map(fields, fn(field) { field.0 })

      // A key given twice would leave one value silently ignored.
      case list.unique(keys) == keys {
        True -> Ok(json.object(fields))
        False -> Error("gantry.yaml repeats a key at " <> here)
      }
    }
  }
}
