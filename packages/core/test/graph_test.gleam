import gantry_core/graph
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
