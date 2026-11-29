//// Report which actions of a target a range of commits makes run again,
//// from a local checkout and without a controller.
////
//// ## Flow
////
//// `report` resolves both revisions with `resolve`, plans the target at
//// each with `side`, which calls `prepare.plan` exactly as a controller
//// would, lists the files each action's inputs select with `listings`, and
//// hands both sides to
//// `gantry_core/affected.compare`. A base without the manifest or the
//// target plans as no actions, so every action at the head is new.

import gantry/fault.{type Fault}
import gantry/git
import gantry/prepare
import gantry_core/affected
import gantry_core/graph
import gantry_core/tree
import gleam/bit_array
import gleam/json
import gleam/list
import gleam/result
import gleam/string

/// The most bytes a manifest may take.
const manifest_limit = 1_048_576

/// Plan `target` at `base` and `head` and explain what would run.
///
/// ## Examples
///
/// ```gleam
/// // affected.report(git.checkout_runner("."), "check", "origin/main", "HEAD")
/// ```
pub fn report(
  run: git.Runner,
  target: String,
  base: String,
  head: String,
) -> Result(json.Json, Fault) {
  use head_oid <- result.try(resolve(run, head))
  use base_oid <- result.try(resolve(run, base))
  use #(head_planned, head_side) <- result.try(side(run, head_oid, target))

  // A base that cannot plan the target has nothing to reuse.
  use base_side <- result.try(case side(run, base_oid, target) {
    Ok(#(_, pairs)) -> Ok(pairs)
    Error(fault.Invalid(_)) | Error(fault.NotFound(_)) -> Ok([])
    Error(other) -> Error(other)
  })

  let verdicts = affected.compare(head_side, base_side)
  Ok(
    json.object([
      #("target", json.string(target)),
      #("base", json.string(base_oid)),
      #("head", json.string(head_oid)),
      #("actions", json.int(list.length(verdicts))),
      #("affected", json.int(affected.count(verdicts))),
      #(
        "widened",
        json.array(head_planned.widened, fn(pair) {
          json.object([
            #("suite", json.string(pair.0)),
            #("reason", json.string(pair.1)),
          ])
        }),
      ),
      #("verdicts", affected.encode(verdicts)),
    ]),
  )
}

/// Resolve a revision to a full commit ID.
fn resolve(run: git.Runner, revision: String) -> Result(String, Fault) {
  use bytes <- result.try(
    run(
      ["rev-parse", "--verify", "--end-of-options", revision <> "^{commit}"],
      4096,
    )
    |> result.map_error(fn(_) { fault.Invalid("unknown revision " <> revision) }),
  )
  bit_array.to_string(bytes)
  |> result.map(string.trim)
  |> result.map_error(fn(_) { fault.Invalid("unknown revision " <> revision) })
}

/// Plan the target at one commit and pair each action with its listing.
fn side(
  run: git.Runner,
  commit: String,
  target: String,
) -> Result(#(prepare.Planned, List(#(graph.Action, affected.Listing))), Fault) {
  use bytes <- result.try(
    run(["cat-file", "blob", commit <> ":gantry.json"], manifest_limit)
    |> result.replace_error(fault.Invalid("revision has no gantry.json")),
  )
  use manifest <- result.try(
    bit_array.to_string(bytes)
    |> result.replace_error(fault.Invalid("gantry.json is not UTF-8")),
  )
  use entries <- result.try(git.listing(run, commit))
  use planned <- result.map(prepare.plan(run, commit, entries, manifest, target))
  #(planned, listings(planned.actions, entries))
}

/// The files each action's inputs select, with their mode and blob ID.
fn listings(
  actions: List(graph.Action),
  entries: List(git.Entry),
) -> List(#(graph.Action, affected.Listing)) {
  list.map(actions, fn(action) {
    let listing =
      entries
      |> list.filter(fn(entry) { tree.covers(action.inputs, entry.path) })
      |> list.map(fn(entry) { #(entry.path, entry.mode <> " " <> entry.oid) })
    #(action, listing)
  })
}
