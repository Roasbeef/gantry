//// Write a Gantry build as typed Gleam, and render the `gantry.yaml` the
//// controller reads.
////
//// An edge takes the step it points at, not a name, so an edge to a step
//// that does not exist is an unbound variable and fails to compile, and a
//// cycle cannot be written: a step can only point at steps built before it.
//// A field has a type, so a misspelled field or a timeout given as text
//// fails to compile too, where a hand-written file would be decoded and the
//// misspelling ignored. What Gleam cannot check, such as whether a path or
//// a name may be staged, `render` checks with the controller's own rules
//// from `gantry_core/graph`, so a rendered file is one the controller
//// accepts.
////
//// The pipeline runs in the repository's own tooling, never on the
//// controller: a program prints `render`'s output to `gantry.yaml`, the
//// file is committed, and a step in the pipeline can check that the
//// committed file is current (see `docs/integrating.md`).
////
//// ```gleam
//// import gantry/pipeline.{Go}
////
//// pub fn main() {
////   let build = pipeline.action("build", ["make", "build"])
////     |> pipeline.inputs(["src", "Makefile"])
////     |> pipeline.outputs(["out/app"])
////   let unit = pipeline.suite("unit", Go, root: ".", run: ["go", "test", "{unit}"])
////     |> pipeline.after(build)
////   pipeline.new()
////   |> pipeline.target("check", [unit])
////   |> pipeline.print
//// }
//// ```
////
//// ## Flow
////
//// `action` and `suite` make steps, which `inputs`, `outputs`, `timeout`,
//// `needs`, `after`, `caches`, and `git_history` refine. `target` names the
//// steps a target runs, and `render` collects every step the targets reach
//// with `collect`, checks them with `validate`, and writes YAML with
//// `yaml`, or JSON with `render_json`. `manifest` builds the document,
//// with `when` adding an optional field and `language_name` spelling a
//// suite's planner.

import gantry_core/graph
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The planner a suite uses to split its tests into units.
pub type Language {
  Go
  Gleam
}

/// What a step is: one action, or a suite the controller splits.
type Kind {
  Single
  Split(language: Language, root: String)
}

/// One action or suite, with the steps it waits for.
pub opaque type Step {
  Step(
    kind: Kind,
    name: String,
    argv: List(String),
    inputs: Option(List(String)),
    outputs: List(String),
    needs: List(Step),
    after: List(Step),
    timeout: Option(Int),
    history: graph.Metadata,
    caches: List(String),
  )
}

