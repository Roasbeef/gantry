//// The controller as a repository's CI. For each repository with a `ci`
//// table, one controller at a time polls GitHub for open pull requests,
//// new `/gantry check` comments, and the watched branches, records a report
//// for every head the trigger selects, admits its run, and keeps the head's
//// commit status in step with the run.
////
//// GitHub cannot reach the controller, which serves only its tailnet, so
//// the controller asks. A poll lists the open pulls with an ETag, so an
//// unchanged list costs no rate limit, and reads the newest comments once
//// for the whole repository.
////
//// ## Flow
////
//// Every second the actor runs `step` for each repository at the current
//// wall-clock time (`wall_ms`). When the poll
//// interval has passed, `poll` takes the repository's lease in the store,
//// reads GitHub, and commits what `gantry_core/ci` decides: new reports,
//// replaced ones, the advanced comment mark, and dropped stale reports.
//// While this controller holds the lease, `advance` posts every report's
//// status that differs from the one it last posted (`publish`) and admits the runs of
//// reports still `Admitting`.
////
//// | Moment of a crash | What the next pass finds | What it does |
//// | --- | --- | --- |
//// | Before a report commits | No report | The next poll decides the head again |
//// | After the report, before the mark | The report, an old mark | Rereads the comments, and the report absorbs the repeat |
//// | Before admission answers | `Admitting` | Finds the run if it was admitted, or admits it |
//// | After a post, before its record | The status last recorded | Posts the same status again, which changes nothing on GitHub |
////
//// The lease is a wall-clock deadline three poll intervals long. A
//// controller that lost it stops posting at its own deadline, so two
//// controllers post at once only while their clocks disagree by more than
//// that margin, and then they post the same statuses.

import gantry/config.{type Config, type Repository, type Watch}
import gantry/fault.{type Fault}
import gantry/github
import gantry/hints
import gantry/internal/ffi_khepri
import gantry/prepare
import gantry/reconcile
import gantry/store
import gantry_core/ci
import gantry_core/queue
import gantry_core/request
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/supervision
import gleam/result
import gleam/string
import gleam/time/timestamp
import logging
import weft/actor
import weft/poll

/// The GitHub operations CI needs, so tests can stand in for GitHub.
pub type Hub {
  Hub(
    pulls: fn(String, Option(String)) ->
      Result(github.Listing(List(ci.Pull)), Fault),
    branch: fn(String, String) -> Result(String, Fault),
    comments: fn(String) -> Result(List(github.Comment), Fault),
    authority: fn(String, String) -> Result(ci.Authority, Fault),
    post: fn(String, String, String, ci.Status, Option(String)) ->
      Result(Nil, Fault),
  )
}

/// What the controller remembers about one repository between ticks. None
/// of it is needed for correctness: a fresh memory polls at once and
/// retries every admission.
pub type Memory {
  Memory(
    etag: Option(String),
    pulls: List(ci.Pull),
    next_poll: Int,
    holds_until: Int,
    admissions: Dict(String, reconcile.Retry),
  )
}

/// The one message the periodic timer sends.
type Message {
  Tick
}

type State {
  State(cfg: Config, hub: Hub, memory: Dict(String, Memory))
}

/// A memory that polls at once and holds no lease.
///
/// ## Examples
///
/// ```gleam
/// // watch.fresh()
/// ```
pub fn fresh() -> Memory {
  Memory(None, [], 0, 0, dict.new())
}

/// GitHub's REST API with the controller's token.
///
/// ## Examples
///
/// ```gleam
/// // watch.github(cfg.github_token)
/// ```
pub fn github(token: String) -> Hub {
  Hub(
    pulls: fn(repo, etag) { github.open_pulls(token, repo, etag) },
    branch: fn(repo, branch) { github.branch_head(token, repo, branch) },
    comments: github.recent_comments(token, _),
    authority: fn(repo, login) { github.authority(token, repo, login) },
    post: fn(repo, sha, context, status, url) {
      github.post_status(token, repo, sha, context, status, url)
    },
  )
}

/// Describe the supervised CI actor. It does nothing for a configuration
/// without a `ci` table.
///
/// ## Examples
///
/// ```gleam
/// // supervisor.add(supervisor, watch.supervised(cfg))
/// ```
pub fn supervised(cfg: Config) -> supervision.ChildSpecification(Nil) {
  actor.new(State(cfg, github(cfg.github_token), dict.new()))
  |> actor.on_message(on_message)
  |> actor.periodic(every: 1000, sending: Tick)
  |> actor.supervised
  |> supervision.map_data(fn(_) { Nil })
}

