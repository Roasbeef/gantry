//// Scheduling hints: what this controller remembers of each action's last
//// run, and the order they give a new run's work.
////
//// `record` notes an accepted result's duration and outcome, from the grant
//// the dashboard history kept for its lease. `order` reads a repository's
//// hints and hands them to `gantry_core/schedule`. Hints live in memory on
//// the controller that saw the result, so a restart or another voter starts
//// with none, and the order falls back to the manifest's.

import gantry/internal/ffi_history
import gantry/store
import gantry_core/queue
import gantry_core/schedule
import gleam/dict
import gleam/list
import gleam/option.{None, Some}

/// Order a run's tasks by the repository's hints.
///
/// ## Examples
///
/// ```gleam
/// // hints.order("o/p", tasks)
/// ```
pub fn order(repo: String, tasks: List(queue.Task)) -> List(queue.Task) {
  let known =
    ffi_history.hints(repo)
    |> list.map(fn(row) {
      let #(action, seconds, failed) = row

      // A negative duration marks one the grant did not record.
      let seconds = case seconds >= 0 {
        True -> Some(seconds)
        False -> None
      }

      // The bridge stores a failure as a flag.
      let outcome = case failed {
        True -> schedule.Failed
        False -> schedule.Passed
      }

      #(action, schedule.Hint(seconds, outcome))
    })
    |> dict.from_list
  let by_name = list.map(tasks, fn(task) { #(task.action.name, task) })
  schedule.order(list.map(tasks, fn(task) { task.action }), known)
  |> list.filter_map(fn(action) { list.key_find(by_name, action.name) })
}

/// Remember an accepted result. An interruption says nothing about the
/// action, so only a pass or a rejection is recorded.
///
/// ## Examples
///
/// ```gleam
/// // hints.record("run-1", "go.api", 7, completion, now)
/// ```
pub fn record(
  run: String,
  action: String,
  serial: Int,
  completion: queue.Completion,
  now: Int,
) -> Nil {
  // An interruption says nothing about the action.
  let failed = case completion {
    queue.Succeeded(_, _) -> Ok(False)
    queue.Rejected(_, _) -> Ok(True)
    queue.Interrupted -> Error(Nil)
  }

  // Grants older than the history window are gone, so the duration is unknown.
  let seconds = case ffi_history.granted_at(serial) {
    Ok(at) -> now - at
    Error(Nil) -> -1
  }

  // The repository names the hint, and a run that cannot be read is skipped.
  case failed, store.find(run) {
    Ok(failed), Ok(Some(found)) ->
      ffi_history.hint(found.repo, action, seconds, failed)
    _, _ -> Nil
  }
}
