# Suites select tests through the action cache

**Status** · Accepted · 2026-11-29

A repository's tests used to run as one action, such as `go test ./...` or
`gleam test` over the whole tree, so any edit changed that action's key and
every test ran again. This record states how Gantry runs only the tests an
edit can reach, in the merge queue and in a plain build alike.

## Decision

A manifest may declare **suites**. A suite names a language (`go` or
`gleam`), a root, and the fields its units share. When a target reaches a
suite, preparation expands it into one ordinary action per test unit: a Go
package that has a `_test.go` file, or a Gleam test module that defines a
`pub fn …_test` or a generator `pub fn …_test_`. Each unit's `inputs` are exactly the files its build reads:
the unit's own files and those of every module-local package or module it
reaches by import, plus the module manifests.

Nothing compares two revisions. The action cache already keys an action by
the bytes of its inputs, so a unit whose files did not change keeps its key
and reuses its proof. A unit runs again exactly when a file it reads changed,
its definition changed, or an artifact it depends on changed.

The planners are pure Gleam in `gantry_core` (`go_suite`, `gleam_suite`,
`suite`). They read import blocks and module manifests from the revision's
tree. The controller never runs repository code or a toolchain to plan.
`gantry affected TARGET BASE [HEAD]` runs the same planning on a checkout and
explains each verdict without a controller.

Preparation keys each input archive by the Git ID of each input (a blob, or
a tree for a directory) and remembers the stored archive under that key, so
preparing hundreds of units costs one lookup per unchanged unit instead of
one `git archive` each.

A build request may ask for `"cache": "cold"`. Its tasks take a cache scope
of their own, so every unit runs and leaves no proof another run could use.
A scheduled cold run catches a result that changes with no input changing,
such as a date-dependent or flaky test, which the cache would otherwise keep
reusing.

## Why

**The cache key is the right notion of "affected".** Diff-based selection
has to pick a base. In a merge queue the base is a moving branch tip, and a
candidate is an integration commit that no developer ever built. Selection by
key needs no base: a unit is skipped when any earlier passing run had the
same inputs, whichever commit that was. The question "what changed since
when?" disappears.

**Leaving an input out fails loudly.** A worker stages only the declared
inputs, read-only, with no network. A test that reads a file its unit did not
declare finds the file missing and fails. It cannot quietly reuse a proof
made with different contents. Every planner rule therefore errs toward
staging more, and a planner that cannot attribute a file widens the suite to
one action over its whole root and logs why.

**The controller should not run repository code.** Running `go list` or the
Gleam compiler at plan time would need the toolchain on the controller and
would run the PR's code there. Import syntax is small and stable in both
languages, and parsing it in the core keeps planning a pure function of the
tree, portable to JavaScript and testable without Git.

**No new queue transition.** Expansion happens before admission, so the
queue sees ordinary actions. The queue's safety model, the TLA+ model, and
the simulations need no change, since leases, capacity, and submit authority
are untouched.

## Consequences

- A planner can over-include: build constraints are ignored, a Go package's
  non-package subdirectories are staged whole, and a touched Gleam package
  stages all of its foreign files. Over-inclusion costs reuse, never
  correctness.
- A planner can under-include only in ways that fail the unit's first run:
  an import the scanner missed (an indented Gleam import, which `gleam
  format` never writes), or a file a test reads at run time outside its
  package. One kind passes silently: a test that skips itself when a
  fixture is missing, or globs a shared directory outside its package and
  finds nothing. Such fixtures belong in the suite's `inputs`. A cold
  run stages the same inputs, so it does not find a missing file.
- An import the planner misreads as local can only add an input.
- The manifest is still read from the trusted base and the tree from the
  revision under test, as for every other input. A PR can delete its own
  tests either way, so the planner adds no new trust boundary.
- A suite cannot declare `outputs`, since each unit would claim the same
  paths.
- Proof retention needs sizing: a target of `U` units keeps `U` proofs per
  commit. Retention drops the least recently used proof, since a reuse
  renews it, so `[retention] keep_proofs` should be a few times the unit
  count of the largest target.

## Alternatives considered

- **Diff against a base, then map paths to owners** (Loom's `make affected`).
  Needs a base and owner tables, and a wrong table silently skips a test. It
  remains useful as a coarse fallback for suites that cannot be split, and
  `gantry affected` gives the same explanation from the key instead.
- **A planner action in the sandbox that emits the graph.** It could run
  `go list` with the real toolchain, but it needs a new "expand" transition
  in the queue, with model and simulation changes, and it runs PR code to
  decide which of the PR's tests run. Kept as the route for build systems
  whose graph a parser cannot read, such as Bazel.
- **A generated `gantry.json` checked into the repository.** Needs no Gantry
  change, but drifts, and a stale file silently drops new tests unless a
  separate check guards it.
