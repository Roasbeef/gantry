//// Expand a manifest's suites into one action per test unit.
////
//// A suite names a language, a root, and the fields its units share. The
//// language's planner (`gantry_core/go_suite`, `gantry_core/gleam_suite`)
//// reads the revision's tree and returns units, each with the exact paths
//// it needs. Each unit becomes an ordinary action, so the action cache,
//// keyed by those paths' bytes, is what skips a unit whose inputs did not
//// change. Nothing here compares two revisions.
////
//// ## Flow
////
//// The controller decodes the manifest (`graph.parse`), asks which suites
//// the target reaches (`graph.target_suites`), lists the revision's files,
//// and reads the files any suite `wants`. `context` reads what the
//// planners share once, and `expand` then plans each suite
//// and turns each unit into an action with `unit_action`, or the whole
//// suite into one action with `widen`. `graph.select` substitutes each
//// suite's actions wherever the manifest names the suite.
////
//// A unit's action is named `<suite>.<unit>`. Its argv is the suite's with
//// `{unit}` replaced by the unit's argument: `./pkg/a` for a Go package and
//// the module name for a Gleam test module. A widened suite is one action,
//// `<suite>._all`, over its whole root. There `{unit}` is `./...` for Go,
//// and an argument that is exactly `{unit}` is dropped for Gleam.
////
//// ## Invariants
////
//// Every unit's inputs contain the suite's shared inputs. Expansion is a
//// pure function of the suite and the tree, so a retry of the same revision
//// rebuilds the same actions and the same recipes.

import gantry_core/gleam_suite
import gantry_core/go_suite
import gantry_core/graph.{type Action, type Suite, Action}
import gantry_core/tree.{type Tree}
import gleam/dict
import gleam/list
import gleam/result
import gleam/string

/// The name of a widened suite's single action, after the suite's name.
pub const widened_unit = "_all"

/// Whether any of the given suites' planners need a file's contents.
///
/// ## Examples
///
/// ```gleam
/// // suite.wants(suites, "pkg/a/a.go")
/// ```
pub fn wants(suites: List(Suite), path: String) -> Bool {
  list.any(suites, fn(s) {
    case s.language {
      graph.Go -> go_suite.wants(path)
      graph.Gleam -> gleam_suite.wants(path)
    }
  })
}

/// The revision's tree and what planners read from it once for every
/// suite.
pub opaque type Context {
  Context(tree: Tree, gleam: gleam_suite.Index)
}

/// Prepare a tree for planning the given suites. Gleam sources are indexed
/// once, and only when some suite is a Gleam suite.
///
/// ## Examples
///
/// ```gleam
/// // suite.context(suites, tree)
/// ```
pub fn context(suites: List(Suite), tree: Tree) -> Context {
  // Only a Gleam suite needs the sources indexed.
  let gleam = case list.any(suites, fn(s) { s.language == graph.Gleam }) {
    True -> gleam_suite.index(tree)
    False -> gleam_suite.index(tree.new([], dict.new()))
  }

  Context(tree, gleam)
}

/// What expanding one suite produced: its actions, and the widening reason
/// when the planner fell back to one action.
pub type Expansion {
  Expansion(actions: List(Action), widened: Result(String, Nil))
}

/// Plan a suite against a tree and build its actions.
///
/// ## Examples
///
/// ```gleam
/// // suite.expand(go_suite_entry, suite.context(suites, tree))
/// ```
pub fn expand(suite: Suite, context: Context) -> Result(Expansion, String) {
  // Each language has its own planner.
  use plan <- result.try(case suite.language {
    graph.Go -> go_suite.plan(context.tree, suite.root)
    graph.Gleam -> gleam_suite.plan(context.tree, context.gleam, suite.root)
  })

  // A widened plan has no units to build.
  let built = case plan {
    tree.Units(units) -> Ok(list.map(units, unit_action(suite, _)))
    tree.Widened(_) -> Error(Nil)
  }

  // A plan whose names collide, or whose actions do not validate, widens.
  case built, plan {
    Ok(actions), _ -> {
      let names = list.map(actions, fn(a) { a.name })

      // The planner guarantees each unit's paths, so only the names it built
      // are checked here.
      let valid =
        list.unique(names) == names
        && list.all(names, fn(name) {
          graph.valid_path(name) && !string.contains(name, "/")
        })

      // A plan whose names collide or cannot be staged widens.
      case valid {
        True -> Ok(Expansion(actions, Error(Nil)))
        False -> Ok(widen(suite, "unit names collide or cannot be staged"))
      }
    }
    Error(Nil), tree.Widened(reason) -> Ok(widen(suite, reason))
    Error(Nil), tree.Units(_) -> Ok(widen(suite, "planner produced no units"))
  }
}

/// The single action of a suite the planner could not split.
fn widen(suite: Suite, reason: String) -> Expansion {
  let template = suite.template

  // Go names every package, and Gleam drops a bare unit argument.
  let argv = case suite.language {
    graph.Go -> list.map(template.argv, string.replace(_, "{unit}", "./..."))
    graph.Gleam ->
      template.argv
      |> list.filter(fn(arg) { arg != "{unit}" })
      |> list.map(string.replace(_, "{unit}", ""))
  }

  let action =
    Action(
      ..template,
      name: suite.name <> "." <> widened_unit,
      argv: argv,
      inputs: tree.minimal([suite.root, ..template.inputs]),
    )
  Expansion([action], Ok(reason))
}

/// One unit's action. A planner returns a unit's inputs already sorted and
/// minimal, so only a suite's shared inputs need merging in.
fn unit_action(suite: Suite, unit: tree.Unit) -> Action {
  let template = suite.template

  // The argument names the unit to its tool.
  let argument = case suite.language {
    graph.Go -> go_suite.argument(unit.id)
    graph.Gleam -> string.replace(unit.id, ".", "/")
  }

  Action(
    ..template,
    name: suite.name <> "." <> unit.id,
    argv: list.map(template.argv, string.replace(_, "{unit}", argument)),
    inputs: case template.inputs {
      [] -> unit.inputs
      shared -> tree.minimal(list.append(unit.inputs, shared))
    },
  )
}
