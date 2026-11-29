# Pipelines are Gleam that renders the YAML build file

**Status** · Accepted · 2026-11-29

A build is declared in a file at the repository root that the controller
reads from the trusted base or the pinned revision. Until now that file was
`gantry.json`, written by hand. This record states how a repository writes
its build as typed code instead, and what the controller reads.

## Decision

A repository may write its pipeline in Gleam against `gantry_pipeline`, a
pure builder package (`packages/pipeline`, module `gantry/pipeline`). A
program builds steps with `action` and `suite`, refines them with `inputs`,
`outputs`, `needs`, `after`, `timeout`, `caches`, and `git_history`, names
targets with `target`, and prints `render`'s output to `gantry.yaml`. The
file is committed.

The controller reads `gantry.yaml` or `gantry.json`, never both
(`gantry/manifest`). YAML is converted node by node into the JSON the core
already decodes, refusing anything the schema cannot hold: a non-string
key, a repeated key, a fraction, or more than one document. The core keeps
one decoder and one set of rules.

The pipeline runs in the repository's own tooling, on a developer's machine
or as an ordinary action, never on the controller. A pipeline can include a
step that renders it again in the sandbox and compares the output with the
committed file, so a stale file fails the target.

## Why

**Types catch what a hand-written file cannot.** An edge takes the step it
points at, so an edge to a missing step is an unbound variable, and a cycle
cannot be written. Fields are typed, so a misspelling fails to compile,
where the manifest decoder ignores unknown keys. What Gleam cannot check,
`render` checks with the controller's own `graph.parse` and
`graph.validate_action`, so a rendered file is one the controller accepts.

**The controller still runs no repository code.** Evaluating the pipeline
on the controller, even vetted and in a separate BEAM node as Loom's code
mode does, would put the Gleam compiler and an untrusted program on the
controller, and termination and memory are not bounded by vetting. Loom
treats vetting as one layer and adds a jail; the honest version of that on
Gantry is a worker sandbox, which needs a queue transition that expands a
run after a planner action. Rendering in the repository keeps planning a
pure function of the committed file and the tree, so recipes and retried
admissions do not depend on a compiler version on the controller.

**YAML for the generated file, because people read it.** Reviewers see the
generated file's diff, which shows exactly what the controller will act on.
`render` writes simple words plain and quotes everything else with JSON
escapes, so no value turns into a boolean or a number on the way back, and
a test checks the round trip for words such as `no`, `on`, and `1.10`.

## Consequences

- A repository with a pipeline commits a generated file, and its freshness
  step needs the Gleam toolchain and `gantry_pipeline` in its action image.
- `gantry.json` keeps working, and a repository may write `gantry.yaml` by
  hand too. Either way the controller decodes the same schema.
- The YAML parser is Erlang's `yamerl`, called through a small bridge
  (`gantry/internal/ffi_yaml`) in the server only. The `yay` wrapper was
  tried first, and its application file lists `yamerl` twice, which
  `rebar3 release` refuses. Anchors and aliases are refused, since a
  generated file never has one and `yamerl` can resolve an alias to the
  wrong node. The portable core is unchanged, and the dashboard bundle does
  not grow.

## Alternatives considered

- **Evaluate the pipeline in an isolated BEAM on the controller.** Rejected
  for the reasons above.
- **Evaluate it in the worker sandbox as a planner action.** Deferred: it
  needs an expand transition in the queue, with model and simulation work,
  and is the route for build systems whose graph only their own tools can
  compute.
- **YAML without a typed pipeline.** A second syntax with no types. It is
  accepted as input, but the typed pipeline is the supported way to write
  one.
