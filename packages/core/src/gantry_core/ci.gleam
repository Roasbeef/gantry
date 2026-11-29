//// Decide which pull request and branch heads a repository's CI builds, and
//// which commit status each one shows. The controller polls GitHub, hands
//// the observations here, records the resulting reports durably, admits
//// their runs, and posts the statuses these functions derive.
////
//// A report is the durable intent behind one head's status. It is written
//// before its run is admitted and before any status is posted, so a crash at
//// any point leaves a report that a later pass finishes by its identity.
//// Posting a status is idempotent on GitHub's side, since a repeat of the
//// same state and description changes nothing a reader sees, so a post whose
//// outcome was lost is simply posted again.
////
//// ## Flow
////
//// `decide` turns one poll's observations (open pulls, requested pulls,
//// watched branch heads) into decisions. `reconcile` compares them with the
//// stored reports and returns the reports to create or replace, and `stale`
//// names the settled reports whose head is no longer current. `desired`
//// derives a report's status from its progress and its run, and the
//// controller posts it when `unposted` says it differs from the last one.
////
//// | Trigger | Not requested, ready | Not requested, draft | Requested by a writer |
//// | --- | --- | --- | --- |
//// | `Manual` | nothing | nothing | build |
//// | `WhenReady` | build, or decline a fork | nothing | build |
//// | `EveryPush` | build, or decline a fork | build, or decline a fork | build |
////
//// A watched branch head is always built. A decline posts a pending status
//// that says how to get a build, so a required check never passes unbuilt.
////
//// | Report progress | Run | Status |
//// | --- | --- | --- |
//// | `Admitting` | not admitted yet | pending, queued |
//// | `Admitted` | waiting, pending or landing | pending, running |
//// | `Admitted` | passed or landed | success |
//// | `Admitted` | failed | failure, naming the first failed action |
//// | `Admitted` | blocked or unprepared | error |
//// | `Admitted` | dropped before it was reported | error |
//// | `Refused` | none, admission refused the head | error, with the reason |
//// | `Declined` | none | pending, with what would build it |
////
//// ## Invariants
////
//// A head gets at most one report per run identity, and a report is only
//// replaced by the transition `reconcile` returns for it: `Declined` or
//// `Refused` to `Admitting` on a writer's request, and `Admitting` to
//// `Admitted` or `Refused` once admission answers. A report is dropped only
//// once its head is no longer current and its run can no longer change.

import gantry_core/queue
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Which pull request heads are built without being asked.
pub type Trigger {
  /// Only a writer's `/gantry check` comment starts a run.
  Manual

  /// Every head of a pull that is not a draft, and a requested draft.
  WhenReady

  /// Every head of every pull.
  EveryPush
}

/// Whether a pull is still being drafted.
pub type Stage {
  Drafting
  Ready
}

/// Where a pull's head branch lives. A branch in the repository itself can
/// only be pushed by someone with write access, and a fork's cannot.
pub type Origin {
  Upstream
  Fork
}

/// One open pull request as a poll observed it.
pub type Pull {
  Pull(number: Int, head: String, stage: Stage, origin: Origin)
}

/// What a commenter may do in the repository.
pub type Authority {
  /// Write, maintain or admin access, so their request starts a run.
  Writer

  /// Anything less, so their request is ignored.
  Reader
}

/// The head a report is about.
pub type Subject {
  OfPull(number: Int)
  OfBranch(name: String)
}

/// What one poll decided for one head.
pub type Decision {
  Build(subject: Subject, head: String)
  Decline(subject: Subject, head: String, detail: String)
}

/// How far a report's run has got.
pub type Progress {
  /// The report is recorded and its run is not admitted yet.
  Admitting

  /// The run is in the queue under the report's run ID.
  Admitted

  /// Admission refused this head for good, for example over a bad manifest.
  Refused(detail: String)

  /// The trigger does not build this head without a writer's request.
  Declined(detail: String)
}

