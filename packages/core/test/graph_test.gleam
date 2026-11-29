import gantry_core/graph
import gantry_core/request
import gleam/json
import gleam/list
import gleam/string

pub fn distinct_sort_neighbors_cannot_hide_an_output_prefix_test() {
  let manifest =
    "{
    \"actions\": [
      {\"name\": \"one\", \"argv\": [\"true\"], \"outputs\": [\"lib\"]},
      {\"name\": \"two\", \"argv\": [\"true\"], \"outputs\": [\"lib-alt\"]},
      {\"name\": \"three\", \"argv\": [\"true\"], \"outputs\": [\"lib/file\"]}
    ],
    \"targets\": {\"check\": [\"one\", \"two\", \"three\"]}
  }"
  let assert Error(_) = graph.compile(manifest, "check")
    as "file ownership overlaps"
}

pub fn a_cold_build_round_trips_and_a_misspelling_is_refused_test() {
  let body =
    "{\"id\": \"nightly-1\", \"repo\": \"o/p\", \"revision\": \""
    <> "0123456789abcdef0123456789abcdef01234567"
    <> "\", \"target\": \"check\", \"cache\": \"cold\"}"
  let assert Ok(build) = request.parse_build(body)
  assert request.cache(build) == request.Cold
  let again = request.encode_build(build) |> json.to_string
  assert request.parse_build(again) == Ok(build)

  // A shared build encodes without the key, as before it existed.
  let shared = string.replace(body, ", \"cache\": \"cold\"", "")
  let assert Ok(plain) = request.parse_build(shared)
  assert request.cache(plain) == request.Shared
  assert !string.contains(json.to_string(request.encode_build(plain)), "cache")
  let assert Error(_) =
    request.parse_build(string.replace(body, "\"cold\"", "\"warm\""))
}

pub fn valid_path_refuses_exactly_the_unsafe_components_test() {
  let accepted = [
    "a",
    "a/b",
    ".gitignore",
    ".g",
    ".gi",
    "a.git",
    "..a",
    "a-b_c.d",
  ]
  let refused = [
    "", "/", "a/", "/a", "a//b", ".", "..", ".git", "a/./b", "a/../b", "a/.git",
    "a/.git/b", "a b", "é", "a\\b",
  ]
  assert list.all(accepted, graph.valid_path)
  assert !list.any(refused, graph.valid_path)
  assert !graph.valid_path(string.repeat("a", 241))
  assert graph.valid_path(string.repeat("a", 240))
}

pub fn caches_decode_from_a_manifest_and_round_trip_scoped_test() {
  let manifest =
    "{\"actions\": [{\"name\": \"t\", \"argv\": [\"go\"], \"caches\": [\"go\"]}],
      \"targets\": {\"check\": [\"t\"]}}"
  let assert Ok([action]) = graph.compile(manifest, "check")
  assert action.caches == [graph.Cache("go", "")]
  let scoped = graph.Action(..action, caches: [graph.Cache("go", "o/p")])
  let text = graph.encode_action(scoped) |> json.to_string
  let assert Ok(again) = json.parse(text, graph.action_decoder())
  assert again == scoped

  // An action without caches keeps the encoding, and so the recipe, it had.
  assert !string.contains(
    graph.encode_action(graph.Action(..action, caches: [])) |> json.to_string,
    "caches",
  )
  let assert Error(_) =
    graph.validate_action(
      graph.Action(..action, caches: [graph.Cache("a/b", "")]),
    )
}
