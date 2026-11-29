//// A seeded simulation of the CI loop. GitHub, the durable store and two
//// controllers are modelled, and the production decisions in
//// `gantry_core/ci` drive them. The fault schedule adds what the live loop
//// can meet: a status post that reaches GitHub and loses its answer, a post
//// that fails, a controller that stops between committing its reports and
//// moving the comment mark, two controllers that poll from the same read,
//// and a `/gantry check` comment that the poll first reads after a newer
//// push to the same pull.
////
//// Each event checks the safety invariants, and a heal with no faults must
//// leave every current head showing the status its run earned.
////
//// | Invariant | Meaning |
//// | --- | --- |
//// | success is earned | GitHub never shows success on a head whose run did not pass |
//// | one report per head | No two reports share a subject and head |
//// | manual needs a writer | Under `Manual`, a built pull head had a writer's request read by a poll |
//// | forks need a writer | A fork head is built only after a writer's request |
//// | final once | A report's posted status turns final at most once |
//// | healed | After the heal, every report's status is what it wants, and is recorded |
//// | results shown | After the heal, every admitted run's commit shows the run's result |

import gantry_core/ci
import gantry_core/graph
import gantry_core/queue
import gantry_core/sandbox
import gleam/dict.{type Dict}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string

type Pr {
  Pr(head: String, stage: ci.Stage, origin: ci.Origin)
}

type Comment {
  Comment(id: Int, pull: Int, writer: Bool, body: String)
}

type World {
  World(
    seed: Int,
    trigger: ci.Trigger,
    pulls: Dict(Int, Pr),
    comments: List(Comment),
    next_id: Int,
    next_sha: Int,
    statuses: Dict(String, List(ci.Status)),
    reports: Dict(String, String),
    mark: Option(Int),
    first_mark: Option(Int),
    runs: Dict(String, queue.Run),
    outcomes: Dict(String, Bool),
    finals: Dict(String, Int),
    asked: Set(#(Int, String)),
    violations: List(String),
  )
}

/// The faults one event may meet.
type Fault {
  Clean
  LosePost
  FailPost
  CrashBeforeMark
  Race
}

/// Simulate `count` seeds from `first`, each `events` long, and return how
/// many broke an invariant.
///
/// ## Examples
///
/// ```gleam
/// // ci_dst.sweep(1, 100, 128) == 0
/// ```
pub fn sweep(first: Int, count: Int, events: Int) -> Int {
  int.range(first, first + count, 0, fn(broken, seed) {
    case run(seed, events) {
      [] -> broken
      [_, ..] -> broken + 1
    }
  })
}

/// Simulate one seed and return the invariant violations it found.
///
/// ## Examples
///
/// ```gleam
/// // ci_dst.run(7, 128) == []
/// ```
pub fn run(seed: Int, events: Int) -> List(String) {
  let #(pick, seed) = next(int.max(1, seed % 2_147_483_646))
  let trigger = case pick % 3 {
    0 -> ci.Manual
    1 -> ci.WhenReady
    _ -> ci.EveryPush
  }
  let world =
    World(
      seed:,
      trigger:,
      pulls: dict.new(),
      comments: [],
      next_id: 1,
      next_sha: 1,
      statuses: dict.new(),
      reports: dict.new(),
      mark: None,
      first_mark: None,
      runs: dict.new(),
      outcomes: dict.new(),
      finals: dict.new(),
      asked: set.new(),
      violations: [],
    )
  let world =
    int.range(0, events, world, fn(world, _) { event(world) |> check })
  heal(world).violations
}

// ---------------------------------------------------------------------------
// Randomness
// ---------------------------------------------------------------------------

/// A Park-Miller step, exact on both targets.
fn next(seed: Int) -> #(Int, Int) {
  let seed = seed * 48_271 % 2_147_483_647
  #(seed, seed)
}

fn roll(world: World, below: Int) -> #(Int, World) {
  let #(value, seed) = next(world.seed)
  #(value % below, World(..world, seed:))
}

fn fault(world: World) -> #(Fault, World) {
  let #(n, world) = roll(world, 10)
  let fault = case n {
    0 -> LosePost
    1 -> FailPost
    2 -> CrashBeforeMark
    3 -> Race
    _ -> Clean
  }
  #(fault, world)
}

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

fn event(world: World) -> World {
  let #(op, world) = roll(world, 9)
  case op {
    0 -> push(world)
    1 -> comment(world)
    2 -> reshape(world)
    3 | 4 -> {
      let #(fault, world) = fault(world)
      poll(world, fault)
    }
    5 | 6 -> {
      let #(fault, world) = fault(world)
      advance(world, fault)
    }
    7 -> settle_one(world)
    _ -> comment_then_push(world)
  }
}

