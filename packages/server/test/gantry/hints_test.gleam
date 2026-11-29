import gantry/hints
import gantry/internal/ffi_history
import gantry_core/graph
import gantry_core/queue
import gantry_core/sandbox
import gleam/list

fn task(name: String) -> queue.Task {
  queue.whole_task(
    graph.action(name, ["true"], [], [], [], [], 60),
    "source",
    name,
    "pool",
    "image",
    sandbox.Strict,
  )
}

pub fn recorded_hints_order_the_next_run_test() {
  ffi_history.start(1000)
  let repo = "hints/project"
  ffi_history.hint(repo, "slow", 300, False)
  ffi_history.hint(repo, "fast", 2, False)
  ffi_history.hint(repo, "broken", 1, True)
  let ordered =
    hints.order(repo, [task("fast"), task("slow"), task("broken"), task("new")])

  // The failure leads, then the longest. The newcomer counts as the median
  // of 1, 2 and 300, ties `fast`, and keeps its place after it.
  assert list.map(ordered, fn(t) { t.action.name })
    == ["broken", "slow", "fast", "new"]

  // Another repository's hints do not apply.
  assert list.map(
      hints.order("other/project", [task("fast"), task("slow")]),
      fn(t) { t.action.name },
    )
    == ["fast", "slow"]
}

pub fn a_grant_gives_a_result_its_duration_test() {
  ffi_history.start(1000)
  ffi_history.granted(91_001, "run", "act", "w", "pool", 1100, 1900)
  assert ffi_history.granted_at(91_001) == Ok(1100)
  assert ffi_history.granted_at(91_002) == Error(Nil)
}
