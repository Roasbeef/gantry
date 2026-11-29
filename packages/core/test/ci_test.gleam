import gantry_core/ci.{
  Admitted, Admitting, Build, Create, Decline, Declined, Drafting, EveryPush,
  Fork, Manual, OfBranch, OfPull, Pull, Ready, Refused, Replace, Report, Status,
  Upstream, WhenReady,
}
import gantry_core/graph
import gantry_core/queue
import gantry_core/sandbox
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn pulls() -> List(ci.Pull) {
  [
    Pull(1, "a1", Ready, Upstream),
    Pull(2, "b2", Drafting, Upstream),
    Pull(3, "c3", Ready, Fork),
    Pull(4, "d4", Drafting, Fork),
  ]
}

fn id(subject: ci.Subject, head: String) -> String {
  case subject {
    OfPull(n) -> "pr" <> string.inspect(n) <> "-" <> head
    OfBranch(name) -> name <> "-" <> head
  }
}

fn report(
  subject: ci.Subject,
  head: String,
  progress: ci.Progress,
) -> ci.Report {
  Report(
    id(subject, head),
    "o/p",
    subject,
    head,
    "gantry/check",
    progress,
    None,
  )
}

fn work(name: String, step: queue.Step) -> queue.Work {
  let action = graph.action(name, ["true"], [], [], [], [], 60)
  let task =
    queue.whole_task(
      action,
      "src",
      "recipe-" <> name,
      "linux",
      "img",
      sandbox.Strict,
    )
  queue.Work(task, step)
}

fn run(work: List(queue.Work)) -> queue.Run {
  queue.Run("r", "o/p", "a1", "check", queue.Build, work)
}

fn proof() -> queue.Proof {
  queue.proof(queue.Key("k", []), [], "")
}

pub fn manual_builds_only_what_a_writer_asked_for_test() {
  assert ci.decide(Manual, pulls(), [], []) == []

  // A request builds a draft and a fork alike.
  assert ci.decide(Manual, pulls(), [2, 4], [])
    == [Build(OfPull(2), "b2"), Build(OfPull(4), "d4")]
}

pub fn ready_skips_drafts_and_declines_forks_test() {
  assert ci.decide(WhenReady, pulls(), [], [])
    == [Build(OfPull(1), "a1"), Decline(OfPull(3), "c3", ci.fork_detail)]
}

pub fn every_push_builds_drafts_but_still_declines_forks_test() {
  assert ci.decide(EveryPush, pulls(), [4], [])
    == [
      Build(OfPull(1), "a1"),
      Build(OfPull(2), "b2"),
      Decline(OfPull(3), "c3", ci.fork_detail),
      Build(OfPull(4), "d4"),
    ]
}