/// Step every repository that has a `ci` table, keeping each one's memory.
fn on_message(state: State, _message: Message) -> actor.Next(State, Message) {
  let memory =
    dict.fold(state.cfg.repositories, state.memory, fn(memory, name, repo) {
      // A repository without a ci table is not polled.
      case repo.ci {
        None -> memory
        Some(watch) -> {
          let before = dict.get(memory, name) |> result.lazy_unwrap(fresh)
          let after =
            step(
              state.cfg,
              repo,
              watch,
              state.hub,
              before,
              wall_ms(),
              poll.monotonic().now(),
            )
          dict.insert(memory, name, after)
        }
      }
    })
  actor.continue(State(..state, memory:))
}

/// One tick for one repository: a poll when it is due, then statuses and
/// admissions while this controller holds the lease. `now` is wall-clock
/// and `clock` monotonic milliseconds.
///
/// ## Examples
///
/// ```gleam
/// // watch.step(cfg, repo, watch, hub, watch.fresh(), now, clock)
/// ```
pub fn step(
  cfg: Config,
  repo: Repository,
  watch: Watch,
  hub: Hub,
  memory: Memory,
  now: Int,
  clock: Int,
) -> Memory {
  // A poll runs once its interval has passed.
  let memory = case now >= memory.next_poll {
    False -> memory
    True -> {
      let next = Memory(..memory, next_poll: now + watch.poll_seconds * 1000)

      // A failed poll waits for the next interval.
      case poll(repo, watch, hub, next, now) {
        Ok(polled) -> polled
        Error(reason) -> {
          log("cannot poll " <> repo.name, reason)
          next
        }
      }
    }
  }

  // Only the lease holder speaks to GitHub about statuses.
  case now < memory.holds_until {
    True -> advance(cfg, repo, watch, hub, memory, clock)
    False -> memory
  }
}