/// Push a new head to an open pull, or open a new pull.
fn push(world: World) -> World {
  let #(n, world) = roll(world, 5)
  let sha = "s" <> int.to_string(world.next_sha)
  let world = World(..world, next_sha: world.next_sha + 1)
  let number = n + 1
  case dict.get(world.pulls, number) {
    Ok(pr) ->
      World(
        ..world,
        pulls: dict.insert(world.pulls, number, Pr(..pr, head: sha)),
      )
    Error(Nil) -> {
      let #(shape, world) = roll(world, 4)
      let stage = case shape % 2 {
        0 -> ci.Ready
        _ -> ci.Drafting
      }
      let origin = case shape / 2 {
        0 -> ci.Upstream
        _ -> ci.Fork
      }
      World(
        ..world,
        pulls: dict.insert(world.pulls, number, Pr(sha, stage, origin)),
      )
    }
  }
}

/// Comment on an open pull, as a writer or a reader, asking or not.
fn comment(world: World) -> World {
  case dict.keys(world.pulls) {
    [] -> world
    open -> {
      let #(i, world) = roll(world, list.length(open))
      let #(kind, world) = roll(world, 4)
      let assert Ok(number) = list.first(list.drop(open, i))
      let body = case kind {
        3 -> "looks good"
        _ -> "/gantry check"
      }
      let comment = Comment(world.next_id, number, kind != 2, body)
      World(
        ..world,
        comments: [comment, ..world.comments],
        next_id: world.next_id + 1,
      )
    }
  }
}

/// A writer asks on a pull and the head moves before the next poll.
fn comment_then_push(world: World) -> World {
  case dict.to_list(world.pulls) {
    [] -> push(world)
    [#(number, pr), ..] -> {
      let comment = Comment(world.next_id, number, True, "/gantry check")
      let sha = "s" <> int.to_string(world.next_sha)
      World(
        ..world,
        comments: [comment, ..world.comments],
        next_id: world.next_id + 1,
        next_sha: world.next_sha + 1,
        pulls: dict.insert(world.pulls, number, Pr(..pr, head: sha)),
      )
    }
  }
}

