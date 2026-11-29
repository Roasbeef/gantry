import gantry/config
import gantry/fault
import gantry/github
import gantry/store
import gantry/support
import gantry/watch
import gantry_core/ci
import gantry_core/queue
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}

/// What the fake GitHub shows one poll.
type Fake {
  Fake(
    pulls: List(ci.Pull),
    comments: List(github.Comment),
    writers: List(String),
    lose_posts: Bool,
  )
}

type Posted {
  Posted(sha: String, signal: ci.Signal, description: String)
}

fn fake(pulls: List(ci.Pull)) -> Fake {
  Fake(pulls, [], ["maintainer"], False)
}

/// A GitHub that answers from `fake` and reports each status post to
/// `inbox`. A lost post reaches GitHub and then fails, as a timeout would.
fn hub(fake: Fake, inbox: process.Subject(Posted)) -> watch.Hub {
  watch.Hub(
    pulls: fn(_, _) { Ok(github.Fresh(fake.pulls, None)) },
    branch: fn(_, _) { Error(fault.NotFound("no branches here")) },
    comments: fn(_) { Ok(fake.comments) },
    authority: fn(_, login) {
      case list.contains(fake.writers, login) {
        True -> Ok(ci.Writer)
        False -> Ok(ci.Reader)
      }
    },
    post: fn(_, sha, _, status, _) {
      process.send(inbox, Posted(sha, status.signal, status.description))
      case fake.lose_posts {
        True -> Error(fault.Unavailable("connection reset"))
        False -> Ok(Nil)
      }
    },
  )
}

fn drain(inbox: process.Subject(Posted)) -> List(Posted) {
  case process.receive(inbox, 0) {
    Ok(posted) -> [posted, ..drain(inbox)]
    Error(Nil) -> []
  }
}

type World {
  World(
    cfg: config.Config,
    repo: config.Repository,
    watch: config.Watch,
    remote: support.Remote,
    inbox: process.Subject(Posted),
  )
}

fn world(trigger: ci.Trigger) -> World {
  support.boot_store()
  let r = support.remote()
  let name = "owner/" <> support.run_id("ci")
  let #(cfg, repo) = support.config_for(r, name, queue.Retention(200, 1000))
  let watch = config.Watch(trigger, [], 10, None)
  World(
    cfg,
    config.Repository(..repo, ci: Some(watch)),
    watch,
    r,
    process.new_subject(),
  )
}

/// Run `ticks` ticks ten seconds apart, so every tick polls.
fn ticks(
  w: World,
  fake: Fake,
  memory: watch.Memory,
  from: Int,
  count: Int,
) -> watch.Memory {
  case count {
    0 -> memory
    _ -> {
      let now = from + 10_000
      let memory =
        watch.step(w.cfg, w.repo, w.watch, hub(fake, w.inbox), memory, now, now)
      ticks(w, fake, memory, now, count - 1)
    }
  }
}

fn comment(id: Int, pull: Int, author: String, body: String) -> github.Comment {
  github.Comment(id, Some(pull), author, body)
}

/// Pass every action of the run.
fn pass_all() -> Nil {
  case store.claim("w1", "default", 0) {
    Ok(Some(job)) -> {
      let assert Ok(Nil) =
        store.finish(
          job.run,
          job.task.action.name,
          "w1",
          queue.lease_serial(job.lease),
          queue.Succeeded([], ""),
        )
      pass_all()
    }
    Ok(None) -> Nil
    Error(_) -> panic as "claim failed"
  }
}

fn reports(w: World) -> List(ci.Report) {
  let assert Ok(reports) = store.reports(w.repo.name)
  reports
}

pub fn manual_builds_only_on_a_writers_comment_test() {
  let w = world(ci.Manual)
  let head = support.pull(w.remote, "7", "a", "a")
  let open = fake([ci.Pull(7, head, ci.Ready, ci.Upstream)])

  // The first poll records the comment mark and builds nothing.
  let memory = ticks(w, open, watch.fresh(), 0, 2)
  assert drain(w.inbox) == []
  assert reports(w) == []

  // A reader's request is ignored, and a writer's builds the head.
  let asked =
    Fake(..open, comments: [
      comment(12, 7, "maintainer", "/gantry check"),
      comment(11, 7, "drive-by", "/gantry check"),
    ])
  let memory = ticks(w, asked, memory, 20_000, 1)
  assert drain(w.inbox) == [Posted(head, ci.Pending, "Queued on Gantry")]
  let assert [report] = reports(w)
  assert report.progress == ci.Admitted
  let _ = ticks(w, asked, memory, 30_000, 1)
  assert drain(w.inbox) == [Posted(head, ci.Pending, "Running on Gantry")]

  // The run passes, the status follows, and later ticks post nothing.
  pass_all()
  let memory = ticks(w, asked, memory, 40_000, 1)
  assert drain(w.inbox)
    == [Posted(head, ci.Success, "1 actions passed, 0 reused")]
  let _ = ticks(w, asked, memory, 50_000, 3)
  assert drain(w.inbox) == []
}

