import gantry_core/graph
import gantry_core/schedule.{Failed, Hint, Passed}
import gleam/dict
import gleam/list
import gleam/option.{None, Some}

fn action(name: String, deps: List(String)) -> graph.Action {
  graph.action(name, ["true"], [], [], deps, [], 60)
}

fn names(actions: List(graph.Action)) -> List(String) {
  list.map(actions, fn(a) { a.name })
}

pub fn the_longest_critical_path_starts_first_test() {
  // build (10 s) feeds slow_test (100 s), while quick (5 s) stands alone.
  let actions = [
    action("quick", []),
    action("build", []),
    action("slow_test", ["build"]),
  ]
  let hints =
    dict.from_list([
      #("quick", Hint(Some(5), Passed)),
      #("build", Hint(Some(10), Passed)),
      #("slow_test", Hint(Some(100), Passed)),
    ])
  assert names(schedule.order(actions, hints))
    == ["build", "slow_test", "quick"]
}

pub fn a_failure_and_what_it_waits_for_come_first_test() {
  let actions = [
    action("long", []),
    action("lib", []),
    action("flaky", ["lib"]),
  ]
  let hints =
    dict.from_list([
      #("long", Hint(Some(500), Passed)),
      #("lib", Hint(Some(1), Passed)),
      #("flaky", Hint(Some(1), Failed)),
    ])
  assert names(schedule.order(actions, hints)) == ["lib", "flaky", "long"]
}

pub fn without_hints_the_manifest_order_stands_test() {
  let actions = [action("a", []), action("b", []), action("c", [])]
  assert names(schedule.order(actions, dict.new())) == ["a", "b", "c"]
}

pub fn an_unknown_duration_counts_as_the_median_test() {
  let actions = [
    action("new", []),
    action("short", []),
    action("mid", []),
    action("long", []),
  ]
  let hints =
    dict.from_list([
      #("new", Hint(None, Passed)),
      #("short", Hint(Some(2), Passed)),
      #("mid", Hint(Some(10), Passed)),
      #("long", Hint(Some(50), Passed)),
    ])

  // The median of 2, 10 and 50 is 10, so the new action ties `mid` and
  // keeps its manifest place ahead of it.
  assert names(schedule.order(actions, hints))
    == ["long", "new", "mid", "short"]
}
