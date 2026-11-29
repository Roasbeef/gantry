//// Explain which actions of a target an edit makes run again.
////
//// The action cache decides what runs, by recipe. This module answers the
//// same question ahead of time, for a person or an agent: given a target's
//// actions at two revisions, each with the files its inputs select, which
//// action's key would move and why. It ignores the image, the pool, and
//// the sandbox, which a repository's configuration holds rather than its
//// tree, so it assumes they are unchanged between the two revisions.
////
//// ## Flow
////
//// The caller plans the target at both revisions and passes each action
//// with its `Listing`. `compare` asks `judge` for a `Verdict` per action
//// at the head, and `encode` and `count` summarize them: `New` when no action of that name existed at the base,
//// `Redefined` when its argv, paths, or edges changed, `Changed` with the
//// paths whose content moved, and `Upstream` when an artifact dependency
//// is affected, since its outputs feed the key. `changed_paths` computes
//// the path difference.

import gantry_core/graph.{type Action}
import gleam/dict.{type Dict}
import gleam/json
import gleam/list
import gleam/set
import gleam/string

/// The files an action's inputs select at one revision, each with the
/// identity Git gives its content (mode and blob ID), sorted by path.
pub type Listing =
  List(#(String, String))

/// Why an action would run again.
pub type Reason {
  /// No action of this name existed at the base.
  New

  /// Its definition changed: argv, inputs, outputs, edges, or timeout.
  Redefined

  /// These staged paths were added, removed, or changed.
  Changed(paths: List(String))

  /// An artifact dependency is affected, so the files it hands this action
  /// may change.
  Upstream(dependency: String)
}

/// The verdict for one action at the head.
pub type Verdict {
  Affected(name: String, reason: Reason)
  Unaffected(name: String)
}

/// Compare a target's actions at the head against the base, in the head's
/// order.
///
/// ## Examples
///
/// ```gleam
/// // affected.compare(head_actions, base_actions)
/// ```
pub fn compare(
  head: List(#(Action, Listing)),
  base: List(#(Action, Listing)),
) -> List(Verdict) {
  let before =
    list.map(base, fn(pair) { #({ pair.0 }.name, pair) }) |> dict.from_list
  list.fold(head, #(dict.new(), []), fn(acc, pair) {
    let #(seen, verdicts) = acc
    let #(action, listing) = pair
    let verdict = judge(action, listing, before, seen)
    #(dict.insert(seen, action.name, verdict), [verdict, ..verdicts])
  })
  |> fn(acc) { list.reverse(acc.1) }
}

/// Judge one action, given the verdicts of the actions before it. Actions
/// arrive in dependency order, so an artifact dependency is already judged.
fn judge(
  action: Action,
  listing: Listing,
  before: Dict(String, #(Action, Listing)),
  seen: Dict(String, Verdict),
) -> Verdict {
  let upstream =
    list.find(action.dependencies, fn(dependency) {
      case dict.get(seen, dependency) {
        Ok(Affected(..)) -> True
        Ok(Unaffected(_)) | Error(Nil) -> False
      }
    })

  // Only an action present at the base has paths to compare.
  let paths = case dict.get(before, action.name) {
    Ok(#(_, old)) -> changed_paths(old, listing)
    Error(Nil) -> []
  }

  // The first reason that holds is reported, from the most to the least
  // fundamental.
  case dict.get(before, action.name), upstream, paths {
    Error(Nil), _, _ -> Affected(action.name, New)
    Ok(#(old, _)), _, _ if old != action -> Affected(action.name, Redefined)
    Ok(_), _, [_, ..] -> Affected(action.name, Changed(paths))
    Ok(_), Ok(dependency), [] -> Affected(action.name, Upstream(dependency))
    Ok(_), Error(Nil), [] -> Unaffected(action.name)
  }
}

/// The paths whose presence or content differs between two listings,
/// sorted.
///
/// ## Examples
///
/// ```gleam
/// assert affected.changed_paths([#("a", "1"), #("b", "1")], [#("a", "2")])
///   == ["a", "b"]
/// ```
pub fn changed_paths(old: Listing, new: Listing) -> List(String) {
  let a = set.from_list(old)
  let b = set.from_list(new)
  set.union(set.difference(a, b), set.difference(b, a))
  |> set.to_list
  |> list.map(fn(pair) { pair.0 })
  |> list.unique
  |> list.sort(string.compare)
}

/// Encode verdicts for the CLI's JSON output.
///
/// ## Examples
///
/// ```gleam
/// // affected.encode(verdicts) |> json.to_string
/// ```
pub fn encode(verdicts: List(Verdict)) -> json.Json {
  json.array(verdicts, fn(verdict) {
    case verdict {
      Unaffected(name) ->
        json.object([
          #("name", json.string(name)),
          #("affected", json.bool(False)),
        ])
      Affected(name, reason) ->
        json.object([
          #("name", json.string(name)),
          #("affected", json.bool(True)),
          ..encode_reason(reason)
        ])
    }
  })
}

/// The fields that describe a reason.
fn encode_reason(reason: Reason) -> List(#(String, json.Json)) {
  case reason {
    New -> [#("reason", json.string("new"))]
    Redefined -> [#("reason", json.string("redefined"))]
    Changed(paths) -> [
      #("reason", json.string("changed")),
      #("paths", json.array(paths, json.string)),
    ]
    Upstream(dependency) -> [
      #("reason", json.string("upstream")),
      #("dependency", json.string(dependency)),
    ]
  }
}

/// The number of affected verdicts.
///
/// ## Examples
///
/// ```gleam
/// assert affected.count([affected.Unaffected("a")]) == 0
/// ```
pub fn count(verdicts: List(Verdict)) -> Int {
  list.count(verdicts, fn(verdict) {
    case verdict {
      Affected(..) -> True
      Unaffected(_) -> False
    }
  })
}
