//// Report which actions of a target a range of commits makes run again,
//// from a local checkout and without a controller.
////
//// ## Flow
////
//// `report` resolves both revisions with `resolve`, plans the target at
//// each with `side`, which calls `prepare.plan` exactly as a controller
//// would and fingerprints the Git IDs each action's inputs name, compares
//// the two sides with `gantry_core/affected.compare`, and names the files
//// behind each changed action with `explain`. A base without the manifest or the target
//// plans as no actions, so every action at the head is new.

import gantry/blobs
import gantry/fault.{type Fault}
import gantry/git
import gantry/prepare
import gantry_core/affected
import gantry_core/graph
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
  use #(head_planned, head_snap, head_side) <- result.try(side(
    run,
    head_oid,
    target,
  ))

  // A base that cannot plan the target has nothing to reuse.
  use #(base_snap, base_side) <- result.try(case side(run, base_oid, target) {
    Ok(#(_, snap, pairs)) -> Ok(#(snap, pairs))
    Error(fault.Invalid(_)) | Error(fault.NotFound(_)) ->
      Ok(#(prepare.snapshot([]), []))
    Error(other) -> Error(other)
  })

  let verdicts =
    affected.compare(head_side, base_side, fn(old, new) {
      explain(old, new, base_snap, head_snap)
    })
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

/// Plan the target at one commit and pair each action with what its inputs
/// name there.
fn side(
  run: git.Runner,
  commit: String,
  target: String,
) -> Result(
  #(
    prepare.Planned,
    prepare.Snapshot,
    List(#(graph.Action, affected.Fingerprint)),
  ),
  Fault,
) {
  use bytes <- result.try(
    run(["cat-file", "blob", commit <> ":gantry.json"], manifest_limit)
    |> result.replace_error(fault.Invalid("revision has no gantry.json")),
  )
  use manifest <- result.try(
    bit_array.to_string(bytes)
    |> result.replace_error(fault.Invalid("gantry.json is not UTF-8")),
  )
  use entries <- result.try(git.listing(run, commit))
  let snap = prepare.snapshot(entries)
  use planned <- result.map(prepare.plan(run, commit, snap, manifest, target))
  let pairs =
    list.map(planned.actions, fn(action) {
      // An action that stages Git metadata keys on its commit as well.
      let commit = case action.git {
        graph.Shallow -> "\ncommit " <> commit
        graph.NoGit -> ""
      }

      let named =
        prepare.identity(snap, action.inputs)
        |> list.map(fn(pair) { pair.1 <> "\t" <> pair.0 })
        |> string.join("\n")
        |> string.append(commit)
      #(action, blobs.digest(<<named:utf8>>))
    })
  #(planned, snap, pairs)
}

/// The files that differ between what an action staged at the base and
/// what it stages at the head, including files that joined or left its
/// inputs. Only a changed action is explained, so the file listings exist
/// for a few actions at a time.
fn explain(
  old: graph.Action,
  new: graph.Action,
  base: prepare.Snapshot,
  head: prepare.Snapshot,
) -> List(String) {
  let files = fn(snap, action: graph.Action) {
    prepare.selected(snap, action.inputs)
    |> list.map(fn(entry) { #(entry.path, entry.mode <> " " <> entry.oid) })
  }
  let paths = affected.changed_paths(files(base, old), files(head, new))

  // The staged `.git` is the commit itself, which differs between any two.
  case new.git {
    graph.Shallow -> list.append(paths, [".git"])
    graph.NoGit -> paths
  }
}
