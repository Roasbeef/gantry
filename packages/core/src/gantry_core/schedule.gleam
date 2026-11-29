//// Order a run's actions so that a claim, which takes the first ready
//// action in a run, starts the work that matters most first.
////
//// ## Flow
////
//// The controller passes the run's actions with a `Hint` for each action it
//// has seen before: how long it last took and how it ended. `order` puts
//// first every action that failed last time and everything it depends on,
//// so a regression is reported as early as the graph allows. Within each
//// group it puts the longest remaining critical path first (`rank`), so a
//// long chain starts before short leaves and the run's makespan approaches
//// its critical path. Ties keep the manifest's order.
////
//// The order only chooses among ready actions: a claim still checks every
//// edge, so any permutation is safe, and a missing or stale hint costs only
//// time. An action with no duration counts as the `median` of the known
//// ones. `urgent` collects the failures and their prerequisites with
//// `close`.

import gantry_core/graph.{type Action}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/order
import gleam/set.{type Set}

/// How an action last ended.
pub type Outcome {
  Passed
  Failed
}

/// What the controller remembers of an action's last run.
pub type Hint {
  Hint(seconds: Option(Int), outcome: Outcome)
}

/// The actions in the order a claim should prefer them.
///
/// ## Examples
///
/// ```gleam
/// // schedule.order(actions, dict.from_list([#("slow", hint)]))
/// ```
pub fn order(actions: List(Action), hints: Dict(String, Hint)) -> List(Action) {
  let known =
    dict.values(hints)
    |> list.filter_map(fn(hint) { option.to_result(hint.seconds, Nil) })
  let fallback = median(known)
  let estimate = fn(name) {
    dict.get(hints, name)
    |> option.from_result
    |> option.then(fn(hint) { hint.seconds })
    |> option.unwrap(fallback)
  }
  let ranks = rank(actions, estimate)
  let urgent = urgent(actions, hints)

  // Failures and their prerequisites lead, then the longest remaining path.
  list.index_map(actions, fn(action, index) { #(action, index) })
  |> list.sort(fn(a, b) {
    let first = set.contains(urgent, { a.0 }.name)
    let second = set.contains(urgent, { b.0 }.name)
    let length = fn(action: Action) {
      dict.get(ranks, action.name) |> option.from_result |> option.unwrap(0)
    }

    // A failure and its prerequisites lead whatever their length.
    case first, second {
      True, False -> order.Lt
      False, True -> order.Gt
      True, True | False, False ->
        int.compare(length(b.0), length(a.0))
        |> order.break_tie(int.compare(a.1, b.1))
    }
  })
  |> list.map(fn(pair) { pair.0 })
}

/// Each action's critical path to the end of the run: its own estimate plus
/// the longest path among the actions that wait for it.
fn rank(
  actions: List(Action),
  estimate: fn(String) -> Int,
) -> Dict(String, Int) {
  let waiting =
    list.fold(actions, dict.new(), fn(table, action) {
      list.fold(list.append(action.dependencies, action.after), table, fn(t, d) {
        dict.upsert(t, d, fn(old) { [action.name, ..option.unwrap(old, [])] })
      })
    })

  // Dependents come later in a compiled graph, so walking it backwards ranks
  // every dependent before the actions it waits for.
  list.fold(list.reverse(actions), dict.new(), fn(ranks, action) {
    let below =
      dict.get(waiting, action.name)
      |> option.from_result
      |> option.unwrap([])
      |> list.filter_map(dict.get(ranks, _))
      |> list.fold(0, int.max)
    dict.insert(ranks, action.name, estimate(action.name) + below)
  })
}

/// The actions that failed last time, and every action they wait for.
fn urgent(actions: List(Action), hints: Dict(String, Hint)) -> Set(String) {
  let edges =
    list.map(actions, fn(a) { #(a.name, list.append(a.dependencies, a.after)) })
    |> dict.from_list
  let failed =
    list.filter_map(actions, fn(action) {
      case dict.get(hints, action.name) {
        Ok(Hint(_, Failed)) -> Ok(action.name)
        Ok(Hint(_, Passed)) | Error(Nil) -> Error(Nil)
      }
    })
  close(failed, edges, set.new())
}

/// Every name reachable from a frontier through `edges`.
fn close(
  frontier: List(String),
  edges: Dict(String, List(String)),
  seen: Set(String),
) -> Set(String) {
  case frontier {
    [] -> seen
    [name, ..rest] ->
      case set.contains(seen, name) {
        True -> close(rest, edges, seen)
        False -> {
          let next =
            dict.get(edges, name) |> option.from_result |> option.unwrap([])
          close(list.append(next, rest), edges, set.insert(seen, name))
        }
      }
  }
}

/// The median of some durations, or 1 when there are none.
fn median(values: List(Int)) -> Int {
  let sorted = list.sort(values, int.compare)

  // An empty list has no middle.
  case list.drop(sorted, list.length(sorted) / 2) {
    [middle, ..] -> middle
    [] -> 1
  }
}