pub fn a_watched_branch_builds_under_every_trigger_test() {
  list.each([Manual, WhenReady, EveryPush], fn(trigger) {
    let decided = ci.decide(trigger, [], [], [#("main", "m1")])
    assert decided == [Build(OfBranch("main"), "m1")]
  })
}

pub fn only_the_command_opening_the_comment_counts_test() {
  assert ci.requests_build("/gantry check")
  assert ci.requests_build("  /gantry check please\nmore")
  assert !ci.requests_build("/gantry checked")
  assert !ci.requests_build("lgtm\n/gantry check")
  assert !ci.requests_build("> /gantry check")
}

pub fn a_new_head_gets_a_report_and_an_old_one_is_kept_test() {
  let existing = [report(OfPull(1), "a1", Admitted)]
  let decisions = [Build(OfPull(1), "a1"), Build(OfPull(1), "a2")]
  assert ci.reconcile("o/p", decisions, existing, [], id, "gantry/check")
    == [Create(report(OfPull(1), "a2", Admitting))]
}

pub fn a_request_starts_a_declined_or_refused_head_again_test() {
  let declined = report(OfPull(3), "c3", Declined(ci.fork_detail))
  let refused = report(OfPull(5), "e5", Refused("bad manifest"))
  let decisions = [Build(OfPull(3), "c3"), Build(OfPull(5), "e5")]

  // A refused head is tried again only when a writer asks.
  assert ci.reconcile("o/p", decisions, [declined, refused], [], id, "c")
    == [Replace(declined, Report(..declined, progress: Admitting))]
  assert ci.reconcile("o/p", decisions, [declined, refused], [3, 5], id, "c")
    == [
      Replace(declined, Report(..declined, progress: Admitting)),
      Replace(refused, Report(..refused, progress: Admitting)),
    ]
}

pub fn a_decline_never_undoes_a_build_test() {
  let built = report(OfPull(3), "c3", Admitted)
  let decisions = [Decline(OfPull(3), "c3", ci.fork_detail)]
  assert ci.reconcile("o/p", decisions, [built], [], id, "c") == []
}

pub fn a_repeated_request_on_the_same_head_builds_once_test() {
  let built = report(OfPull(1), "a1", Admitted)
  assert ci.reconcile("o/p", [Build(OfPull(1), "a1")], [built], [1], id, "c")
    == []
}

pub fn only_finished_reports_of_old_heads_go_test() {
  let running =
    Report(
      ..report(OfPull(1), "a1", Admitted),
      posted: Some(Status(ci.Pending, "Running on Gantry")),
    )
  let passed =
    Report(
      ..report(OfPull(1), "a0", Admitted),
      posted: Some(Status(ci.Success, "1 actions passed, 0 reused")),
    )
  let declined = report(OfPull(3), "c3", Declined(ci.fork_detail))
  let current = report(OfPull(2), "b2", Admitted)
  let reports = [running, passed, declined, current]

  // The running report waits for its result even after a newer push.
  assert ci.stale(reports, [#(OfPull(2), "b2")]) == [passed, declined]
}

pub fn the_status_follows_the_run_test() {
  let admitted = report(OfPull(1), "a1", Admitted)
  assert ci.desired(report(OfPull(1), "a1", Admitting), None)
    == Status(ci.Pending, "Queued on Gantry")
  assert ci.desired(admitted, Some(run([work("a", queue.Pending(0))])))
    == Status(ci.Pending, "Running on Gantry")
  assert ci.desired(
      admitted,
      Some(
        run([work("a", queue.Passed(proof())), work("b", queue.Reused(proof()))]),
      ),
    )
    == Status(ci.Success, "2 actions passed, 1 reused")
  assert ci.desired(admitted, None).signal == ci.Errored
}

pub fn a_failure_names_its_action_before_the_run_ends_test() {
  let failed = queue.Failed(queue.Reported("exit 1"), "")
  let admitted = report(OfPull(1), "a1", Admitted)
  assert ci.desired(
      admitted,
      Some(run([work("lint", failed), work("test", queue.Pending(0))])),
    )
    == Status(ci.Failure, "lint failed")
  assert ci.desired(
      admitted,
      Some(run([work("lint", failed), work("vet", failed)])),
    )
    == Status(ci.Failure, "lint and 1 more failed")
}

pub fn a_long_reason_fits_githubs_limit_test() {
  let long = report(OfPull(1), "a1", Refused(string.repeat("x", 500)))
  assert string.length(ci.desired(long, None).description)
    == ci.description_limit
}

pub fn a_report_survives_its_codec_test() {
  let reports = [
    report(OfPull(1), "a1", Admitting),
    Report(
      ..report(OfBranch("release/1.0"), "m1", Refused("no gantry.json")),
      posted: Some(Status(ci.Errored, "no gantry.json")),
    ),
    report(OfPull(3), "c3", Declined(ci.fork_detail)),
  ]
  list.each(reports, fn(report) {
    let text = json.to_string(ci.encode(report))
    assert json.parse(text, ci.decoder()) == Ok(report)
  })
}

pub fn an_unknown_progress_or_state_does_not_decode_test() {
  let text =
    json.to_string(ci.encode(report(OfPull(1), "a1", Admitting)))
    |> string.replace("\"admitting\"", "\"rebuilding\"")
  let assert Error(_) = json.parse(text, ci.decoder())
  let posted =
    json.to_string(ci.encode(
      Report(
        ..report(OfPull(1), "a1", Admitted),
        posted: Some(Status(ci.Success, "ok")),
      ),
    ))
    |> string.replace("\"success\"", "\"green\"")
  let assert Error(_) = json.parse(posted, ci.decoder())
}
