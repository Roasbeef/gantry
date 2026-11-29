import gantry_core/affected.{
  Affected, Changed, New, Redefined, Unaffected, Upstream,
}
import gantry_core/graph

fn action(name: String, deps: List(String)) -> graph.Action {
  graph.action(name, ["true"], ["src"], [], deps, [], 60)
}

pub fn compare_names_the_first_reason_that_holds_test() {
  let build = action("build", [])
  let test_ = action("test", ["build"])
  let lint = action("lint", [])
  let base = [
    #(build, [#("src/a", "100644 1")]),
    #(test_, []),
    #(action("lint", ["build"]), []),
  ]
  let head = [
    #(build, [#("src/a", "100644 2")]),
    #(test_, []),
    #(lint, []),
    #(action("docs", []), []),
  ]
  assert affected.compare(head, base)
    == [
      Affected("build", Changed(["src/a"])),
      Affected("test", Upstream("build")),
      Affected("lint", Redefined),
      Affected("docs", New),
    ]
}

pub fn an_order_only_edge_does_not_propagate_test() {
  let build = action("build", [])
  let after = graph.action("after", ["true"], [], [], [], ["build"], 60)
  let base = [#(build, [#("src/a", "1")]), #(after, [])]
  let head = [#(build, [#("src/a", "2")]), #(after, [])]
  assert affected.compare(head, base)
    == [Affected("build", Changed(["src/a"])), Unaffected("after")]
}

pub fn changed_paths_covers_added_removed_and_edited_test() {
  assert affected.changed_paths([#("a", "1"), #("b", "1")], [
      #("a", "2"),
      #("c", "1"),
    ])
    == ["a", "b", "c"]
}
