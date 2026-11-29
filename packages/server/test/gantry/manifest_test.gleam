import gantry/manifest
import gantry/pipeline.{Go}
import gantry_core/graph
import gleam/int
import gleam/list
import gleam/string

fn sample() -> pipeline.Pipeline {
  let build =
    pipeline.action("build", ["make", "build"])
    |> pipeline.inputs(["src", "Makefile"])
    |> pipeline.outputs(["out/app"])
  let tricky =
    pipeline.action("tricky", ["echo", "no", "1.10", "on", "a: b", "{unit}"])
    |> pipeline.inputs([])
    |> pipeline.needs(build)
    |> pipeline.timeout(30)
  let unit =
    pipeline.suite("unit", Go, root: ".", run: ["go", "test", "{unit}"])
    |> pipeline.caches(["go"])
    |> pipeline.after(build)
  pipeline.new()
  |> pipeline.target("check", [tricky, unit])
  |> pipeline.target("true", [build])
}

pub fn rendered_yaml_reads_back_as_the_same_manifest_test() {
  let assert Ok(yaml) = pipeline.render(sample())
  let assert Ok(json) = pipeline.render_json(sample())
  let assert Ok(from_yaml) = manifest.to_json(yaml)

  // Words YAML could read as booleans or numbers come back as strings.
  assert graph.parse(from_yaml) == graph.parse(json)
  let assert Ok(_) = graph.parse(from_yaml)
}

pub fn yaml_the_schema_cannot_hold_is_refused_test() {
  let assert Error(_) = manifest.to_json("targets: {check: [a]}\ntargets: {}\n")
  let assert Error(_) = manifest.to_json("timeout: 1.5\n")
  let assert Error(_) = manifest.to_json("a: 1\n---\nb: 2\n")
  let assert Error(_) = manifest.to_json("")
  assert manifest.to_json("targets:\n  check: [a]\n")
    == Ok("{\"targets\":{\"check\":[\"a\"]}}")
}

pub fn a_document_of_nested_aliases_is_refused_test() {
  // Each level doubles the last. Aliases are refused outright, since a
  // generated file never has one and yamerl can resolve one wrongly.
  let levels =
    int.range(from: 1, to: 31, with: [], run: fn(acc, n) { [n, ..acc] })
    |> list.reverse
    |> list.map(fn(n) {
      "l"
      <> int.to_string(n)
      <> ": &l"
      <> int.to_string(n)
      <> " [*l"
      <> int.to_string(n - 1)
      <> ", *l"
      <> int.to_string(n - 1)
      <> "]\n"
    })
  let text = "l0: &l0 [x]\n" <> string.concat(levels)
  let assert Error(reason) = manifest.to_json(text)
  assert string.contains(reason, "aliases are not allowed")
}

pub fn a_value_the_schema_cannot_hold_is_refused_test() {
  let assert Error(_) = manifest.to_json("when: !!binary aGVsbG8=\n")
}