/// Take the lease, read GitHub, and commit what the core decides.
///
/// ## Examples
///
/// ```gleam
/// // watch.poll(repo, watch, hub, memory, now)
/// ```
pub fn poll(
  repo: Repository,
  watch: Watch,
  hub: Hub,
  memory: Memory,
  now: Int,
) -> Result(Memory, Fault) {
  let until = now + 3 * watch.poll_seconds * 1000
  use held <- result.try(store.take_lease(
    repo.name,
    ffi_khepri.local_node(),
    now,
    until,
  ))

  // Another controller polls this repository for now.
  use <- bool.guard(!held, Ok(Memory(..memory, holds_until: 0)))
  use listing <- result.try(hub.pulls(repo.name, memory.etag))

  // An unchanged listing keeps the pulls read last time.
  let #(pulls, etag) = case listing {
    github.Fresh(pulls, etag) -> #(pulls, etag)
    github.Unchanged -> #(memory.pulls, memory.etag)
  }

  use branches <- result.try(
    list.try_map(watch.branches, fn(branch) {
      hub.branch(repo.name, branch) |> result.map(fn(head) { #(branch, head) })
    }),
  )
  use #(requested, mark, newest) <- result.try(requests(repo, hub, pulls))

  let decisions = ci.decide(watch.trigger, pulls, requested, branches)
  use existing <- result.try(store.reports(repo.name))
  let changes =
    ci.reconcile(
      repo.name,
      decisions,
      existing,
      requested,
      fn(subject, head) { run_id(repo, subject, head) },
      context(repo),
    )
  use Nil <- result.try(
    list.try_each(changes, fn(change) {
      case change {
        ci.Create(report) -> swap(report, None, Some(report))
        ci.Replace(from, to) -> swap(from, Some(from), Some(to))
      }
    }),
  )

  // The mark moves only once the reports it covers are durable.
  use _ <- result.try(case newest {
    Some(to) -> store.advance_mark(repo.name, mark, to)
    None -> Ok(False)
  })

  let current =
    list.append(
      list.map(pulls, fn(pull) { #(ci.OfPull(pull.number), pull.head) }),
      list.map(branches, fn(branch) { #(ci.OfBranch(branch.0), branch.1) }),
    )
  use Nil <- result.try(
    list.try_each(ci.stale(existing, current), fn(report) {
      swap(report, Some(report), None)
    }),
  )
  Ok(Memory(..memory, etag:, pulls:, holds_until: until))
}

/// The pulls a writer asked for since the mark, the mark read, and the
/// mark to store. The first poll of a repository records the newest comment
/// and honours none, so turning CI on never builds old requests.
fn requests(
  repo: Repository,
  hub: Hub,
  pulls: List(ci.Pull),
) -> Result(#(List(Int), Option(Int), Option(Int)), Fault) {
  use mark <- result.try(store.mark(repo.name))
  use comments <- result.try(hub.comments(repo.name))

  // The newest comment ID read becomes the next mark.
  let newest =
    list.fold(comments, mark, fn(best, comment) {
      case best {
        Some(id) if id >= comment.id -> best
        Some(_) | None -> Some(comment.id)
      }
    })

  // An empty first poll still records a mark, so the next one reads requests.
  let newest = case mark, newest {
    None, None -> Some(0)
    _, _ -> newest
  }

  // Requests count only on open pulls, from comments after the mark.
  let open = list.map(pulls, fn(pull) { pull.number })

  // The first poll honours no request, since the mark starts there.
  let fresh = case mark {
    None -> []
    Some(seen) -> list.filter(comments, fn(comment) { comment.id > seen })
  }

  let asking =
    list.filter_map(fresh, fn(comment) {
      case comment.pull, ci.requests_build(comment.body) {
        Some(number), True ->
          case list.contains(open, number) {
            True -> Ok(#(number, comment.author))
            False -> Error(Nil)
          }
        Some(_), False | None, _ -> Error(Nil)
      }
    })

  // One lookup per author, and a reader's request is ignored.
  use authorities <- result.try(
    list.unique(list.map(asking, fn(pair) { pair.1 }))
    |> list.try_map(fn(author) {
      hub.authority(repo.name, author)
      |> result.map(fn(authority) { #(author, authority) })
    }),
  )
  let requested =
    list.filter_map(asking, fn(pair) {
      case list.key_find(authorities, pair.1) {
        Ok(ci.Writer) -> Ok(pair.0)
        Ok(ci.Reader) | Error(Nil) -> Error(Nil)
      }
    })
    |> list.unique
  Ok(
    #(requested, mark, case newest == mark {
      True -> None
      False -> newest
    }),
  )
}

/// Post the statuses that changed and admit the runs still to admit.
///
/// ## Examples
///
/// ```gleam
/// // watch.advance(cfg, repo, watch, hub, memory, clock)
/// ```
pub fn advance(
  cfg: Config,
  repo: Repository,
  watch: Watch,
  hub: Hub,
  memory: Memory,
  clock: Int,
) -> Memory {
  // An unreadable store leaves everything for the next tick.
  case store.reports(repo.name) {
    Error(reason) -> {
      log("cannot read CI reports of " <> repo.name, reason)
      memory
    }
    Ok(reports) -> {
      let reports = list.map(reports, publish(repo, watch, hub, _))
      let admissions =
        list.fold(reports, memory.admissions, fn(table, report) {
          case report.progress {
            ci.Admitting -> admit_due(cfg, repo, report, table, clock)
            ci.Admitted | ci.Refused(_) | ci.Declined(_) ->
              reconcile.resolved(table, report.run)
          }
        })
      Memory(..memory, admissions:)
    }
  }
}

/// Post a report's status if it changed, then record what was posted. The
/// result is the report as this pass last stored it.
fn publish(
  repo: Repository,
  watch: Watch,
  hub: Hub,
  report: ci.Report,
) -> ci.Report {
  // A posted final status of an admitted run never changes again.
  let settled = case report.progress, report.posted {
    ci.Admitted, Some(ci.Status(ci.Pending, _)) | ci.Admitted, None -> False
    ci.Admitted, Some(_) -> True
    ci.Admitting, _ | ci.Refused(_), _ | ci.Declined(_), _ -> False
  }

  use <- bool.guard(settled, report)

  // Only an admitted run has a phase to read.
  let found = case report.progress {
    ci.Admitted -> store.find(report.run)
    ci.Admitting | ci.Refused(_) | ci.Declined(_) -> Ok(None)
  }

  // A run that cannot be read is tried again next tick.
  case found {
    Error(reason) -> {
      log("cannot read run " <> report.run, reason)
      report
    }
    Ok(run) -> {
      let wanted = ci.desired(report, run)
      use <- bool.guard(!ci.unposted(report, wanted), report)
      let next = ci.Report(..report, posted: Some(wanted))
      let posted =
        hub.post(repo.name, report.head, report.context, wanted, watch.url)
        |> result.try(fn(_) {
          store.swap_report(report.repo, report.run, Some(report), Some(next))
        })

      // A swap another controller won leaves its report for the next pass.
      case posted {
        Ok(True) -> next
        Ok(False) -> report
        Error(reason) -> {
          log("cannot post the status of " <> report.run, reason)
          report
        }
      }
    }
  }
}

/// Admit one report's run unless its backoff is still running.
fn admit_due(
  cfg: Config,
  repo: Repository,
  report: ci.Report,
  table: Dict(String, reconcile.Retry),
  clock: Int,
) -> Dict(String, reconcile.Retry) {
  use <- bool.guard(!reconcile.due(table, report.run, clock), table)

  // A durable refusal ends the report's attempts, and anything else is
  // tried again later.
  case admit(cfg, repo, report) {
    Ok(progress) ->
      case swap(report, Some(report), Some(ci.Report(..report, progress:))) {
        Ok(Nil) -> reconcile.resolved(table, report.run)
        Error(reason) -> {
          log("cannot record the admission of " <> report.run, reason)
          reconcile.failed(table, report.run, clock)
        }
      }
    Error(reason) -> {
      log("cannot admit " <> report.run, reason)
      reconcile.failed(table, report.run, clock)
    }
  }
}

/// Admit a report's run, or name why the head can never be built. A run
/// already in the queue under the report's ID was admitted by an earlier
/// pass that stopped before recording it.
fn admit(
  cfg: Config,
  repo: Repository,
  report: ci.Report,
) -> Result(ci.Progress, Fault) {
  use found <- result.try(store.find(report.run))
  use <- bool.guard(option.is_some(found), Ok(ci.Admitted))
  let refused = fn(reason: Fault) {
    case reason {
      fault.Invalid(detail) | fault.NotFound(detail) -> Ok(ci.Refused(detail))
      fault.Unavailable(_)
      | fault.Conflict(_)
      | fault.Internal(_)
      | fault.Unauthorized(_)
      | fault.Forbidden(_) -> Error(reason)
    }
  }

  // A head the request rules refuse can never be built.
  case request.build(report.run, repo.name, report.head, repo.target, None) {
    Error(rejection) -> Ok(ci.Refused(request.message(rejection)))
    Ok(build) ->
      case prepare.build(cfg, repo, build) {
        Error(reason) -> refused(reason)
        Ok(tasks) ->
          store.admit(
            report.run,
            repo.name,
            report.head,
            repo.target,
            queue.Build,
            hints.order(repo.name, tasks),
          )
          |> result.replace(ci.Admitted)
          |> result.try_recover(refused)
      }
  }
}

/// Swap a report in the store. A report another controller changed first
/// is not an error: the next pass reads what it wrote.
fn swap(
  report: ci.Report,
  from: Option(ci.Report),
  to: Option(ci.Report),
) -> Result(Nil, Fault) {
  store.swap_report(report.repo, report.run, from, to) |> result.replace(Nil)
}

/// The run ID a head builds under: the commit's short form, then a digest
/// of the repository, subject, head and target, so a head is admitted once
/// per target and two repositories never share an ID.
///
/// ## Examples
///
/// ```gleam
/// // watch.run_id(repo, ci.OfPull(7), sha)
/// ```
pub fn run_id(repo: Repository, subject: ci.Subject, head: String) -> String {
  // The subject is named in words, so pull 7 and branch 7 differ.
  let subject = case subject {
    ci.OfPull(number) -> "pull " <> int.to_string(number)
    ci.OfBranch(name) -> "branch " <> name
  }

  let digest =
    crypto.hash(
      crypto.Sha256,
      bit_array.from_string(string.join(
        [repo.name, subject, head, repo.target],
        "\n",
      )),
    )
    |> bit_array.base16_encode
    |> string.lowercase
  "ci-" <> string.slice(head, 0, 12) <> "-" <> string.slice(digest, 0, 16)
}

/// The status context a repository's heads are reported under.
///
/// ## Examples
///
/// ```gleam
/// // watch.context(repo) == "gantry/check"
/// ```
pub fn context(repo: Repository) -> String {
  "gantry/" <> repo.target
}

/// Wall-clock milliseconds since the Unix epoch.
fn wall_ms() -> Int {
  let #(seconds, nanoseconds) =
    timestamp.system_time() |> timestamp.to_unix_seconds_and_nanoseconds
  seconds * 1000 + nanoseconds / 1_000_000
}

/// Log a CI failure. GitHub or a peer being unavailable clears itself, and
/// anything else needs an operator.
fn log(context: String, reason: Fault) -> Nil {
  // A dependency that is down clears itself.
  let level = case reason {
    fault.Unavailable(_) | fault.Conflict(_) -> logging.Warning
    fault.Invalid(_)
    | fault.Unauthorized(_)
    | fault.Forbidden(_)
    | fault.NotFound(_)
    | fault.Internal(_) -> logging.Error
  }

  logging.log(level, "ci: " <> context <> ": " <> fault.detail(reason))
}