/// A build: its targets and the steps each runs.
pub opaque type Pipeline {
  Pipeline(targets: List(#(String, List(Step))))
}

/// An empty pipeline.
///
/// ## Examples
///
/// ```gleam
/// // pipeline.new() |> pipeline.target("check", [test])
/// ```
pub fn new() -> Pipeline {
  Pipeline([])
}

/// One action that runs `argv`. It stages the whole tree until `inputs`
/// narrows it.
///
/// ## Examples
///
/// ```gleam
/// // pipeline.action("lint", ["make", "lint"])
/// ```
pub fn action(name: String, argv: List(String)) -> Step {
  Step(Single, name, argv, None, [], [], [], None, graph.NoGit, [])
}

/// A suite the controller splits into one action per test unit of a Go
/// module or a Gleam package at `root`. `{unit}` in `run` names the unit.
///
/// ## Examples
///
/// ```gleam
/// // pipeline.suite("unit", Go, root: ".", run: ["go", "test", "{unit}"])
/// ```
pub fn suite(
  name: String,
  language: Language,
  root root: String,
  run argv: List(String),
) -> Step {
  Step(
    Split(language, root),
    name,
    argv,
    None,
    [],
    [],
    [],
    None,
    graph.NoGit,
    [],
  )
}

/// The repository paths a step stages. For a suite they are staged in
/// every unit beside the unit's own.
///
/// ## Examples
///
/// ```gleam
/// // step |> pipeline.inputs(["src"])
/// ```
pub fn inputs(step: Step, paths: List(String)) -> Step {
  Step(..step, inputs: Some(paths))
}

/// The files an action leaves for the steps that `needs` it.
///
/// ## Examples
///
/// ```gleam
/// // step |> pipeline.outputs(["out/app"])
/// ```
pub fn outputs(step: Step, paths: List(String)) -> Step {
  Step(..step, outputs: paths)
}

/// The step's wall limit in seconds.
///
/// ## Examples
///
/// ```gleam
/// // step |> pipeline.timeout(600)
/// ```
pub fn timeout(step: Step, seconds: Int) -> Step {
  Step(..step, timeout: Some(seconds))
}

/// Stage `on`'s outputs into this step, which waits for it and keys on its
/// output bytes.
///
/// ## Examples
///
/// ```gleam
/// // test |> pipeline.needs(build)
/// ```
pub fn needs(step: Step, on: Step) -> Step {
  Step(..step, needs: list.append(step.needs, [on]))
}

/// Wait for `prior` to pass, with no files passed and no effect on the key.
///
/// ## Examples
///
/// ```gleam
/// // deploy_check |> pipeline.after(lint)
/// ```
pub fn after(step: Step, prior: Step) -> Step {
  Step(..step, after: list.append(step.after, [prior]))
}

/// The persistent caches the step mounts under `/cache`, when the operator
/// allows the repository caches.
///
/// ## Examples
///
/// ```gleam
/// // step |> pipeline.caches(["go"])
/// ```
pub fn caches(step: Step, names: List(String)) -> Step {
  Step(..step, caches: names)
}

/// Stage a shallow `.git` for the commit, which makes the commit part of
/// the step's key.
///
/// ## Examples
///
/// ```gleam
/// // step |> pipeline.git_history
/// ```
pub fn git_history(step: Step) -> Step {
  Step(..step, history: graph.Shallow)
}

/// Name a target and the steps it runs. Everything they wait for runs too.
///
/// ## Examples
///
/// ```gleam
/// // pipeline.new() |> pipeline.target("check", [unit, lint])
/// ```
pub fn target(pipeline: Pipeline, name: String, steps: List(Step)) -> Pipeline {
  Pipeline(list.append(pipeline.targets, [#(name, steps)]))
}

/// The `gantry.yaml` text of a pipeline, or every problem the controller
/// would refuse it for.
///
/// ## Examples
///
/// ```gleam
/// // pipeline.render(p) == Ok("# Generated by gantry_pipeline…")
/// ```
pub fn render(pipeline: Pipeline) -> Result(String, List(String)) {
  let roots = list.flat_map(pipeline.targets, fn(t) { t.1 })
  use steps <- result.try(collect(roots, []))
  let document = manifest(steps, pipeline.targets)
  use Nil <- result.map(validate(steps, document))
  "# Generated by gantry_pipeline. Edit the pipeline and render it again.\n"
  <> yaml(document, 0)
}

/// The same build as the JSON the controller decodes, for a repository that
/// keeps `gantry.json`, and for checking that the YAML reads back the same.
///
/// ## Examples
///
/// ```gleam
/// // pipeline.render_json(p)
/// ```
pub fn render_json(pipeline: Pipeline) -> Result(String, List(String)) {
  let roots = list.flat_map(pipeline.targets, fn(t) { t.1 })
  use steps <- result.try(collect(roots, []))
  let document = manifest(steps, pipeline.targets)
  use Nil <- result.map(validate(steps, document))
  json.to_string(to_json(document))
}

/// Render the pipeline to standard output, or report what is wrong with it
/// on standard error and print nothing a build could read.
///
/// ## Examples
///
/// ```gleam
/// // pipeline.print(p)
/// ```
pub fn print(pipeline: Pipeline) -> Nil {
  case render(pipeline) {
    Ok(text) -> io.print(text)
    Error(problems) -> list.each(problems, io.println_error)
  }
}

/// Every step the roots reach, each before the steps that wait for it. Two
/// different steps with one name are a problem, and the same step reached
/// twice is collected once.
fn collect(
  frontier: List(Step),
  found: List(Step),
) -> Result(List(Step), List(String)) {
  // Prerequisites are collected before the step that waits for them.
  case frontier {
    [] -> Ok(found)
    [step, ..rest] -> {
      use found <- result.try(collect(
        list.append(step.needs, step.after),
        found,
      ))
      let same = list.find(found, fn(other) { other.name == step.name })

      // A name names one step, wherever it is reached from.
      case same {
        Ok(other) if other == step -> collect(rest, found)
        Ok(_) -> Error(["two different steps are named " <> step.name])
        Error(Nil) -> collect(rest, list.append(found, [step]))
      }
    }
  }
}

/// A small document tree that renders as both JSON and YAML.
type Value {
  Text(String)
  Number(Int)
  Items(List(Value))
  Fields(List(#(String, Value)))
}

/// The manifest document of the collected steps and the targets.
fn manifest(steps: List(Step), targets: List(#(String, List(Step)))) -> Value {
  let names = fn(steps: List(Step)) {
    Items(list.map(steps, fn(step) { Text(step.name) }))
  }
  let fields = fn(step: Step) {
    let optional = [
      option.map(step.inputs, fn(paths) {
        #("inputs", Items(list.map(paths, Text)))
      }),
      when(step.outputs != [], #("outputs", Items(list.map(step.outputs, Text)))),
      when(step.needs != [], #("deps", names(step.needs))),
      when(step.after != [], #("after", names(step.after))),
      option.map(step.timeout, fn(seconds) { #("timeout", Number(seconds)) }),
      when(step.history == graph.Shallow, #("git", Text("shallow"))),
      when(step.caches != [], #("caches", Items(list.map(step.caches, Text)))),
    ]
    list.flatten([
      [#("name", Text(step.name))],
      case step.kind {
        Single -> []
        Split(language, root) -> [
          #("language", Text(language_name(language))),
          #("root", Text(root)),
        ]
      },
      [#("argv", Items(list.map(step.argv, Text)))],
      option.values(optional),
    ])
    |> Fields
  }
  let #(singles, splits) =
    list.partition(steps, fn(step) { step.kind == Single })
  Fields(
    list.flatten([
      [#("actions", Items(list.map(singles, fields)))],
      when(splits != [], #("suites", Items(list.map(splits, fields))))
        |> option.to_result(Nil)
        |> result.map(fn(pair) { [pair] })
        |> result.unwrap([]),
      [
        #("targets", Fields(list.map(targets, fn(t) { #(t.0, names(t.1)) }))),
      ],
    ]),
  )
}

/// A field present only when its condition holds.
fn when(condition: Bool, field: a) -> Option(a) {
  case condition {
    True -> Some(field)
    False -> None
  }
}

/// The manifest spelling of a language.
fn language_name(language: Language) -> String {
  case language {
    Go -> "go"
    Gleam -> "gleam"
  }
}

/// Check the document as the controller would: decode it with
/// `graph.parse`, which checks the suites, then check each action with
/// `graph.validate_action`, and require that each target names a step.
fn validate(steps: List(Step), document: Value) -> Result(Nil, List(String)) {
  let text = json.to_string(to_json(document))

  // A document the controller cannot decode is the first problem.
  let parsed = case graph.parse(text) {
    Ok(_) -> []
    Error(reason) -> [reason]
  }

  let actions =
    list.filter_map(steps, fn(step) {
      let action =
        graph.Action(
          step.name,
          step.argv,
          option.unwrap(step.inputs, ["."]),
          step.outputs,
          list.map(step.needs, fn(s) { s.name }),
          list.map(step.after, fn(s) { s.name }),
          option.unwrap(step.timeout, 300),
          step.history,
          list.map(step.caches, graph.Cache(_, "")),
        )

      // A suite is checked by `graph.parse`, and an action here.
      case step.kind, graph.validate_action(action) {
        Single, Error(reason) -> Ok(step.name <> ": " <> reason)
        Single, Ok(Nil) | Split(_, _), _ -> Error(Nil)
      }
    })

  // Every problem is reported at once.
  case list.append(parsed, actions) {
    [] -> Ok(Nil)
    problems -> Error(problems)
  }
}

/// The JSON a document denotes, which the controller would decode.
fn to_json(value: Value) -> json.Json {
  case value {
    Text(text) -> json.string(text)
    Number(number) -> json.int(number)
    Items(items) -> json.preprocessed_array(list.map(items, to_json))
    Fields(fields) ->
      json.object(list.map(fields, fn(field) { #(field.0, to_json(field.1)) }))
  }
}

/// Render a document as block YAML at an indent: a list of scalars on one
/// line in flow style, a list of maps as `-` entries. Every string is
/// written by `quote`, so no value can turn into a boolean or a number on
/// the way back.
fn yaml(value: Value, indent: Int) -> String {
  let pad = string.repeat(" ", indent)

  // Each shape renders in its own layout.
  case value {
    Fields(fields) ->
      list.map(fields, fn(field) {
        let #(key, inner) = field

        // A nested map or a list of maps opens a block under its key.
        case inner {
          Fields([_, ..]) | Items([Fields(_), ..]) ->
            pad <> quote(key) <> ":\n" <> yaml(inner, indent + 2)
          Fields([])
          | Items([])
          | Items([Text(_), ..])
          | Items([Number(_), ..])
          | Items([Items(_), ..])
          | Text(_)
          | Number(_) -> pad <> quote(key) <> ": " <> inline(inner) <> "\n"
        }
      })
      |> string.concat
    Items(items) ->
      list.map(items, fn(item) {
        // A map entry opens a block, and a scalar takes one line.
        case item {
          Fields(_) -> {
            let body = yaml(item, indent + 2)
            pad <> "- " <> string.drop_start(body, indent + 2)
          }
          Text(_) | Number(_) | Items(_) -> pad <> "- " <> inline(item) <> "\n"
        }
      })
      |> string.concat
    Text(_) | Number(_) -> pad <> inline(value) <> "\n"
  }
}

/// A value on one line.
fn inline(value: Value) -> String {
  case value {
    Text(text) -> quote(text)
    Number(number) -> int.to_string(number)
    Items(items) -> "[" <> string.join(list.map(items, inline), ", ") <> "]"
    Fields(fields) ->
      "{"
      <> string.join(
        list.map(fields, fn(f) { quote(f.0) <> ": " <> inline(f.1) }),
        ", ",
      )
      <> "}"
  }
}

/// A scalar YAML reads back as the same string: plain when it is a simple
/// word that no YAML schema reads as anything else, and otherwise
/// double-quoted with JSON escapes, which YAML reads unchanged.
fn quote(text: String) -> String {
  let reserved = ["true", "false", "null", "yes", "no", "on", "off", "y", "n"]

  // A plain word stays a string under YAML 1.1 and 1.2 alike.
  case
    plain(<<text:utf8>>, First)
    && !list.contains(reserved, string.lowercase(text))
  {
    True -> text
    False -> json.to_string(json.string(text))
  }
}

/// Where a plain-word scan stands.
type Place {
  First
  Later
}

/// Whether bytes form a plain word: a letter or `_` first, then letters,
/// digits, `_`, `.`, `/`, or `-`.
fn plain(bytes: BitArray, place: Place) -> Bool {
  // An empty text is no word, and any byte outside the set ends it.
  case bytes, place {
    <<>>, First -> False
    <<>>, Later -> True
    <<c, rest:bits>>, _ -> {
      let letter = { c >= 65 && c <= 90 } || { c >= 97 && c <= 122 } || c == 95
      let later = { c >= 48 && c <= 57 } || c == 46 || c == 47 || c == 45

      // A letter or `_` may come anywhere, the rest only after the first byte.
      case letter || { place == Later && later } {
        True -> plain(rest, Later)
        False -> False
      }
    }
    _, _ -> False
  }
}