/// A commit status state, as GitHub names them.
pub type Signal {
  Pending
  Success
  Failure
  Errored
}

/// One commit status: its state and the line GitHub shows beside it.
pub type Status {
  Status(signal: Signal, description: String)
}

/// The durable intent behind one head's status.
pub type Report {
  Report(
    run: String,
    repo: String,
    subject: Subject,
    head: String,
    context: String,
    progress: Progress,
    posted: Option(Status),
  )
}

/// A change `reconcile` asks the controller to commit.
pub type Change {
  /// Record a report for a head that has none.
  Create(report: Report)

  /// Replace a report, if it still holds `from`.
  Replace(from: Report, to: Report)
}

/// The longest description GitHub accepts on a commit status.
pub const description_limit = 140

/// What a declined fork's status says.
pub const fork_detail = "Forks build on a writer's /gantry check comment"

/// The comment that requests a build of a pull's current head.
pub const command = "/gantry check"

/// Decide what one poll builds and declines.
///
/// ## Examples
///
/// ```gleam
/// let pull = ci.Pull(7, "abc", ci.Ready, ci.Upstream)
/// assert ci.decide(ci.Manual, [pull], [], []) == []
/// assert ci.decide(ci.Manual, [pull], [7], [])
///   == [ci.Build(ci.OfPull(7), "abc")]
/// ```
pub fn decide(
  trigger: Trigger,
  pulls: List(Pull),
  requested: List(Int),
  branches: List(#(String, String)),
) -> List(Decision) {
  let for_pulls =
    list.filter_map(pulls, fn(pull) {
      let subject = OfPull(pull.number)

      // A writer's request builds any head, a fork's included.
      case list.contains(requested, pull.number), trigger, pull.stage {
        True, _, _ -> Ok(Build(subject, pull.head))
        False, Manual, _ -> Error(Nil)
        False, WhenReady, Drafting -> Error(Nil)
        False, WhenReady, Ready | False, EveryPush, _ ->
          case pull.origin {
            Upstream -> Ok(Build(subject, pull.head))
            Fork -> Ok(Decline(subject, pull.head, fork_detail))
          }
      }
    })
  let for_branches =
    list.map(branches, fn(branch) { Build(OfBranch(branch.0), branch.1) })
  list.append(for_branches, for_pulls)
}

/// Whether a comment body asks for a build. The command must open the
/// comment's first line, alone or followed by a space.
///
/// ## Examples
///
/// ```gleam
/// assert ci.requests_build("/gantry check\nthanks")
/// assert !ci.requests_build("please /gantry check")
/// ```
pub fn requests_build(body: String) -> Bool {
  let first =
    string.split(body, "\n")
    |> list.first
    |> result.unwrap("")
    |> string.trim
  first == command || string.starts_with(first, command <> " ")
}

/// The reports to create or replace for one poll's decisions. `id` names the
/// run a head builds under, and `requested` lists the pulls a writer asked
/// for in this poll, the only ones whose refused or declined report starts
/// again.
///
/// ## Examples
///
/// ```gleam
/// // ci.reconcile("o/p", decisions, reports, [7], id, "gantry/check")
/// ```
pub fn reconcile(
  repo: String,
  decisions: List(Decision),
  existing: List(Report),
  requested: List(Int),
  id: fn(Subject, String) -> String,
  context: String,
) -> List(Change) {
  list.filter_map(decisions, fn(decision) {
    let run = id(decision.subject, decision.head)

    // A build starts as Admitting and a decline records why.
    let progress = case decision {
      Build(..) -> Admitting
      Decline(detail:, ..) -> Declined(detail)
    }

    let fresh =
      Report(
        run,
        repo,
        decision.subject,
        decision.head,
        context,
        progress,
        None,
      )

    // Only a pull can be requested, never a branch.
    let asked = case decision.subject {
      OfPull(number) -> list.contains(requested, number)
      OfBranch(_) -> False
    }

    // A head already reported changes only when a writer asks again for one
    // that never ran, and a decline never undoes a build.
    case list.find(existing, fn(report) { report.run == run }), decision {
      Error(Nil), _ -> Ok(Create(fresh))
      Ok(report), Build(..) ->
        case report.progress, asked {
          Declined(_), _ | Refused(_), True ->
            Ok(Replace(report, Report(..report, progress: Admitting)))
          Refused(_), False | Admitting, _ | Admitted, _ -> Error(Nil)
        }
      Ok(_), Decline(..) -> Error(Nil)
    }
  })
}

/// The reports that can go: their head is no longer current, and their run
/// is finished or never started. `current` lists every subject and head the
/// poll observed, built or not.
///
/// ## Examples
///
/// ```gleam
/// // ci.stale(reports, [#(ci.OfPull(7), "abc")])
/// ```
pub fn stale(
  reports: List(Report),
  current: List(#(Subject, String)),
) -> List(Report) {
  list.filter(reports, fn(report) {
    let live = list.contains(current, #(report.subject, report.head))

    // A run still pending can change its status, so it is kept.
    let finished = case report.progress, report.posted {
      Admitted, Some(Status(Pending, _)) | Admitted, None -> False
      Admitted, Some(_) | Admitting, _ | Refused(_), _ | Declined(_), _ -> True
    }

    !live && finished
  })
}

/// The status a report should show, from its progress and, once admitted,
/// its run. `None` means the run is no longer in the queue.
///
/// ## Examples
///
/// ```gleam
/// // ci.desired(report, Some(run))
/// ```
pub fn desired(report: Report, run: Option(queue.Run)) -> Status {
  case report.progress, run {
    Admitting, _ -> Status(Pending, "Queued on Gantry")
    Refused(detail), _ -> status(Errored, detail)
    Declined(detail), _ -> status(Pending, detail)
    Admitted, None ->
      Status(Errored, "The run was dropped before its result was reported")
    Admitted, Some(run) -> of_run(run)
  }
}

/// The status a run's phase shows.
fn of_run(run: queue.Run) -> Status {
  let total = list.length(run.work)
  let reused =
    list.count(run.work, fn(work) {
      case work.step {
        queue.Reused(_) -> True
        queue.Pending(_)
        | queue.Active(_)
        | queue.Passed(_)
        | queue.Failed(_, _)
        | queue.Skipped -> False
      }
    })

  // A failure is reported as soon as one action fails, since nothing the
  // run does after it can make the head pass.
  case queue.phase(run) {
    queue.PhaseWaiting | queue.PhasePending | queue.PhaseLanding ->
      Status(Pending, "Running on Gantry")
    queue.PhasePassed | queue.PhaseLanded ->
      Status(
        Success,
        int.to_string(total)
          <> " actions passed, "
          <> int.to_string(reused)
          <> " reused",
      )
    queue.PhaseFailed -> status(Failure, failed_summary(run))
    queue.PhaseBlocked | queue.PhaseUnprepared ->
      Status(Errored, "The run could not be built")
  }
}

/// Name the first failed action and how many others failed.
fn failed_summary(run: queue.Run) -> String {
  let failed =
    list.filter_map(run.work, fn(work) {
      case work.step {
        queue.Failed(_, _) -> Ok(work.task.action.name)
        queue.Pending(_)
        | queue.Active(_)
        | queue.Passed(_)
        | queue.Reused(_)
        | queue.Skipped -> Error(Nil)
      }
    })

  // A failed phase always has a failed action, and the fallback is total.
  case failed {
    [] -> "An action failed"
    [one] -> one <> " failed"
    [one, ..rest] ->
      one <> " and " <> int.to_string(list.length(rest)) <> " more failed"
  }
}

/// A status with its description cut to GitHub's limit.
fn status(signal: Signal, description: String) -> Status {
  Status(signal, string.slice(description, 0, description_limit))
}

/// Whether a report's status needs posting.
///
/// ## Examples
///
/// ```gleam
/// // ci.unposted(report, ci.desired(report, run))
/// ```
pub fn unposted(report: Report, wanted: Status) -> Bool {
  report.posted != Some(wanted)
}

/// GitHub's spelling of a status state.
///
/// ## Examples
///
/// ```gleam
/// assert ci.signal_name(ci.Failure) == "failure"
/// ```
pub fn signal_name(signal: Signal) -> String {
  case signal {
    Pending -> "pending"
    Success -> "success"
    Failure -> "failure"
    Errored -> "error"
  }
}

// ---------------------------------------------------------------------------
// Codec
// ---------------------------------------------------------------------------

/// Encode a report for the store.
///
/// ## Examples
///
/// ```gleam
/// // ci.encode(report) |> json.to_string
/// ```
pub fn encode(report: Report) -> json.Json {
  // Progress is stored as its name and any detail.
  let #(kind, detail) = case report.progress {
    Admitting -> #("admitting", "")
    Admitted -> #("admitted", "")
    Refused(detail) -> #("refused", detail)
    Declined(detail) -> #("declined", detail)
  }

  // A subject is stored as exactly one of its two fields.
  let subject = case report.subject {
    OfPull(number) -> json.object([#("pull", json.int(number))])
    OfBranch(name) -> json.object([#("branch", json.string(name))])
  }

  json.object([
    #("run", json.string(report.run)),
    #("repo", json.string(report.repo)),
    #("subject", subject),
    #("head", json.string(report.head)),
    #("context", json.string(report.context)),
    #("progress", json.string(kind)),
    #("detail", json.string(detail)),
    #(
      "posted",
      json.nullable(report.posted, fn(status) {
        json.object([
          #("state", json.string(signal_name(status.signal))),
          #("description", json.string(status.description)),
        ])
      }),
    ),
  ])
}

/// Decode a stored report. Every field is required and every enumeration is
/// closed, so a record this release did not write fails to decode.
///
/// ## Examples
///
/// ```gleam
/// // json.parse(text, ci.decoder())
/// ```
pub fn decoder() -> decode.Decoder(Report) {
  use run <- decode.field("run", decode.string)
  use repo <- decode.field("repo", decode.string)
  use subject <- decode.field("subject", subject_decoder())
  use head <- decode.field("head", decode.string)
  use context <- decode.field("context", decode.string)
  use kind <- decode.field("progress", decode.string)
  use detail <- decode.field("detail", decode.string)
  use posted <- decode.field("posted", decode.optional(status_decoder()))

  // An unknown progress is a decoding failure, never a guess.
  let progress = case kind {
    "admitting" -> decode.success(Admitting)
    "admitted" -> decode.success(Admitted)
    "refused" -> decode.success(Refused(detail))
    "declined" -> decode.success(Declined(detail))
    _ -> decode.failure(Admitting, "Progress")
  }

  use progress <- decode.then(progress)
  decode.success(Report(run, repo, subject, head, context, progress, posted))
}

/// Decode a report's subject: exactly one of a pull number or a branch.
fn subject_decoder() -> decode.Decoder(Subject) {
  let pull = {
    use number <- decode.field("pull", decode.int)
    decode.success(OfPull(number))
  }
  let branch = {
    use name <- decode.field("branch", decode.string)
    decode.success(OfBranch(name))
  }
  decode.one_of(pull, [branch])
}

/// Decode a posted status with its closed set of states.
fn status_decoder() -> decode.Decoder(Status) {
  use state <- decode.field("state", decode.string)
  use description <- decode.field("description", decode.string)

  // A state outside GitHub's four is a decoding failure, never a guess.
  case state {
    "pending" -> decode.success(Status(Pending, description))
    "success" -> decode.success(Status(Success, description))
    "failure" -> decode.success(Status(Failure, description))
    "error" -> decode.success(Status(Errored, description))
    _ -> decode.failure(Status(Pending, description), "Signal")
  }
}