pub fn ready_skips_drafts_and_explains_forks_test() {
  let w = world(ci.WhenReady)
  let draft = support.pull(w.remote, "1", "d", "d")
  let fork = support.pull(w.remote, "2", "f", "f")
  let pulls = [
    ci.Pull(1, draft, ci.Drafting, ci.Upstream),
    ci.Pull(2, fork, ci.Ready, ci.Fork),
  ]
  let memory = ticks(w, fake(pulls), watch.fresh(), 0, 1)
  assert drain(w.inbox) == [Posted(fork, ci.Pending, ci.fork_detail)]

  // A writer's request builds the fork, under the same report.
  let asked =
    Fake(..fake(pulls), comments: [comment(5, 2, "maintainer", "/gantry check")])
  let memory = ticks(w, Fake(..asked, comments: []), memory, 10_000, 1)
  let _ = ticks(w, asked, memory, 20_000, 1)
  assert drain(w.inbox) == [Posted(fork, ci.Pending, "Queued on Gantry")]
  let assert [report] = reports(w)
  assert report.subject == ci.OfPull(2)
  assert report.progress == ci.Admitted
}

pub fn a_lost_post_is_posted_again_and_recorded_once_test() {
  let w = world(ci.WhenReady)
  let head = support.pull(w.remote, "3", "x", "x")
  let open = fake([ci.Pull(3, head, ci.Ready, ci.Upstream)])
  let lossy = Fake(..open, lose_posts: True)

  // Every post reaches GitHub and loses its answer, so each tick repeats it.
  let memory = ticks(w, lossy, watch.fresh(), 0, 2)
  assert drain(w.inbox)
    == [
      Posted(head, ci.Pending, "Queued on Gantry"),
      Posted(head, ci.Pending, "Running on Gantry"),
    ]
  let assert [report] = reports(w)
  assert report.posted == None

  // Once answers arrive, the status catches up and is recorded.
  let _ = ticks(w, open, memory, 20_000, 2)
  assert drain(w.inbox) == [Posted(head, ci.Pending, "Running on Gantry")]
  let assert [report] = reports(w)
  assert report.posted == Some(ci.Status(ci.Pending, "Running on Gantry"))
}

pub fn a_comment_seen_after_a_newer_push_builds_only_that_head_test() {
  let w = world(ci.Manual)
  let first = support.pull(w.remote, "4", "one", "1")
  let memory =
    ticks(
      w,
      fake([ci.Pull(4, first, ci.Ready, ci.Upstream)]),
      watch.fresh(),
      0,
      1,
    )

  // The request was made on the first head, and the head moved before the
  // poll read it.
  let second = support.pull(w.remote, "4", "two", "2")
  let moved =
    Fake(..fake([ci.Pull(4, second, ci.Ready, ci.Upstream)]), comments: [
      comment(9, 4, "maintainer", "/gantry check"),
    ])
  let _ = ticks(w, moved, memory, 10_000, 3)
  let assert [report] = reports(w)
  assert report.head == second
  assert list.all(drain(w.inbox), fn(posted) { posted.sha == second })
}

pub fn another_controllers_lease_stops_this_one_test() {
  let w = world(ci.EveryPush)
  let head = support.pull(w.remote, "5", "y", "y")
  let assert Ok(True) =
    store.take_lease(w.repo.name, "other@host", 0, 1_000_000)
  let _ =
    ticks(
      w,
      fake([ci.Pull(5, head, ci.Ready, ci.Upstream)]),
      watch.fresh(),
      0,
      2,
    )
  assert drain(w.inbox) == []
  assert reports(w) == []
}

pub fn a_head_without_a_manifest_is_refused_with_its_reason_test() {
  let w = world(ci.EveryPush)
  support.git(w.remote.work, [
    "checkout",
    "--quiet",
    "-B",
    "bare",
    w.remote.base,
  ])
  support.git(w.remote.work, ["rm", "--quiet", "gantry.json"])
  support.git(w.remote.work, ["commit", "--quiet", "-m", "drop manifest"])
  let head = support.git(w.remote.work, ["rev-parse", "HEAD"])
  support.git(w.remote.work, [
    "push",
    "--quiet",
    w.remote.remote,
    head <> ":refs/pull/6/head",
  ])
  let _ =
    ticks(
      w,
      fake([ci.Pull(6, head, ci.Ready, ci.Upstream)]),
      watch.fresh(),
      0,
      2,
    )
  let assert [report] = reports(w)
  let assert ci.Refused(_) = report.progress
  let assert [Posted(_, ci.Pending, _), Posted(sha, ci.Errored, _)] =
    drain(w.inbox)
  assert sha == head
}

pub fn a_closed_pulls_finished_report_is_dropped_test() {
  let w = world(ci.WhenReady)
  let head = support.pull(w.remote, "8", "z", "z")
  let open = fake([ci.Pull(8, head, ci.Ready, ci.Upstream)])
  let memory = ticks(w, open, watch.fresh(), 0, 1)
  let assert [report] = reports(w)
  assert report.progress == ci.Admitted
  pass_all()
  let memory = ticks(w, open, memory, 10_000, 2)

  // Closing the pull drops the settled report, so no head is rebuilt.
  let _ = ticks(w, fake([]), memory, 30_000, 1)
  assert reports(w) == []
}
