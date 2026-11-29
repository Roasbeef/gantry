# Integrate a repository

A project supplies a `gantry.json`, or a `gantry.yaml` it may
[generate from Gleam](#write-the-pipeline-in-gleam), at its root. The Gantry operator registers
the repository, required target, worker pool, and digest-pinned worker image
in `controller.toml`, so the image and pool belong to the repository, not to
individual actions. Agents can then build published commits through the API.
A maintainer can submit an ordered group of PRs after the build-only path
works.

## Run an existing check on Gantry

Start with one action that runs the project's existing check command. For a
repository that already runs `make check`, commit this `gantry.json` at the
root of its default branch.

```json
{
  "targets": {"check": ["verify"]},
  "actions": [
    {
      "name": "verify",
      "argv": ["make", "check"],
      "inputs": ["."],
      "outputs": [],
      "timeout": 900
    }
  ]
}
```

The worker image needs `/bin/sh` and `tar` to stage the workspace. It
also needs `make`, the project's toolchain, and any dependencies the
build expects to find. The action runs without network access. The full
tree input works for build systems that discover their own dependencies.
To reuse work across smaller edits, split the check into actions with
declared inputs and outputs. The example shows how a downstream action
receives an upstream file. [Example manifest](examples/gantry.json)

Add the repository to the controller configuration. For GitHub, set
`name` to `owner/repository` and `branch` to the default branch. Set
`target` to `check`, select a worker `pool`, and set `image` to the
pre-pulled image digest. The controller's `GH_TOKEN` needs access to
the registered repository. Deploy the controller and matching workers
using the runbook. [Controller example](examples/controller.toml) · [Runbook](running.md)

A repository whose own tests start a nested sandbox, such as a `bwrap`
jail, cannot create user namespaces under the default flags. The operator
can approve the wider `userns` profile with `sandbox = "userns"` on the
repository's entry, in a pool that serves only that profile. Nothing in
`gantry.json` or a request can ask for it. The profile keeps the network
off, the root read-only, and the user unprivileged, and it relaxes seccomp,
AppArmor, and Docker's masked paths for the action.
[Sandbox profiles](design-notes/sandbox-profiles.md)

GitHub submissions target the default branch by default. To use another
branch, set `branch` to that exact ref name and
`github_target = "registered"` in the controller's repository entry.
Use the same setting on every voter. Gantry checks the PR base and
pinned head and applies GitHub's merge policy to that configured branch.

From the project checkout, run a commit that the registered remote can fetch.
Set `GANTRY_TOKEN` to the build credential before calling the CLI.

```sh
GANTRY_CLI=/path/to/gantry/scripts/gantry
export GANTRY_URL=https://gantry.example
repo=owner/project
revision=$(git rev-parse HEAD)
run_id="pilot-$(date +%s)"

"$GANTRY_CLI" plan "$run_id" "$repo" "$revision" check
"$GANTRY_CLI" run "$run_id" "$repo" "$revision" check
"$GANTRY_CLI" watch "$run_id"
```

The plan shows the selected action closure. Status includes each action's
phase and the digests of its declared outputs and retained log. Use
`gantry blob <sha256>` to fetch the bytes. Keep the same run ID and inputs
when retrying an admission after a lost response. [CLI and API](running.md#use-the-agent-and-submit-api)

## Declare the graph

The manifest has three keys, and the controller decodes nothing else
(`graph.gleam`). A `gantry.yaml` holds the same keys. The file has no version field, and unknown keys in it are
ignored. Misspelled keys therefore do nothing, unlike in an API request,
which rejects them.

| Key | Meaning |
| --- | --- |
| `actions` | A list of actions, described below |
| `suites` | Optional. Test suites that expand into one action per test unit, described [below](#run-only-the-tests-an-edit-reaches) |
| `targets` | An object from a target name to the list of actions and suites that must pass |

A target selects its listed actions and everything they reach through `deps`
and `after`. The compiler rejects an empty target, an unknown action name, a
duplicate name, a cycle, and two actions whose outputs overlap.

| Action field | Default | Meaning |
| --- | --- | --- |
| `name` | required | One path component, unique in the manifest |
| `argv` | required | The command and arguments, executed directly with `exec "$@"` after the archives are extracted, so there is no shell expansion |
| `inputs` | `["."]` | Repository paths staged into `/work`, or `"."` for the whole tree. `[]` stages only upstream outputs |
| `outputs` | `[]` | Regular files the action must leave under `/work`. A passing action publishes exactly these |
| `deps` | `[]` | Actions whose output files are staged here and become part of this action's cache key |
| `after` | `[]` | Actions that must pass first, with no files passed and no effect on the key |
| `timeout` | 300 | Wall seconds, 1 to 3600 |
| `git` | `"none"` | `"shallow"` stages a `.git` for the action's commit, with its parents cut off, and adds that commit to the action's cache key. Without it the action sees no `.git` and its key does not depend on the commit |

Paths are at most 240 bytes with components of letters, digits, `-`, `.`, and
`_`, and none may be `.`, `..`, or `.git`. A source tree may be larger than one
blob (up to 512 MiB); Gantry stores it in verified chunks. Everything else a project might
want to say per action (the image, the pool, the CPU and memory it needs) is
not in the manifest. Image and pool come from the repository entry, and a
slot's resource limits come from the worker that runs it.

Reuse works at the action. Two actions with the same recipe and the same
upstream output bytes share a proof, even across commits. Narrow `inputs`
and real `deps` edges are what turn an unrelated edit into a cache hit.
How many actions run at once is the width of this graph. See
[how work is spread](scheduling.md).

## Run only the tests an edit reaches

A suite splits a test command into one action per test unit, so an edit
reruns only the units whose files it touched. Each unit's inputs are exactly
the files its build reads, and the action cache does the rest: a unit whose
files did not change keeps its key and reuses its proof, whichever earlier
run made it. Nothing compares two revisions, so a merge-queue candidate is
handled the same way as a PR head. [Design record](adr/004-suites-select-tests-through-the-cache.md)

```json
{
  "actions": [{"name": "vet", "argv": ["go", "vet", "./..."]}],
  "suites": [
    {
      "name": "go",
      "language": "go",
      "argv": ["sh", "-ec", "mkdir -p .gotmp && GOTMPDIR=$PWD/.gotmp HOME=/tmp GOCACHE=/tmp/go-build GOFLAGS=-mod=mod go test -count=1 {unit}"],
      "after": ["vet"],
      "timeout": 600
    },
    {
      "name": "core",
      "language": "gleam",
      "root": "packages/core",
      "argv": ["sh", "-ec", "cd packages/core && gleam test"]
    }
  ],
  "targets": {"check": ["go", "core"]}
}
```

| Suite field | Default | Meaning |
| --- | --- | --- |
| `name` | required | One path component, distinct from every action. Units are named `<name>.<unit>` |
| `language` | required | `go` or `gleam` |
| `root` | `"."` | The directory that holds `go.mod` or `gleam.toml` |
| `argv` | required | The command each unit runs. `{unit}` becomes `./pkg/a` for a Go package and the module name for a Gleam test module |
| `inputs` | `[]` | Paths staged in every unit beside its own, such as a tool's configuration |
| `deps`, `after`, `timeout`, `git`, `caches` | as for an action | Shared by every unit |

A suite has no `outputs`, since every unit would claim the same paths.

### Caches between units

Each unit stages only its own files into a fresh container, so without help
every unit compiles its whole dependency closure. An action or a suite may
name persistent caches with `"caches": ["go"]`, and the worker mounts each
at `/cache/<name>` from a volume it keeps per slot, repository, image, and
name. Point the tool at it, for example `GOCACHE=/cache/go`. A cache is
state outside the cache key, so the operator grants it per repository with
`caches = true` in `controller.toml`, and a repository without the grant
runs with none. On the live setup three Go units took 11 s with empty
caches and 3 s with warm ones.

Use a cache only for a tool whose cache is keyed by content, as Go's is. Gleam
trusts a compiled module whenever its source's mtime is not newer, and
every staged file carries the same fixed mtime, so a cached Gleam `build`
must be refreshed by touching the sources before the build
(`find src test -type f -exec touch {} +`), which recompiles the package
and keeps only its dependencies' compiled output. Remove a cache with
`docker volume rm` and the matching marker under the slot directory's
`caches/`; volumes carry the label `gantry.cache=1`.

### Ordering within a run

A run offers its ready work in an order chosen at admission: every action
that failed last time and everything it waits for first, then the longest
remaining critical path, using the durations this controller last saw. A
regression fails the run as early as the graph allows, and a long chain
starts before short leaves. The hints live in the controller's memory, so
after a restart the manifest's order applies until results arrive. A
target, a `deps` list, or an `after` list that names a suite stands for all
of its units.

What a unit is, and what it stages:

| Language | Unit | Inputs |
| --- | --- | --- |
| `go` | A package directory with a `_test.go` file | `go.mod`, `go.sum`, a root `vendor`, the package's files and its non-package subdirectories (`testdata`, embedded assets), and the non-test files of every module-local package it reaches by import. Its own test files add imports, a dependency's do not |
| `gleam` | A module under `test/` that defines a `pub fn …_test` or a generator `pub fn …_test_` | Every package manifest, `manifest.toml`, the module and the test entry module `test/<name>_test.gleam`, every module they reach by import across path dependencies, and each touched package's foreign files and `priv` |

gleeunit runs every test module it finds in the staged `test` directory, so
staging a Gleam unit's closure is what selects it, and its argv needs no
`{unit}`. Go's `{unit}` names the package to `go test`. The worker mounts `/tmp` without
execute permission, so `go test` needs `GOTMPDIR` in the workspace to run the
test binary it builds, and `HOME` and `GOCACHE` somewhere writable. The
image supplies the toolchain and, with no network, every module a build
fetches, as for any action.

The planners read import syntax themselves, so the controller runs neither
repository code nor a toolchain. They err toward staging more: build
constraints are ignored, and a file they cannot attribute widens the suite to
one action, `<name>._all`, over its whole root, with the reason in the
controller log. Leaving a file out cannot pass silently, because the worker
stages only declared inputs: the unit's build or test fails instead. Two
cases do that by design. A Gleam import must start its line, as `gleam
format` writes it, and a test that reads a file at run time outside its
package needs the path in the suite's `inputs`. A test that skips itself when
such a file is missing, or globs for files and finds none, passes without the
file, so declare those fixtures too. A Gleam suite whose `test` directory has
modules but no test the planner recognises runs whole rather than selecting
nothing.

See what an edit would run, from a checkout and without a controller:

```sh
gantry affected check origin/main HEAD
```

It prints each action with `affected` and a reason: `new`, `redefined`,
`changed` with the paths that moved, or `upstream` when an artifact
dependency is affected.

Size proof retention for the units. A target of `U` units records up to `U`
proofs per commit. Retention drops the proofs no run has reused for longest,
so a stable unit keeps its proof while it is reused, but set `[retention]
keep_proofs` in `controller.toml` to a few times the largest target's unit
count (at most 5000). Schedule a
cold run of the full target, for example nightly on the default branch, with
`"cache": "cold"` in the build request. Every unit then runs, which catches
a result that changes with no input changing, such as a test that depends
on the date or a flaky test that passed once. It stages the same inputs as
any run, so a test that skips itself when a fixture is missing still skips:
put such fixtures in the suite's `inputs`.

```sh
gantry run --json '{"id": "nightly-'"$(date +%F)"'", "repo": "owner/project",
  "revision": "'"$(git rev-parse origin/main)"'", "target": "check", "cache": "cold"}'
```

## Write the pipeline in Gleam

A build file can be generated from typed Gleam with `gantry_pipeline`
([ADR 005](adr/005-pipelines-are-gleam-that-renders-yaml.md)). The controller
reads `gantry.yaml` or `gantry.json` at the root, never both, and the YAML is
what `gantry_pipeline` renders.

```gleam
import gantry/pipeline.{Go}

pub fn main() {
  let build =
    pipeline.action("build", ["make", "build"])
    |> pipeline.inputs(["src", "Makefile"])
    |> pipeline.outputs(["out/app"])
  let unit =
    pipeline.suite("unit", Go, root: ".", run: ["go", "test", "{unit}"])
    |> pipeline.caches(["go"])
    |> pipeline.after(build)
  let fresh =
    pipeline.action("pipeline-fresh", [
      "sh", "-ec",
      "cd pipeline && gleam run -m pipeline > /tmp/gantry.yaml && cmp /tmp/gantry.yaml ../gantry.yaml",
    ])
    |> pipeline.inputs(["pipeline", "gantry.yaml"])
  pipeline.new()
  |> pipeline.target("check", [unit, fresh])
  |> pipeline.print
}
```

Run `gleam run -m pipeline > ../gantry.yaml` from the pipeline package and
commit both. An edge takes the step it points at, so an edge to a missing
step does not compile, and a misspelled field does not either. `render`
checks names and paths with the controller's own rules and reports every
problem. The `pipeline-fresh` step fails the target when the committed file
is stale; its image needs Gleam and the pipeline's dependencies. The
generated file quotes any value YAML could read as anything but a string.
A hand-written `gantry.yaml` is accepted too, without anchors or aliases,
repeated keys, fractions, or a second document.

## Run as the repository's CI

Add a `ci` table to the repository's entry in `controller.toml`, and the
controller polls GitHub, builds the heads the trigger selects with the
repository's `target`, and posts a `gantry/<target>` commit status on each.
Branch protection can then require `gantry/check`.

```toml
[[repository]]
name = "owner/project"
image = "registry.example/ci@sha256:..."

[repository.ci]
trigger = "ready"                   # manual (default), ready, or push
branches = ["main"]                 # every new head is built
poll_seconds = 30                   # 10 to 600
url = "https://gantry.example/ui"   # optional link on each status
```

| Trigger | Builds without being asked |
| --- | --- |
| `manual` | Nothing: only a `/gantry check` comment starts a run |
| `ready` | Every head of a pull request that is not a draft |
| `push` | Every head of every pull request |

A comment whose first line is `/gantry check`, from someone with write
access, builds the pull's current head under any trigger, a draft's or a
fork's included. A fork's head is never built without one, and its status
stays pending with a note saying so. A head nobody asked for shows no
status, so a required check keeps it from merging until it is built.

Agents that push often should open drafts and mark them ready when they
are done, so `ready` builds only finished work. `manual` suits a
repository where every check is a deliberate request.

The controller's `GH_TOKEN` needs `pull_requests: read`, `issues: read`
and `statuses: write` beside `contents: read`. A poll uses three requests
or fewer when nothing changed, one more per watched branch, and one per
new commenter. Polls are spread across controllers by a lease, so one
controller polls each repository at a time.
[ADR 006](adr/006-ci-polls-and-posts-statuses-on-demand.md)

## Submit an ordered group

Use a pilot repository where the configured controller identity can
fast-forward the default branch under its existing rules. Keep the
target protected against rewinds and deletion so recovery can use ancestry
as evidence. Gantry checks that GitHub reports each pinned PR open, ready,
and `CLEAN` before pushing. The branch enforces its rules on the update.

Copy the [manual workflow](examples/github-submit.yml) to
`.github/workflows/gantry-submit.yml` in the project's default branch.
Configure the repository variable `GANTRY_URL` with the controller's
trusted HTTPS endpoint and store `GANTRY_SUBMIT_TOKEN` as a secret. Keep
repository Git credentials on the controller. The submit credential covers
all registered repositories in the deployment's trust domain. Give it to
workflows whose maintainers have that authority. [GitHub workflow example](examples/github-submit.yml)

Use a runner that can reach the controller's HTTPS endpoint. Dispatch the
workflow from the default branch with a JSON list such as `[12,13]` in the
order the heads should be integrated. The same group can be admitted with the CLI.
Set `GANTRY_SUBMIT_TOKEN` in the CLI environment for this path.

```sh
"$GANTRY_CLI" submit pilot-submit-12-13 "$repo" 12 13
"$GANTRY_CLI" watch pilot-submit-12-13
```

The controller compiles the required target from the pinned base's manifest
and runs it on the combined commit. Status `landed` gives the exact tested
commit in `.submission.candidate.commit`. The workflow posts that commit on
each original PR. GitHub can mark the PRs merged when their heads become
reachable from the default branch. A `blocked` result after an external
branch advance calls for a fresh group under a fresh run ID.

If a PR head changes or GitHub policy refuses the push while the target
still equals the pinned base, the group can stay in `landing`. Its
outstanding intent holds the lane, so later groups wait. Include this
case in the pilot when validating operator recovery.
[Runtime architecture](architecture/runtime.md#land-an-ordered-pr-group)

## Check a live deployment

Start with one build-only run, then submit two small PRs in a pilot
repository. Compare the landed SHA with the candidate in the Gantry run
record, check that both pinned heads are ancestors of the landed commit,
and inspect both PR links. The end-to-end harness exercises those Git
invariants with a local bare remote. The live pilot supplies the GitHub
branch policy and PR reconciliation evidence.
[Verification plan](design-notes/depth-signoff.md)

On 2026-11-22 a GitHub Actions runner booted an installed controller and
Docker worker behind a fixture HTTPS endpoint. The default-branch policy
refused the disposable target. With `github_target = "registered"`, the
documented workflow's submission step tested and landed
`0b7c4b298e9a84c332a75958a27751aee0cf07da` on the pilot branch. The job
verified both pinned heads as ancestors, downloaded the verified output,
and replayed the workflow to check that each PR had one comment linking
the final tested commit. GitHub marked both PRs merged. The pilot branch
was unprotected. Rehearse your repository's branch rules and the
controller's write identity as part of deployment. Protected-branch rules are
the one GitHub item still open ([status](architecture/runtime.md#status)).
[Pilot run](https://github.com/Roasbeef/gantry/actions/runs/45058513752) ·
[Pilot PR #6](https://github.com/Roasbeef/gantry/pull/6) ·
[Pilot PR #7](https://github.com/Roasbeef/gantry/pull/7)
