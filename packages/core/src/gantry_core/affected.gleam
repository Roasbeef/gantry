//// Explain which actions of a target an edit makes run again.
////
//// The action cache decides what runs, by recipe. This module answers the
//// same question ahead of time, for a person or an agent: given a target's
//// actions at two revisions, each with a fingerprint of what its inputs
//// name, which action's key would move and why. It ignores the image, the pool, and
//// the sandbox, which a repository's configuration holds rather than its
//// tree, so it assumes they are unchanged between the two revisions.
////
//// ## Flow
////
//// The caller plans the target at both revisions and passes each action
//// with its `Fingerprint`. `compare` asks `judge` for a `Verdict` per
//// action at the head: `New` when no action of that name existed at the
//// base, `Redefined` when its command or edges changed, `Changed` when its
//// inputs or their fingerprint moved, with the files the caller's
//// explain function names for the old and new action, and
//// `Upstream` when an artifact dependency is affected, since its outputs
//// feed the key. `encode` and `count` summarize the verdicts, and
//// `changed_paths` is the path difference an explain function can use. Only a
//// changed action is explained, so a large target keeps one short string
//// per action rather than a listing of every file.

import gantry_core/graph.{type Action}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/json
import gleam/list
import gleam/result
import gleam/set
import gleam/string

/// A digest of what an action's inputs name at one revision. Equal
/// fingerprints mean the same staged files.
pub type Fingerprint =
  String

/// Files with the identity Git gives their content (mode and blob ID).
pub type Listing =
  List(#(String, String))

/// Why an action would run again.
pub type Reason {
  /// No action of this name existed at the base.
  New

  /// Its command changed: argv, outputs, edges, timeout, or Git metadata.
  Redefined

  /// These staged files were added, removed, or changed, including a file
  /// that joined or left the action's inputs.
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
  head: List(#(Action, Fingerprint)),
  base: List(#(Action, Fingerprint)),
  explain: fn(Action, Action) -> List(String),
) -> List(Verdict) {
  let before =
    list.map(base, fn(pair) { #({ pair.0 }.name, pair) }) |> dict.from_list
  list.fold(head, #(dict.new(), []), fn(acc, pair) {
    let #(seen, verdicts) = acc
    let #(action, fingerprint) = pair
    let verdict = judge(action, fingerprint, before, seen, explain)
    #(dict.insert(seen, action.name, verdict), [verdict, ..verdicts])
  })
  |> fn(acc) { list.reverse(acc.1) }
}

/// Judge one action, given the verdicts of the actions before it. Actions
/// arrive in dependency order, so an artifact dependency is already judged.
fn judge(
  action: Action,
  fingerprint: Fingerprint,
  before: Dict(String, #(Action, Fingerprint)),
  seen: Dict(String, Verdict),
  explain: fn(Action, Action) -> List(String),
) -> Verdict {
  let upstream =
    list.find(action.dependencies, fn(dependency) {
      case dict.get(seen, dependency) {
        Ok(Affected(..)) -> True
        Ok(Unaffected(_)) | Error(Nil) -> False
      }
    })

  // A unit's inputs move when a file joins or leaves its closure, which is
  // a change of files rather than of the command.
  let previous = dict.get(before, action.name)
  let command = fn(a: Action) { graph.Action(..a, inputs: []) }
  let redefined =
    result.map(previous, fn(pair) { command(pair.0) != command(action) })
    |> result.unwrap(False)
  let moved =
    result.map(previous, fn(pair) { pair.1 != fingerprint || pair.0 != action })
    |> result.unwrap(False)

  // The first reason that holds is reported, from the most to the least
  // fundamental.
  case previous, redefined, moved, upstream {
    Error(Nil), _, _, _ -> Affected(action.name, New)
    Ok(_), True, _, _ -> Affected(action.name, Redefined)
    Ok(#(old, _)), False, True, _ ->
      Affected(action.name, Changed(explain(old, action)))
    Ok(_), False, False, Ok(dependency) ->
      Affected(action.name, Upstream(dependency))
    Ok(_), False, False, Error(Nil) -> Unaffected(action.name)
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
  use <- bool.guard(old == new, [])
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