/// Mark a pull ready, back to draft, or close it.
fn reshape(world: World) -> World {
  case dict.to_list(world.pulls) {
    [] -> world
    open -> {
      let #(i, world) = roll(world, list.length(open))
      let #(how, world) = roll(world, 3)
      let assert Ok(#(number, pr)) = list.first(list.drop(open, i))
      let pulls = case how {
        0 -> dict.delete(world.pulls, number)
        1 -> dict.insert(world.pulls, number, Pr(..pr, stage: ci.Ready))
        _ -> dict.insert(world.pulls, number, Pr(..pr, stage: ci.Drafting))
      }
      World(..world, pulls:)
    }
  }
}

// ---------------------------------------------------------------------------
// The controller loop over the production decisions
// ---------------------------------------------------------------------------

fn id(subject: ci.Subject, head: String) -> String {
  case subject {
    ci.OfPull(n) -> "pull" <> int.to_string(n) <> "@" <> head
    ci.OfBranch(name) -> name <> "@" <> head
  }
}

fn stored(world: World) -> List(ci.Report) {
  dict.values(world.reports)
  |> list.filter_map(fn(text) {
    json.parse(text, ci.decoder()) |> result.replace_error(Nil)
  })
  |> list.sort(fn(a, b) { string.compare(a.run, b.run) })
}

/// What one controller reads and decides in a poll.
type Plan {
  Plan(
    changes: List(ci.Change),
    stale: List(ci.Report),
    mark: Option(Int),
    newest: Option(Int),
    requested: List(Int),
  )
}

fn plan(world: World) -> Plan {
  let pulls =
    dict.to_list(world.pulls)
    |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
    |> list.map(fn(pair) {
      let #(number, pr) = pair
      ci.Pull(number, pr.head, pr.stage, pr.origin)
    })
  let open = list.map(pulls, fn(pull) { pull.number })
  let fresh = case world.mark {
    None -> []
    Some(seen) -> list.filter(world.comments, fn(c) { c.id > seen })
  }
  let requested =
    list.filter_map(fresh, fn(c) {
      case
        c.writer && ci.requests_build(c.body) && list.contains(open, c.pull)
      {
        True -> Ok(c.pull)
        False -> Error(Nil)
      }
    })
    |> list.unique
  let newest = case world.comments {
    [c, ..] -> Some(c.id)
    [] -> Some(0)
  }
  let existing = stored(world)
  let decisions = ci.decide(world.trigger, pulls, requested, [])
  let current =
    list.map(pulls, fn(pull) { #(ci.OfPull(pull.number), pull.head) })
  Plan(
    ci.reconcile("o/p", decisions, existing, requested, id, "gantry/check"),
    ci.stale(existing, current),
    world.mark,
    newest,
    requested,
  )
}

/// Swap one report if the store still holds `from`.
fn swap(
  world: World,
  run: String,
  from: Option(ci.Report),
  to: Option(ci.Report),
) -> World {
  let current =
    dict.get(world.reports, run)
    |> result.try(fn(text) {
      json.parse(text, ci.decoder()) |> result.replace_error(Nil)
    })
    |> option.from_result
  case current == from {
    False -> world
    True ->
      case to {
        Some(report) -> {
          let world = count_final(world, from, report)
          World(
            ..world,
            reports: dict.insert(
              world.reports,
              run,
              json.to_string(ci.encode(report)),
            ),
          )
        }
        None -> World(..world, reports: dict.delete(world.reports, run))
      }
  }
}

/// Count a report's posted status turning final.
fn count_final(world: World, from: Option(ci.Report), to: ci.Report) -> World {
  let final = fn(report: Option(ci.Report)) {
    case report {
      Some(ci.Report(progress: ci.Admitted, posted: Some(status), ..)) ->
        status.signal != ci.Pending
      Some(_) | None -> False
    }
  }
  case final(Some(to)) && !final(from) {
    True ->
      World(
        ..world,
        finals: dict.upsert(world.finals, to.run, fn(n) {
          option.unwrap(n, 0) + 1
        }),
      )
    False -> world
  }
}

fn commit(world: World, plan: Plan, fault: Fault) -> World {
  let world =
    list.fold(plan.changes, world, fn(world, change) {
      case change {
        ci.Create(report) -> swap(world, report.run, None, Some(report))
        ci.Replace(from, to) -> swap(world, from.run, Some(from), Some(to))
      }
    })

  // A writer's request a poll read is what allows a manual or fork build.
  let world =
    list.fold(plan.requested, world, fn(world, number) {
      case dict.get(world.pulls, number) {
        Ok(pr) ->
          World(..world, asked: set.insert(world.asked, #(number, pr.head)))
        Error(Nil) -> world
      }
    })
  case fault {
    CrashBeforeMark -> world
    Clean | LosePost | FailPost | Race -> {
      let world = case world.mark == plan.mark && plan.newest != plan.mark {
        True ->
          World(..world, mark: plan.newest, first_mark: case world.first_mark {
            None -> plan.newest
            Some(_) -> world.first_mark
          })
        False -> world
      }
      list.fold(plan.stale, world, fn(world, report) {
        swap(world, report.run, Some(report), None)
      })
    }
  }
}

/// One poll, or two controllers polling from the same read.
fn poll(world: World, fault: Fault) -> World {
  let first = plan(world)
  case fault {
    Race -> commit(commit(world, first, Clean), first, Clean)
    Clean | LosePost | FailPost | CrashBeforeMark -> commit(world, first, fault)
  }
}

/// Post the statuses that changed and admit what is still admitting.
fn advance(world: World, fault: Fault) -> World {
  list.fold(stored(world), world, fn(world, report) {
    let run = dict.get(world.runs, report.run) |> option.from_result
    let wanted = ci.desired(report, run)
    let world = case ci.unposted(report, wanted) {
      False -> world
      True -> {
        let reached = case fault {
          FailPost -> False
          Clean | LosePost | CrashBeforeMark | Race -> True
        }
        let world = case reached {
          True ->
            World(
              ..world,
              statuses: dict.upsert(world.statuses, report.head, fn(seen) {
                [wanted, ..option.unwrap(seen, [])]
              }),
            )
          False -> world
        }
        case fault {
          Clean | CrashBeforeMark | Race ->
            swap(
              world,
              report.run,
              Some(report),
              Some(ci.Report(..report, posted: Some(wanted))),
            )
          LosePost | FailPost -> world
        }
      }
    }
    admit(world, report.run)
  })
}

/// Admit the run of a report that is still admitting.
fn admit(world: World, run: String) -> World {
  let found =
    dict.get(world.reports, run)
    |> result.try(fn(text) {
      json.parse(text, ci.decoder()) |> result.replace_error(Nil)
    })
  case found {
    Ok(ci.Report(progress: ci.Admitting, ..) as report) -> {
      let #(outcome, world) = roll(world, 3)
      let world =
        World(
          ..world,
          runs: dict.insert(world.runs, run, pending_run(report)),
          outcomes: dict.insert(world.outcomes, run, outcome != 0),
        )
      swap(
        world,
        run,
        Some(report),
        Some(ci.Report(..report, progress: ci.Admitted)),
      )
    }
    Ok(_) | Error(Nil) -> world
  }
}

fn work(step: queue.Step) -> queue.Work {
  let action = graph.action("check", ["true"], [], [], [], [], 60)
  queue.Work(
    queue.whole_task(action, "src", "recipe", "linux", "img", sandbox.Strict),
    step,
  )
}

fn pending_run(report: ci.Report) -> queue.Run {
  queue.Run(report.run, "o/p", report.head, "check", queue.Build, [
    work(queue.Pending(0)),
  ])
}

/// Finish one pending run with the outcome it was given at admission.
fn settle_one(world: World) -> World {
  let pending =
    dict.to_list(world.runs)
    |> list.filter(fn(pair) { queue.phase(pair.1) == queue.PhasePending })
  case pending {
    [] -> world
    [#(name, run), ..] -> settle(world, name, run)
  }
}

fn settle(world: World, name: String, run: queue.Run) -> World {
  let passes = dict.get(world.outcomes, name) |> result.unwrap(True)
  let step = case passes {
    True -> queue.Passed(queue.proof(queue.Key("k", []), [], ""))
    False -> queue.Failed(queue.Reported("exit 1"), "")
  }
  World(
    ..world,
    runs: dict.insert(world.runs, name, queue.Run(..run, work: [work(step)])),
  )
}

// ---------------------------------------------------------------------------
// Invariants
// ---------------------------------------------------------------------------

fn violate(world: World, what: String) -> World {
  World(..world, violations: [what, ..world.violations])
}

fn check(world: World) -> World {
  let reports = stored(world)
  let world =
    dict.fold(world.statuses, world, fn(world, sha, seen) {
      let passed =
        dict.values(world.runs)
        |> list.any(fn(run) {
          run.revision == sha && queue.phase(run) == queue.PhasePassed
        })
      case list.any(seen, fn(s) { s.signal == ci.Success }) && !passed {
        True -> violate(world, "success without a passing run on " <> sha)
        False -> world
      }
    })
  let heads = list.map(reports, fn(r) { #(r.subject, r.head) })
  let world = case list.unique(heads) == heads {
    True -> world
    False -> violate(world, "two reports share a head")
  }
  let world =
    list.fold(reports, world, fn(world, report) {
      case report.subject, report.progress {
        ci.OfPull(number), ci.Admitted | ci.OfPull(number), ci.Admitting -> {
          let asked = set.contains(world.asked, #(number, report.head))
          let fork = case dict.get(world.pulls, number) {
            Ok(pr) -> pr.origin == ci.Fork && pr.head == report.head
            Error(Nil) -> False
          }
          case world.trigger == ci.Manual && !asked, fork && !asked {
            True, _ ->
              violate(world, "manual build without a request: " <> report.run)
            _, True ->
              violate(world, "fork build without a request: " <> report.run)
            False, False -> world
          }
        }
        _, _ -> world
      }
    })
  dict.fold(world.finals, world, fn(world, run, n) {
    case n > 1 {
      True -> violate(world, "final status recorded twice for " <> run)
      False -> world
    }
  })
}

/// Settle every run, then run faultless polls and advances until nothing
/// changes, and check each current head shows what its report wants.
fn heal(world: World) -> World {
  let world =
    int.range(0, 4, world, fn(world, _) {
      let world =
        dict.fold(world.runs, world, fn(world, name, run) {
          case queue.phase(run) == queue.PhasePending {
            True -> settle(world, name, run)
            False -> world
          }
        })
      world |> poll(Clean) |> advance(Clean) |> check
    })
  let world =
    dict.fold(world.runs, world, fn(world, name, run) {
      case queue.phase(run) == queue.PhasePending {
        True -> settle(world, name, run)
        False -> world
      }
    })
  let world = world |> advance(Clean) |> advance(Clean) |> check
  // Every admitted run ends showing its result, even once its head is old.
  let world =
    dict.fold(world.runs, world, fn(world, name, run) {
      let earned = case queue.phase(run) {
        queue.PhasePassed -> ci.Success
        _ -> ci.Failure
      }
      let shown =
        dict.get(world.statuses, run.revision) |> result.try(list.first)
      case shown {
        Ok(status) if status.signal == earned -> world
        _ -> violate(world, "result never shown for " <> name)
      }
    })
  list.fold(stored(world), world, fn(world, report) {
    let run = dict.get(world.runs, report.run) |> option.from_result
    let wanted = ci.desired(report, run)
    let shown = dict.get(world.statuses, report.head) |> result.try(list.first)
    case report.posted == Some(wanted) && shown == Ok(wanted) {
      True -> world
      False -> violate(world, "not healed: " <> report.run)
    }
  })
}
