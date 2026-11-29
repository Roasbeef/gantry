# CI polls GitHub and posts commit statuses, on demand by default

**Status** · Accepted · 2026-11-29

Gantry ran only what someone asked for through the API, and told GitHub
nothing. This record states how it acts as a repository's CI
([#26](https://github.com/Roasbeef/gantry/issues/26)) without building every
push an agent makes to a draft.

## Decision

A repository opts in with a `ci` table in `controller.toml`. Without one,
nothing changes.

**The controller polls.** GitHub cannot reach a controller that serves only
its tailnet, so a poll asks GitHub instead:
- It lists open pulls with an ETag, so an unchanged list costs no rate limit.
- It reads the repository's 100 newest comments.
- It reads the head of each watched branch.

One controller polls a repository at a time. It holds a lease in the store
whose wall-clock deadline is three poll intervals away.

**The trigger decides what builds unasked.**

| Trigger | What starts a run without a request |
| --- | --- |
| `manual`, the default | Nothing |
| `ready` | A head of a pull that is not a draft |
| `push` | A head of any pull |

Some rules hold under every trigger:
- A watched branch head always builds.
- A `/gantry check` comment from someone with write, maintain or admin
  access builds the pull's current head, a draft's or a fork's included.
- A fork's head never builds without such a comment. Its status says so and
  stays pending.

**A report is the durable intent.** Before a run is admitted or a status is
posted, the controller records a report under `ci/<repo>/<run>`, keyed by
the run ID it derives from the repository, subject, head and target.

A pass then advances each report:
- It admits a report still `Admitting` and records `Admitted`. A head that
  admission refuses for good, such as one without a manifest, is recorded
  `Refused` with the reason.
- It posts the status `ci.desired` derives whenever that differs from the
  one the report last recorded, then records it.

A report goes only when its head is no longer current and its run can no
longer change. The comment mark moves only after the reports a poll
created are durable.

**Commit statuses, not check runs.** A fine-grained `GH_TOKEN` with
`statuses: write` can post them, while check runs need a GitHub App. The
context is `gantry/<target>`.

## Why

**On demand by default, because agents push drafts.** An agent iterating
on a draft can push dozens of times, and each push under `push` would
occupy slots. Suites shrink each run but still run it. With `manual` a
human or agent decides when a head is worth checking. With `ready` drafts
stay free until someone marks them ready.

**A required check never passes unbuilt.** A head nobody asked for shows no
`gantry/check` status at all, so branch protection keeps it from merging. A
declined fork shows a pending status that says what would build it. Nothing
posts success without a passing run, which the simulation checks on every
event.

**Recovery by identity, not by memory.** Every effect is either idempotent
or guarded by the report it came from:
- Admission is idempotent by run ID, and a pass that finds the run already
  in the queue records `Admitted` without preparing it again.
- A status post is idempotent on GitHub's side, so a post whose answer was
  lost is posted again.
- A report swap compares the report it read, so two controllers acting on
  one observation apply it once.

The actor's memory is only an ETag, a cached listing, and backoff timers,
and losing it costs one extra poll.

**A comment builds the head the poll reads.** A comment carries no commit,
and a pull's timeline is a second API call per pull. A request applies to
the head that the poll reading it sees, and is honoured once: a later push
needs a new request, or the trigger. When a push lands between the comment
and the poll, the newer head builds, which is the one the commenter would
want merged. The simulation includes this case.

## Consequences

- Statuses link to the dashboard (`url`), which has no per-run page yet.
- A poll reads at most 100 open pulls and 100 comments. More than 100
  comments between two polls lose the oldest requests, and more than 100
  open pulls leave the oldest unbuilt.
- The first poll of a repository records the newest comment and honours
  none, so turning CI on never builds old requests.
- A superseded head's run is not cancelled. It runs to its end and posts
  its status on its own commit, which GitHub no longer shows on the pull.
- `/gantry check` on a head that already ran does not rerun it. A rerun
  needs a new commit or a cold build through the API.
- A fork head built on request runs with the repository's sandbox and, when
  `caches = true`, its shared caches. A writer's request is the decision to
  run that code, so it should follow a read of the diff.
- The lease is a wall-clock deadline. Two controllers whose clocks differ by
  more than three poll intervals can both post, and they post the same
  statuses.

## Alternatives considered

- **A webhook receiver.** It needs the controller reachable from GitHub,
  and a missed delivery needs a poll anyway. It can be added later in front
  of the same reports.
- **Check runs through a GitHub App.** Richer output, but an App to
  register and a private key to hold. Deferred.
- **A label as the request.** A label is state rather than an event, so
  "run this head" would need clearing after each build, and label changes
  need a timeline read per pull. A comment is one repository-wide read.
- **Build everything, cancel superseded heads.** Cancellation does not exist
  in the queue yet, and even with it each push would start work an agent
  did not want checked.
