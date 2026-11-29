# Handoff

This file is where a fresh session starts. It says where the tree stands
against its plan, what to work on next, what was ruled on already, and what
is open on purpose. It is rewritten at the end of each body of work and is
not appended to. [Tour of the code](guide/tour.md) ·
[Status](architecture/runtime.md#status)

**This pass (2026-11-29, second).** Branch `claude/gantry-ci-0p2oke`, stacked
on `claude/smart-test-diffing-0p2oke` (PR #28) at `cc63121`, makes the
controller a repository's CI ([#26](https://github.com/Roasbeef/gantry/issues/26),
[below](#gantry-as-a-repositorys-ci),
[ADR 006](adr/006-ci-polls-and-posts-statuses-on-demand.md)). At its head
`make check` exits 0 (134 core tests on BEAM and on JavaScript, 223 server
tests, 33 dashboard tests, 4 `gantry_pipeline` tests on each target, lint 0
errors and 40 warnings), `scripts/queue-dst.sh sweep 1 1000 128` reports 0
safety violations, and the new `scripts/queue-dst.sh ci 1 2000 128` reports
0 broken seeds. With the installed release and `GANTRY_WORKER_NOFILE=16384`,
`make e2e` exits 0 with 14 checks. The watcher runs in that release but polls
nothing, since the harness repository has no `ci` table. **Not run:** a live
poll and status post against GitHub. This session reached GitHub only through
its Git proxy, so the pilot in
[adopting Gantry for Loom](#adopting-gantry-for-loom) item 1 is still the
exit.

**The pass before (2026-11-29).** Branch `claude/smart-test-diffing-0p2oke`,
on `main` at `ff36c25`, adds suites: a manifest entry that runs a Go
module's or a Gleam package's tests as one action per test unit, so an edit
reruns only the units whose files it touched
([below](#running-only-the-tests-an-edit-reaches),
[ADR 004](adr/004-suites-select-tests-through-the-cache.md)). At its head
`make check` exited 0 (117 core, 211 server, 33 dashboard, 4 pipeline tests),
the queue sweep reported 0 safety violations and 0 layout mismatches, and
`make e2e` exited 0 with 14 checks, including one that runs a suite across
voters.

**Baseline.** `main` at `1daf7b9` (2026-11-27). Its last code commit is
`5c95c58` (#22, the attempt cgroup), and everything after it is
documentation. This pass changed only this file and did not re-run the
gates; the figures below are the last ones recorded. The next body of work is
[adopting Gantry as Loom's CI](#adopting-gantry-for-loom), starting with
[#26](https://github.com/Roasbeef/gantry/issues/26).

The indexed layout was last gated on branch `indexed-queue-layout` at
`7fa0052` (2026-11-25). At that commit
`make check` exits 0 (49 core tests on BEAM and on JavaScript, 134 server
tests, Loom lint with 0 errors and 17 warnings, 3 of them from before this
branch). The queue simulations report 0 safety and 0 liveness violations:
`sweep 1 1000 128`, `swarm 1 10000 128`, `churn 73 128`, `growth 2000`, and
`ops`. On a Linux host (Ubuntu 24.04, 4 vCPU) the release and install exit 0,
`make e2e` exits 0 with all 9 checks, and `make model-check` exits 0 with
109,896 distinct states. The benchmark numbers were measured at `9f273c1`,
and the later commits only reshape lint. The previous edition's claims that
changed are under
[what the previous edition got wrong](#what-the-previous-edition-got-wrong).
The `worker-drain` branch, rebased on it, adds the worker drain and
interrupted attempts (slice 9, first item). At its head `make check` exits
0 (50 core tests on each target, 142 server tests, lint 0 errors and the
same 17 warnings), and `sweep 1 1000 128` reports 0 violations, with 411
interruptions replayed through the indexed layout and no mismatch. Before
the rebase, on the same Linux host, `make e2e` passed all 10 checks,
including a worker sent SIGTERM mid-action whose run passes.

## Where the tree is

| Area | Where it stands |
| --- | --- |
| Controller and queue | Pinned Git inputs, declared and ad hoc actions, an indexed Khepri layout (a key per run, small indexes, one transaction per decision), lease expiry and reassignment (3 attempts), skipped steps after a failure, deferred preparation of waiting groups, retention, typed failure and block reasons |
| Controller API and operations | Per-worker credentials, typed HTTP errors, a persistent Git mirror per repository with per-intent backoff, policy denials that block a run, a supervised listener and reconciler, logging |
| Worker | Result recorded before cleanup, collector preflight, Gun connection reuse with progress timeouts, journal pruned on acknowledgement, SQLite exclusive lock, Weft-run `docker start` with cancel, one port runner, configurable process, file, and `/tmp` limits |
| CLI | Gleam (`gantry/cli*`), no jq or curl at runtime, onboarding (`init --local`, `local start`, `worker setup`) in the same program, schema in `packages/server/priv` |
| Verification | TLA+ model with expiry, waiting, and skipping (TLC: 109,896 distinct states, exit 0), seeded queue simulations (`sweep`, `churn`, `growth`) that also replay every operation through the layout and compare, live gate `make e2e` |
| Throughput | One voter holds 100 actions per second across 100 repositories on four vCPUs (ready p99 145 ms), and saturates near 110. Three voters on that host hold 75 ([measurements](controller-load.md#the-indexed-layout-9f273c1)) |
| GitHub | Reads pull metadata and lands submit groups by push, piloted on a disposable, unprotected branch. It does not discover new heads or post commit statuses, so it cannot yet be a repository's CI ([#26](https://github.com/Roasbeef/gantry/issues/26)). Protected-branch rules are not piloted |
| Loom on the fleet | Eleven actions (a shared `prepare` and ten lanes) on two `loom` slots, every lane's outcome matching Loom's CI. Estimated makespan about 12.5 minutes against 47 for the first run. Proposed to Loom in [Roasbeef/loom#1408](https://github.com/Roasbeef/loom/pull/1408), started by hand, not wired to Loom's CI |
| Documentation | Brought level with the code in this pass, and a tour, an API reference, a scheduling page, and an operations page added |
| Dashboard | A Lustre pressure board at `/ui` reads `GET /v1/fleet` with an optional view token, verified against a local controller and two Docker slots, and not yet against the live fleet ([design note](design-notes/dashboard.md)) |

### Gantry as a repository's CI

A `ci` table on a repository in `controller.toml` makes the controller poll
GitHub and post a `gantry/<target>` commit status on each head it builds
([integrating](integrating.md#run-as-the-repositorys-ci)). The decisions are
pure, in `gantry_core/ci`:
- `decide` picks the heads, from the trigger, the open pulls, the writers'
  `/gantry check` requests, and the watched branches.
- `reconcile` and `stale` change the stored reports.
- `desired` derives each status from the report and its run.

`gantry/watch` is the actor. It takes a per-repository lease in the store,
polls with an ETag, records reports under `ci/<repo>/<run>`, admits their
runs, and posts what changed.

| Trigger | Builds unasked |
| --- | --- |
| `manual` (default) | nothing, only a writer's `/gantry check` |
| `ready` | heads of pulls that are not drafts |
| `push` | every head |

A fork builds only on a writer's request, and until then its status stays
pending with a note.

The report is the durable intent, written before admission and before any
post. Admission is idempotent by run ID, a post is idempotent on GitHub, and
a report swap compares what it read, so every crash point recovers by
identity. ADR 006 has the crash table.

`ci_dst` simulates two controllers over the production decisions, with five
faults:
- a post whose answer is lost
- a post that fails
- a stop between the reports and the comment mark
- two polls from one read
- a request read after a newer push

It checks six invariants:
- no success without a passing run
- one report per head
- manual and fork builds only on a request
- a final status recorded once
- every run's result shown after the heal
- every report's status recorded after the heal

Planted bugs in `decide`, `desired` and `stale` each fail it. The server
tests drive `gantry/watch` against a real store and a local remote, with
GitHub replaced by a fake that can lose posts.

### Running only the tests an edit reaches

A manifest may declare `suites` (`go` or `gleam`, a root, and the fields the
units share). Preparation expands each suite a target reaches into one action
per Go package with a `_test.go` file or per Gleam test module with a
`pub fn …_test`, whose `inputs` are exactly the files its imports reach. The
action cache then does the selection: a unit with unchanged files keeps its
key and reuses its proof, with no base revision to choose, so a merge-queue
candidate is handled like a PR head. The planners are pure Gleam in
`gantry_core` and read import syntax from the tree, so the controller runs
no repository code. A planner that cannot attribute a file widens its suite
to one action, `<suite>._all`. `gantry affected TARGET BASE [HEAD]` explains,
from a checkout, what would run and why. A build may ask for
`"cache": "cold"` to run every unit, for a scheduled full gate.
Input archives are now remembered by the Git ID each input names, so an
unchanged unit costs a lookup, not a `git archive`.

Measured on Loom, with a manifest of 36 suites (34 Gleam packages and 2 Go
modules) added to each of its last 40 first-parent commits (`eef6f778` to
`a8826245`): 1,163 to 1,188 units per commit, and `gantry affected` between
consecutive commits ran in 5.9 to 8.0 s each. Across the 40 commits 16,227 of
46,954 unit runs would happen (34.6%); the median commit reruns 47% of its
units, 9 commits rerun none, and 6 rerun under 25%. Most large counts come
from edits to widely imported client modules and to `web_view/priv`, which
every unit that reaches `web_view` stages. The first version took over six
minutes per comparison; the causes and fixes are in commit `1ea9d89`. A
review of the branch then found two ways a suite could select nothing
without saying so (a repository's `export-ignore` hiding its tests from the
planner, and Gleam modules holding only EUnit generators) and two smaller
bugs; `7b88782` fixes all four, each with a test that fails without it.

Run live with the real toolchains: one controller and one Docker worker
from the installed release, an image with OTP 29, Gleam 1.19 and Go 1.24, and
a repository holding a copy of Gantry's own `packages/core` (16 Gleam test
units) and a three-package Go module. The first run passed all 19 units in
53 s. After an edit to one Go package that another imports and to
`gantry_core/chunks.gleam`, the second run ran 4 units (`go.a`, `go.b`,
`core.chunks_test`, `core.queue_churn_dst_test`) and reused 15, in 27 s,
exactly the set `gantry affected` named beforehand. `go test` needed
`GOTMPDIR` in the workspace, since the worker mounts `/tmp` without execute
permission ([integrating](integrating.md#run-only-the-tests-an-edit-reaches)).

### Making sparse runs fast (the second half of this pass)

After the suites landed, six gaps against Bazel, Ninja, and Dagger were
closed on the same branch, each with its own commit and measurement:

| Gap | What changed | Measured |
| --- | --- | --- |
| Per-action overhead | An action without outputs gets a `--tmpfs` workspace and no collector or volume, and cleanup removes both containers in one call | 20 output-free actions under a cold build: 18 s before, twice; 9 and 10 s after |
| No shared build output | `caches` on an action or suite mounts a per-slot volume at `/cache/<name>`, granted per repository by `caches = true` | Three Go units: 11 s with empty caches, 3 s warm. Gleam gains only on dependencies, because it trusts mtimes |
| Over-inclusion | A Gleam unit stages a touched package's Erlang or JavaScript source only when a reached module has an external of that kind, and `priv` only when something mentions it | Loom, same 40 commits: unit runs 34.6% to 27.5%, median commit 47% to 30% |
| Retention | A reuse renews its proof in `queue` and `layout`, so retention drops the least recently used | `sweep 1 1000 128`: 802 reuses replayed, 0 layout mismatches, 0 safety violations |
| Failure feedback | A run offers last run's failures and their prerequisites first | Unit tests in `schedule_test` and `hints_test` |
| Critical path | Then the longest remaining path, from durations the controller records per action | Same tests; not measured on a fleet |

Pipelines can be written in typed Gleam with `gantry_pipeline`, which
renders `gantry.yaml`, and the controller reads `gantry.yaml` or
`gantry.json` ([ADR 005](adr/005-pipelines-are-gleam-that-renders-yaml.md)).
REAPI compatibility is filed as an issue, not built.

### What this series changed

It re-measured the controller with retention in place and found the
whole-snapshot store could not hold 10 actions per second at 300 runs. It then
replaced the snapshot with an indexed layout ([ADR 001
addendum](adr/001-khepri-owns-queue-decisions.md#addendum--2026-11-24--the-indexed-layout)).
The core decides each operation against the few keys it reads
(`gantry_core/layout`), the unchanged transitions in `queue` run on only the
runs it selected, and the store commits the resulting plan in one Khepri
transaction that compares every key the decision relied on. The churn
simulation replays each committed operation on a reference store and counts a
difference as a safety violation, and a rival-claim check requires that two
claims issuing leases cannot both commit. A review of the layout found a claim
that could hold one worker to two leases, a claim order the simulation could
not reach, and a refusal read from a lagging replica. Each is fixed with a
test that fails without it. An earlier release's data directory opens under the
new one.

### What the previous edition got wrong

It said the retention fix bounded the snapshot and that the offered-rate sweep
needed only a re-measure. At 300 runs the store with retention fell to 2 to 11
actions per second in every cell, because retention runs once a minute and
keeps 200 runs and 1,000 proofs, and a snapshot costs about 0.95 KiB per run. It
said the 10 to 15 actions per second cells kept pace, which held only while the
snapshot was small (about 100 runs). It counted nine `make e2e` checks without
saying the ninth needs `GANTRY_RELEASE_BIN` pointing at the installed
launchers, and it did not say the result-proxy fixture needs Node.js on the
`PATH`. The host had Node.js only under another session's directory. Those
requirements are now under [how to verify](#how-to-verify). It listed the
indexed layout as designed and unbuilt, and it was built here.

The edition of 2026-11-26 (#25) said Loom's lanes were not yet on Loom's
GitHub; they are proposed there as
[Roasbeef/loom#1408](https://github.com/Roasbeef/loom/pull/1408). It gave
1,107 s as the makespan and the longest lane, about 7 minutes, as the floor.
A shared `prepare` action has since cut the slot time from 2,079 s to
1,478 s, and the floor is now `prepare` followed by `client-3`, about
7.5 minutes. It did not say that a fleet run is not CI: nothing starts one
when a PR changes, and nothing reports its result to GitHub.

Not re-checked in this pass, and carried as historical: the Loom pilot numbers
(318 and 319 tests, the landed commit `676951e`), the CLI latency comparison
(about 230 to 340 ms against 7 to 24 ms for the old Bash CLI), and the
hand-checked interrupt behaviour of `gantry local start`.

## What to do next

Start with [adopting Gantry for Loom](#adopting-gantry-for-loom): it is the
first real user, and every gap it names is concrete. The numbered slices
after it are ordered by what the measurements in this series say binds
first.

### Adopting Gantry for Loom

Loom's Linux check lanes run on the fleet with the same outcomes as its
GitHub Actions jobs, and faster. Using that as Loom's CI still needs the
items below. The first is a Gantry slice; the rest are Loom changes or fleet
operations. Each row says whose it is and what done looks like.

| # | Gap | Whose | Done when |
| --- | --- | --- | --- |
| 1 | **Pilot Gantry as CI.** The poller and commit statuses of [#26](https://github.com/Roasbeef/gantry/issues/26) are built ([above](#gantry-as-a-repositorys-ci)) and not yet run against GitHub. Add `[repository.ci]` with `trigger = "ready"` and `branches = ["main"]` to `fleet/loom`, give `GH_TOKEN` the scopes in item 2 plus `issues: read`, and watch one PR | Gantry and fleet | A push to a Loom PR shows `gantry/check` within one poll interval and ends with the run's result, and a leader killed before the post still ends with the right status |
| 2 | **The fleet reads a local mirror.** `fleet/loom` in `controller.toml` has `local_remote = …/loom.git`, filled by hand. Point it at GitHub (`name = "Roasbeef/loom"`, no `local_remote`) and give the controller a fine-grained `GH_TOKEN` with `contents: read`, `pull_requests: read`, `issues: read` and `statuses: write` | Fleet | A run admits a Loom PR head fetched from GitHub through the mirror |
| 3 | **`eval` does not compile on Loom's main.** The `check` target stops scheduling at the first failure, so every run skips the client lanes, and the Actions `gate` fails for the same reason | Loom | `scripts/check.sh eval` exits 0 on Loom's main |
| 4 | **Land the lanes.** [Roasbeef/loom#1408](https://github.com/Roasbeef/loom/pull/1408) adds `gantry.json`, `scripts/gantry_lane.sh` and `docs/gantry.md` | Loom | Merged |
| 5 | **Lockfile changes break the image.** The action image carries an offline Hex and Go cache and a warm build, so a PR that adds a dependency fails, and a stale warm build only costs time. Rebuild and push the image when a lockfile changes on main, and pin the new digest in `controller.toml` | Loom and fleet | A dependency bump on main produces a new image digest without a hand step; until then, a documented rebuild command |
| 6 | **Two slots.** The worker host has about 10 GiB free and a client lane peaks near 5 GiB, so two PRs at once queue, and one PR's full set takes about 12.5 minutes rather than the 7.5-minute floor | Fleet | Six or more `loom` slots on a host with the memory, then a measured full `check` run within 1.15 times its floor (slice 6's exit) |
| 7 | **Fleet hosts are hand-set.** On the worker host `docker0` is missing, the root egress rules that keep the `cgroupfs` daemon off the network do not persist across reboot, and `docker-loom` runs without a unit file | Fleet | A reboot of the worker host brings the slots back with the same isolation, checked by `make e2e`'s sandbox checks |
| 8 | **Known lane failures.** One per client shard when last listed: a remote evolution test, `tui_e2e` as uid 65534, and a deadline flake. They match Actions, so they do not block the switch, but a required check needs them green or skipped by Loom | Loom | Each client shard passes on the fleet three times running |
| 9 | **What stays on Actions.** macOS, `deps`, `jail`, `e2e`, `e2e-client-bootstrap`, `deliverables`, `soak`, the stock compiler and release jobs have no actions. Moving `jail` needs a pool whose sandbox lets Loom's self-tests run; macOS needs a macOS worker | Loom | Branch protection requires `gantry/check` plus the remaining Actions jobs, and the Linux check jobs are gone from `ci.yml` |
| 10 | **Landing on a protected branch is not piloted.** Needed only if Loom also uses Gantry's merge queue rather than GitHub's merge button | Gantry | The pilot in [integrating](integrating.md#check-a-live-deployment) on a disposable protected repository |

Items 1 to 4 are the switch; 5 to 7 make it survive a week of real PRs; 8
to 10 can follow. Once the lanes run as CI, suites are the next lever: move a lane's test
command into a suite, set `keep_proofs` to 5,000, and schedule a nightly
cold run. On Loom's last 40 commits that would have run about a third of the
unit runs ([measurement](#running-only-the-tests-an-edit-reaches)). The
lane images need Gleam's warm build per package, as today. The fleet throwaway refs (`climb`, `calib`, `probe-stale`
in `~/gantry-fleet/loom.git`) can go once item 2 lands.

### Ordered slices

The slices below are ordered by what the measurements in this series say
binds first. Each names its measured payoff, its exit, and the property that
must not regress. The numbers come from the depth run recorded in
[controller load](controller-load.md) and the Loom lane probes described in
the third slice.

1. **Find what ended three samples with `ResponseTimeout`.** Three of about 40
   one-voter samples at 100 and 150 actions per second ended with the
   benchmark's 60 s timeout on `POST /v1/runs`, and the controller logged
   nothing. 26 consecutive samples at the same settings passed. The suspects are
   the Git mirror lock in admission (`gantry/git.gleam`), the node-local lock
   in `gantry_khepri_ffi:gated/2`, and the benchmark's own connection pool.
   **Exit:** a cause, shown by a sample that fails on purpose or by a trace of
   the stuck request, and a fix or a documented bound. **Guard:** the
   100-per-second exit in [controller load](controller-load.md#the-indexed-layout-9f273c1)
   keeps its p99 under one second. **Cut:** no new subsystem.
2. **Raise the three-voter ceiling.** Three voters on one four-vCPU host hold
   75 actions per second and miss 100, with the voters at about 240% of 400%
   CPU. Profile it with Pickglass ([controller load](controller-load.md#profiling-with-pickglass-commit-b2ff8cb-for-pickglass))
   to see whether the cost is the replicated transaction function, the three
   copies of every index write, or the counters that two nodes contend on
   (about 190 retries per 3,000 runs). The target is 100 actions per second on
   a host with a core per voter, so measure there too. **Exit:** the measured
   split, and either 100 actions per second on three voters or a rule for the
   host size that gets it. **Guard:** the same simulations and mutation checks.
   **Cut:** no custom Ra state machine unless the split says Khepri's
   transaction is the cost.
3. **Let a trusted repository ask for a wider sandbox.** Real Loom lanes run
   on the 32-core worker host under the worker's exact flags: `static` and `mid` pass; the
   `fast`, `conformance`, and `client` lanes fail, mostly because Loom's own
   `bwrap` jail cannot create namespaces under Docker's defaults, plus
   tests that write outside `/work`. Loom's jail and self-test lanes cannot pass
   at all. The 2026-11-25 measurements ([below](#where-the-loom-failures-come-from))
   name what the jail needs: Docker's default seccomp and AppArmor profiles
   and its masked `/proc` paths block it even in a plain `docker run` as
   root, so no single flag of Gantry's causes it, and with those three
   unconfined it still wants a delegated cgroup v2.
   Write the design note first: what a repository may request (user
   namespaces, a seccomp profile, a delegated cgroup, or a microVM), who
   approves it in `controller.toml`, and how an untrusted repository keeps the
   current flags. **Exit:** the note is accepted, then the Loom `fast` and
   `client` lanes pass under the approved profile. **Guard:** an action in a
   repository without the profile still runs with `--cap-drop=ALL` and no
   network. **Cut:** no change to untrusted defaults.
   **Status (2026-11-25):** built on branch `sandbox-profiles`, not deployed.
   The [note](design-notes/sandbox-profiles.md) records a host experiment:
   `userns` needs a narrowed seccomp profile, `systempaths=unconfined`, and
   `apparmor=unconfined`, and was taken with all three. A `userns` pool waits
   for a host with no strict slots. Under it Loom's client shards drop from
   130 and 129 failures to 16, 15, and 4, and `fast` passes every Gleam shard,
   so the exit is not yet met. What remains is mostly writes to `/var/tmp`
   under the read-only root and a jail that wants a delegated cgroup; the
   note lists each cause.
   **Status (2026-11-26):** met. `sandbox-profiles` merged, every action got
   a private `/var/tmp` (#20), and a `userns` attempt now gets its own cgroup
   inside the worker user's delegated subtree (#22), capped one level deep
   with the slot's memory, swap, pids and CPU limits. That needs root once per
   host (CPU delegation to user managers, and a second Docker daemon on the
   `cgroupfs` driver with its networking off; see the runbook in
   [running](running.md)). On the `loom` slots the 16 `project_template_test`
   cases and 4 evolution tests that wanted the cgroup pass, and the action's
   own writes to its limits are refused.
4. **Stage Git metadata when an action needs it.** *Built, 2026-11-25
   ([design](design-notes/git-metadata-and-chunked-inputs.md)); the stated exit
   is not met, and the diagnosis was wrong.* An action may declare
   `"git": "shallow"` and receives a shallow `.git` for its commit, counted in
   its key only when declared. `make e2e` on Linux checks the staged repository
   under the worker's flags, and Git inside the worker's container reports a
   clean, shallow checkout. **Exit, as measured:** Loom's `client` shards 1 and
   2 with the metadata staged still fail 130 and 129 tests, and "repository
   metadata query failed" still appears 65 and 40 times (105 in all, the same
   count as without a `.git`). Those errors come from Git that Loom's client
   runs inside its own `loom-exec` jail against repositories the tests
   build, so the workspace `.git` never reaches them; they disappear once the
   jail can start (slice 3). The metadata does matter elsewhere: one `eval`
   test in the `conformance` lane needs the workspace to be a Git repository,
   and it passes with `"git": "shallow"` and fails without it. **Guard:** met,
   with the key tests in `git_test.gleam` and `chunks_test.gleam`.
5. **Move inputs larger than one blob.** *Built, 2026-11-25.* Input archives over
   64 MiB are stored as chunks of at most 32 MiB plus a manifest, up to
   512 MiB, and the worker checks every chunk's length and digest and the
   reassembled digest. **Exit, as measured:** a scratch controller and two
   scratch slots on the worker host staged Loom's 87.5 MiB tree as chunks. The
   `static` lane passed (`make fmt-check && make lint && make doc-check`). The
   `conformance` lane staged and ran, then exited 1. The staging is complete:
   the three chunks and the whole archive match the manifest's digests, and
   the unpacked tree is identical to `git archive` of the commit. The
   failures are the jail of slice 3 and two `eval` tests that need a
   `build/codemode-seed` directory the lane never builds. **Guard:** met, with an unmodified blob
   suite plus `inputs_test.gleam` for each violation and a `queue_churn_dst`
   fault for a refused input. Open: `lease_slack` still assumes one 64 MiB
   transfer, so a 512 MiB input on a slow link can outlast it, and an older
   controller or worker ignores the new task fields, so upgrade all of them
   before a manifest declares `git` or a large input.
6. **Write Loom's `gantry.json` and run it across hosts.** Loom's ten most
   recent green CI runs give 114 minutes of Linux lane work with a 20-minute
   critical path, and no lane is more than 14% of the work, so the action
   graph is not what limits speed. Six to eight four-CPU slots reach the
   floor. Cut the manifest along the CI lanes, then run it with the
   controller on its own host and slots on the 32-core worker host. **Exit:** makespan
   within 1.15 times max(critical path, total work divided by slots).
   **Guard:** the same pass and fail per lane as Loom's CI at that commit.
   Depends on slices 3 to 5.
   **Status (2026-11-26):** Loom's ten lanes run on the fleet's two `loom`
   slots from Loom branch `gantry/lanes` (not yet on Loom's GitHub). A
   measured climb took the full set's makespan from 2,828 s to 1,107 s with
   every lane's outcome unchanged: parallel test modules, a warm build cache
   baked into the action image, and preparation that reuses the image's
   builds. Remaining failures are one per client shard (a newly exposed
   remote evolution test, `tui_e2e` as uid 65534, a deadline flake) and
   `eval`, which does not compile on Loom's main. The exit is not met for lack
   of slots: the worker host has about 10 GiB free beside its other services
   and a client lane peaks near 5 GiB, so two slots are its limit. With
   enough slots the floor is the longest lane, about 7 minutes. Gantry's own
   overhead is 2 to 7 s per action with the worker's blob cache (#21).
   Staged sources all carry the 2000-01-01 mtime, so a warm cache must touch
   the tree after extracting ([running](running.md#start-a-worker)).
   **Status (2026-11-27):** a `prepare` action now builds the server shipment
   and code-mode seed once and hands them to six lanes as two tarballs of
   about 47 MiB together, unpacked with fresh mtimes so Loom's staleness
   checks hold. Measured per lane at Loom `eb3d61ffc`: slot time fell from
   2,079 s to 1,478 s (client lanes about 120 s faster each, `conformance`
   175 to 44 s, `eval` 150 to 13 s), with every lane's outcome unchanged. A
   whole `check` run was not timed, because it stops at `eval`'s compile
   error; laid out on two slots the estimate is about 750 s. Pushed as
   [Roasbeef/loom#1408](https://github.com/Roasbeef/loom/pull/1408). What
   remains of the exit is slots, item 6 of
   [adopting Gantry for Loom](#adopting-gantry-for-loom).
7. **Deploy the first fleet.** The gateway and one controller on
   a four-vCPU controller host, worker slots on the 32-core worker host, and
   the laptop's Docker as an optional worker. **Exit:** a Loom group lands through the gateway. Add a second
   and third voter for failover only when there are three machines that stay
   up. **Status (2026-11-24):** the gateway, controller and four slots are up
   at 10fd0ef. The gateway is `tailscale serve` on
   the controller host's tailnet HTTPS name, in front of `gantryd` on loopback
   (systemd unit `gantryd`, files in `~/gantry-fleet`). The worker host runs the
   slots `worker-01` to `-04` as user units `gantry-worker@NN`, each with
   4 CPUs and 3 GiB, in pool `linux`. The fan-out fixture `fleet/fanout`
   (eight 20-second shards and a collector) passed in 66 s through the
   gateway, with four containers running at once in each of two waves; the
   floor is about 40 s, and each wave added about 7 s for collector start,
   cleanup and the poll gap. The worker host's `/etc/resolv.conf` bypasses
   MagicDNS, so the slots resolve the gateway through `ERL_INETRC`
   (`~/gantry-fleet/inetrc`) until that host's DNS uses Tailscale.
   **Status (2026-11-25):** the laptop joined pool `linux` as `laptop-01`
   and `-02`. They run the macOS release natively against Docker Desktop, as
   launchd agents `dev.gantry.worker.NN` with files in `~/gantry-laptop`. The
   laptop is arm64 and the rest of the pool is amd64, so `fleet/fanout` now
   pins the amd64 manifest digest rather than the multi-platform index, and
   Docker Desktop emulates it. Every worker then produces the same output
   under one cache key. With six slots, a fresh `fleet/fanout` run passed in
   46 s, and the laptop ran five of its nine actions. The first try failed:
   Docker printed a platform warning ahead of the container ID, and the
   worker retried each attempt about once a second until the ID was read
   from the last line of the output. The Loom group is still open. The fleet's
   controller still runs the single-snapshot release. Upgrading it follows
   [the upgrade steps](operations.md#upgrade-from-the-single-snapshot-release)
   and was not done here, because that service is live.
8. **Schedule beyond first-fit.** Today each slot polls and takes the oldest
   ready action in its pool, one action per slot. Add fairness across
   repositories, then one worker process with several slots and CPU and
   memory accounting instead of one process per slot. **Exit:** with two
   repositories admitted at once, both make progress within one dispatch
   round. **Guard:** one lease per slot, in the model and the simulations.
9. **Smaller follow-ups found in review.**
   - Bind a worker credential to its pool as well as its ID.
   - Done on `worker-drain`: an attempt interrupted after `docker start`
     is reported `Interrupted`, lapses at once, and is reassigned, and a
     worker drains on SIGTERM up to `GANTRY_WORKER_DRAIN`
     ([drain a worker](operations.md#drain-a-worker)). A live restart of a
     `loom` slot mid-action drained, released the attempt, and the controller
     reassigned it, but systemd killed the worker during the release because
     its stop timeout equalled the 60 s drain. The worker host's unit now has
     `TimeoutStopSec=120s`, and the laptop's launchd agents `ExitTimeOut` 120
     (#23). Not yet rehearsed: a real `make update` of a live fleet.
   - Roll a future format change out in two steps, a release that reads both
     formats and then one that writes the new one, so voters can be upgraded
     one at a time. The format now has a name (`indexed-v1`) that a release
     checks at boot, and an unknown name refuses to start
     ([operations](operations.md#upgrade-across-a-queue-format-change)).
   - Keep a multi-platform image out of a mixed-architecture pool. The
     recipe holds the image digest but no platform, so an index digest run
     on arm64 and amd64 slots stores two different outputs under one key.
     Either refuse an index digest at admission when the pool spans
     architectures, or put the worker's platform in the recipe. The fleet
     avoids it today by pinning a platform manifest.
   - Back off a slot that fails the same attempt before `docker start`. A
     bad container ID retried about once a second with no limit.
   - Let `scripts/release.sh` run on macOS. It needs GNU `install -D` and
     `flock`; the laptop build used coreutils and a no-op `flock`.
   - Scale Git's 120 s deadline for a first mirror fetch.
   - Give the churn simulation an oracle that tells a wrongly rejected result
     from a poison action. Both now end as an expired run.
   - Pilot protected-branch rules on a disposable repository
     ([integrating](integrating.md#check-a-live-deployment)).
   - Collect unreferenced blobs and bundles.
10. **Finish the dashboard.** Set `GANTRY_VIEW_TOKEN` and `host` labels on
    the live fleet and watch a Loom group through `/ui`, with the user's
    go-ahead. Then the open items in the
    [design note](design-notes/dashboard.md#open): durable step times in the
    queue image to replace the per-controller lease history (a format
    change, so after snapshot versioning and the indexed layout), presence
    and history gathered across voters, and a push stream. **Exit:** an operator names
    a stuck run's cause from the board alone. **Guard:** `/v1/fleet` stays
    read-only and the view token cannot admit work.


### Where the Loom failures come from

Measured 2026-11-25 on the 32-core worker host, outside Gantry: `docker run`
of `gantry-loom-actions:9aa1383` with the archives Gantry stages (the
reassembled 87.5 MiB source, plus the shallow `.git` where noted) and the
lane's own command. The Gantry flags are those of a slot with 4 CPUs,
8 GiB, a 6000 MiB workspace and 1024 MiB `/tmp`: `--network=none`,
`--cap-drop=ALL`, `--read-only`, `--user=65534:65534`, `no-new-privileges`,
`--pids-limit=4096`. Each variant changes one thing. Counts repeated exactly
across runs, down to the failing test names, apart from the one flake noted.

| `client` shard 1/3 | Runs | Failed | Metadata errors |
|---|---|---|---|
| Gantry flags, `.git` staged | 3 | 130, 130, 130 | 65 |
| Gantry flags, no `.git` | 2 | 131, 130 | 65 |
| Plain `docker run` (root, network, writable, only CPU and memory limits) | 3 | 129, 129, 129 | 65 |
| No `--pids-limit` | 2 | 130, 130 | 65 |
| Writable root filesystem | 2 | 130, 130 | 65 |
| 16000 MiB workspace and 8192 MiB `/tmp` | 2 | 130, 130 | 65 |
| Root user (root-owned workspace) | 2 | 129, 129 | 65 |
| Network | 2 | 130, 130 | 65 |
| seccomp and AppArmor unconfined | 2 | 129, 129 | 65 |
| seccomp, AppArmor and `/proc` paths unconfined | 3 | 16, 16, 16 | 0 |

| `conformance` lane (`conformance eval`) | Runs | Failed | Passed |
|---|---|---|---|
| Gantry flags | 2 | 3, 3 | 113 |
| Plain `docker run` | 2 | 3, 3 | 113 |
| seccomp and AppArmor unconfined | 1 | 3 | 113 |
| seccomp, AppArmor and `/proc` unconfined | 2 | 3, 3 | 250 |
| The same, with `.git` staged | 2 | 2, 2 | 251 |

What each row names:

- **The jail.** `bwrap` fails with "No permissions to create new namespace"
  under the default seccomp profile, with "Failed to make / slave" once
  seccomp is unconfined, and with "Can't mount proc" once AppArmor is too. It
  starts only with `seccomp=unconfined`, `apparmor=unconfined` and
  `systempaths=unconfined` together, and then it works under
  `--cap-drop=ALL`, uid 65534 and no network. That one change removes 114
  `client` failures and all 65 metadata errors, and lets `conformance` pass
  and `eval` run. It is the sandbox profile of slice 3, not a Gantry defect.
- **The cgroup.** Of the 16 `client` failures left, 14 are
  `project_template_test`, where Loom refuses to run Git "without full
  enforcement" because `/sys/fs/cgroup` is read-only and not delegated. That
  is the delegated cgroup of slice 3.
- **A missing build step.** One `client` test and two `eval` tests need
  `build/codemode-seed`, which `make e2e-evolution` makes and the lane
  command does not run. That belongs in Loom's lane command.
- **The user.** `tui_e2e_test`'s real-terminal test fails ("the TUI never
  attached") in every variant that runs as uid 65534 and passes as root;
  this is the one-test difference between the Gantry and plain rows. Not yet
  traced inside Loom's test.
- **A flake.** `delegate_host_test`'s idle-sweep test failed once in five
  runs with a shell syntax error over a list of PIDs, inside Loom's own test
  script.

No row changes with the pids limit, the read-only root, the tmpfs sizes or
the network, and none points at staging or the `.git` metadata.
## Rulings already made

Each of these is settled. Re-open one only with new evidence, and record the
reopening where the ruling lives.

**Test selection is the action cache.** A suite expands into one action per
test unit with exact inputs, planned on the controller from the tree by
pure Gleam, and the cache key decides what runs. No diff against a base, no
planner action in the sandbox, and no checked-in generated manifest
([ADR 004](adr/004-suites-select-tests-through-the-cache.md)).

**Khepri owns queue decisions.** The queue is an indexed Khepri layout, one
key per run, and a decision commits as one transaction that compares what it
read. The layout met its exit on one voter, so a custom Ra state machine stays
out unless a measurement of the three-voter ceiling says Khepri's transaction
is the cost ([ADR 001](adr/001-khepri-owns-queue-decisions.md)).

**One owner for request rules.** `gantry_core/request` decodes and checks every
build and submit request for both the controller and the CLI, and unknown keys
are rejected. Manifest actions keep the lenient decoder
([ADR 002](adr/002-one-owner-for-request-rules.md)).

**Gantry runs its own Docker worker.** Loom's executor is not used until an
interop proof exists ([ADR 003](adr/003-gantry-docker-worker.md)).

**A lapsed lease is reassigned automatically.** After the deadline the action
returns to `pending` with one more attempt, and the third lapse fails the run.
A worker that reports an attempt `Interrupted` (a restart or Docker fault
after `docker start`, or a drain past its deadline) lapses the lease the same
way at once, so a restart costs an attempt, not the run, and an action may
run twice. There is no operator retire step. The rule lives in the module
comment of `gantry_core/queue.gleam` and in the model. It has no ADR yet.

**A group is prepared when its lane frees.** Admission pins the heads and
builds nothing, so a later group never builds on a stale base. Same homes as
the previous ruling, and no ADR yet.

**Workers authenticate individually.** The controller holds a SHA-256 per
worker, and the shared worker token is rejected at load. See
`gantry/config.gleam`. No ADR yet.

**The Gleam benchmark replaced the Node driver.** `scripts/bench-controller.mjs`
is gone, and `packages/server/dev/gantry/bench.gleam` is the benchmark.

## Deliberately open

None of these is unfinished work somebody forgot.

- **Scheduling hints are per voter and in memory.** A restart or another
  voter orders a run by the manifest until results arrive. Persisting them
  would put a write on every finish.
- **Cache volumes are not bounded.** An operator removes them by label.
- **Gleam caches cannot keep the package's own build.** Gleam trusts an
  mtime that is not newer, and staged files share one fixed mtime.
- **Planners for other build systems.** A planner action in the sandbox
  (Bazel query, `go list` with build tags) needs an expand transition in the
  queue and is not built. `go.work` is ignored.

- **Three voters on one four-vCPU host hold 75 actions per second, not 100.**
  A measured limit, not a design target
  ([measurements](controller-load.md#the-indexed-layout-9f273c1)). The likely
  bottleneck is CPU: three BEAM VMs, the load driver, and Git share four vCPUs
  (the voters used about 240% of 400%), every transaction is applied on all
  three, and the counters that two nodes write conflict about 190 times per
  3,000 runs. Slice 2 measures the split.
- **Ordering across overlapping operations.** A claim reads the ready index
  and then the runs, so a run that becomes ready in between can be passed over
  by one claim. Safety does not depend on it, and the oldest-first order is
  exact when operations do not overlap
  ([ADR 001](adr/001-khepri-owns-queue-decisions.md#addendum--2026-11-24--the-indexed-layout)).
- **Per-pool ready cursor.** A claim lists its pool's `ready` entries and
  retention lists `done`, so each grows with the backlog. The entries are
  tens of bytes, and a head cursor replaces the listing if a backlog shows it.
- **The lock processes are not supervised.** `gantry_khepri_ffi` starts three
  mutex processes with `spawn` and registers them. They release on a crash and
  have not died in testing, and a Weft supervisor would own their lifecycle.
- **Cancellation, workspace overlays, event cursors, resource reservations,
  quotas, and priority.** Described as targets in the
  [design pages](architecture/build-and-submit.md#what-is-built), unbuilt.
- **A webhook receiver.** The CI slice ([#26](https://github.com/Roasbeef/gantry/issues/26))
  polls, because the gateway is reachable only on the tailnet and a 30 s
  poll is small against a 7-minute run. A receiver can feed the same
  admission path later if latency matters.
- **A cancel route for a stuck landing.** Today the lane frees when the target
  branch moves ([operations](operations.md#a-landing-is-stuck)). Undesigned.
- **Blob and bundle collection.** Unbuilt. `blob_dir` grows with every run.
- **Restoring a voter from backup, and replacing a lost voter.** Unbuilt and
  unrehearsed ([operations](operations.md#back-up-and-restore-the-voter-data)).
- **Fleet commands beyond `init --local` and `worker setup`.** Unbuilt
  ([fleet bootstrap](design-notes/fleet-bootstrap.md#whats-built-and-whats-not)).
- **Placement beyond first-fit.** No fairness across repositories, no
  load-awareness, no advertised capacity
  ([how work is spread](scheduling.md)). Unbuilt.

## How to verify

```sh
make check                                      # format, build, tests on BEAM and JavaScript, Loom lint
make model-check TLA2TOOLS=/absolute/path/to/tla2tools.jar
GANTRY_RELEASE_BIN=$HOME/.local/bin make e2e   # Linux, Docker, Node.js, three voters, a bare Git remote
scripts/queue-dst.sh sweep 1 1000 128           # seeded simulation, 1,000 seeds
```

Capture each command's exit status directly, and report the cases it ran.
The unit gate does not need Docker. The live gate does, and it uses `jq`,
`curl`, and Node.js (the result-proxy fixture `drop-result-reply.mjs`) as test
tooling. `GANTRY_RELEASE_BIN` names the directory of the installed launchers,
and without it the ninth check, the packaged skill and onboarding, does not run
and `make e2e` still exits 0 with eight.

**`make check` also checks the dashboard bundle.** `packages/server/priv/ui/dashboard.mjs`
embeds compiled core modules, so a change under `packages/core/src` needs
`make dashboard` before `make check` passes.

**The Loom lint is part of `make check`.** Several commits in this series
exist only to satisfy its case-stanza and flow-spine rules, so run
`make lint` before committing Gleam changes.

**The agent skill and the CLI's copy are the same file.**
`packages/server/priv/skill/SKILL.md` is a symlink to `skills/gantry/SKILL.md`,
and `make e2e` compares the CLI's output with the file. Edit the target and
leave the link alone.

**The docs cite code by line.** The [tour](guide/tour.md) names a file and a
line for each step. Move code and the citation goes stale, so reread the
tour when a function it names changes.

**A pids limit of 128 breaks BEAM builds on many-core hosts.** The worker now
defaults to 4096 and reads `GANTRY_WORKER_PIDS`. A BEAM action on a large host
may still want `ERL_FLAGS` set to fewer schedulers.

There is no `docs/execution.md` yet. [AGENTS.md](../AGENTS.md) carries the rules
for slices, and the [queue verification guide](queue-verification.md) covers
the simulations.
