// A constructor of a type defined once per target is read as the definition
// built on the targets of the body reading it: a positional construction, an
// imported constructor, a factory or update template, and a field `check`'s
// site. In a package naming no target, a definition's own `@target` selects the
// layout; an ungated body keeps the default target's.

import gleam/list
import gleam/string
import graded
import support

const ffi =
  "@external(erlang, \"m\", \"shout\")
@external(javascript, \"m\", \"shout\")
pub fn shout() -> Nil
"

// The two definitions of `Box`, the Erlang one first or second, with `run`
// first on Erlang or on JavaScript.
fn boxes(erlang_first: Bool, run_first_on_erlang: Bool) -> String {
  let box = fn(target, run_first) {
    "@target("
    <> target
    <> ")\npub type Box {\n  "
    <> case run_first {
      True -> "Box(run: fn() -> Nil, idle: fn() -> Nil)\n}\n\n"
      False -> "Box(idle: fn() -> Nil, run: fn() -> Nil)\n}\n\n"
    }
  }
  let erlang = box("erlang", run_first_on_erlang)
  let javascript = box("javascript", !run_first_on_erlang)
  case erlang_first {
    True -> erlang <> javascript
    False -> javascript <> erlang
  }
  <> "fn quiet() -> Nil {\n  Nil\n}\n\n"
}

// `probe.main`'s inferred line and every violation `check` reports, for a
// package `probe` holding `sources` beside a foreign `shout` that prints.
fn layout(
  name: String,
  both_targets: Bool,
  spec: String,
  sources: List(#(String, String)),
) -> #(List(String), List(String)) {
  let directory =
    support.write_fixture("/tmp/graded_layout_" <> name, [
      #("gleam.toml", case both_targets {
        True -> support.dual_target_toml("probe")
        False -> "name = \"probe\"\n"
      }),
      #("probe.graded", "assume probe/ffi.shout : [Stdout]\n" <> spec),
      #("src/probe/ffi.gleam", ffi),
      ..sources
    ])
  let assert Ok(lines) = graded.inferred_lines(directory)
  let assert Ok(reports) = graded.run(directory)
  support.cleanup(directory)
  #(
    list.filter(lines, string.starts_with(_, "effects probe.main ")),
    list.flat_map(reports, fn(report) { report.violations }),
  )
}

const main_check = "check probe.main : []\n"

pub fn a_positional_construction_reads_its_bodys_target_layout_test() {
  use #(erlang_first, run_first_on_erlang) <- list.each([
    #(True, True),
    #(False, True),
    #(True, False),
    #(False, False),
  ])
  // On JavaScript `shout` lands in `run` either way.
  let arguments = case run_first_on_erlang {
    True -> "quiet, ffi.shout"
    False -> "ffi.shout, quiet"
  }
  let source =
    "import probe/ffi\n\n"
    <> boxes(erlang_first, run_first_on_erlang)
    <> "@target(javascript)\npub fn main() -> Nil {\n  let box = Box("
    <> arguments
    <> ")\n  box.run()\n}\n"
  let #(lines, violations) =
    layout("gated", False, main_check, [#("src/probe.gleam", source)])
  assert lines == ["effects probe.main : [Stdout]"]
  assert list.length(violations) == 1
}

pub fn an_ungated_body_reads_the_default_targets_layout_test() {
  let source =
    "import probe/ffi\n\n"
    <> boxes(True, True)
    <> "pub fn main() -> Nil {\n  let box = Box(quiet, ffi.shout)\n  box.run()\n}\n"
  assert layout("ungated", False, main_check, [#("src/probe.gleam", source)])
    == #(["effects probe.main : []"], [])
  let assert #(["effects probe.main : [Stdout]"], [violation]) =
    layout("ungated_both", True, main_check, [#("src/probe.gleam", source)])
  assert string.contains(violation, "shout")
  assert string.ends_with(violation, "(on javascript)")
}

pub fn an_imported_constructor_reads_its_definitions_layout_test() {
  let main = fn(import_, constructor) {
    "import probe/ffi\n"
    <> import_
    <> "\n\nfn quiet() -> Nil {\n  Nil\n}\n\n@target(javascript)\npub fn main() -> Nil {\n  let box = "
    <> constructor
    <> "(quiet, ffi.shout)\n  box.run()\n}\n"
  }
  let model = boxes(True, True)
  use #(name, files) <- list.each([
    #("qualified", [
      #("src/probe/model.gleam", model),
      #("src/probe.gleam", main("import probe/model", "model.Box")),
    ]),
    #("dependency", [
      #("build/packages/dep/src/dep.gleam", model),
      #("src/probe.gleam", main("import dep", "dep.Box")),
    ]),
  ])
  let #(lines, _violations) = layout("imported_" <> name, False, "", files)
  assert lines == ["effects probe.main : [Stdout]"]
}

pub fn factory_and_update_templates_read_their_definitions_layout_test() {
  let templates =
    "@target(javascript)\npub fn make(a: fn() -> Nil, b: fn() -> Nil) -> Box {\n  Box(a, b)\n}\n\n"
    <> "@target(javascript)\npub fn with_run(box: Box, run: fn() -> Nil) -> Box {\n  Box(..box, run:)\n}\n\n"
  use body <- list.each([
    "let box = make(quiet, ffi.shout)\n  box.run()",
    "let box = with_run(Box(ffi.shout, quiet), quiet)\n  box.idle()",
  ])
  let source =
    "import probe/ffi\n\n"
    <> boxes(True, True)
    <> templates
    <> "@target(javascript)\npub fn main() -> Nil {\n  "
    <> body
    <> "\n}\n"
  let #(lines, _violations) =
    layout("templates", False, "", [#("src/probe.gleam", source)])
  assert lines == ["effects probe.main : [Stdout]"]
}

pub fn a_field_check_weighs_a_site_at_its_own_targets_arity_test() {
  let erlang = "@target(erlang)\npub type Box {\n  Box(run: fn() -> Nil)\n}\n\n"
  let javascript =
    "@target(javascript)\npub type Box {\n  Box(run: fn(Int) -> Nil)\n}\n\n"
  use definitions <- list.each([erlang <> javascript, javascript <> erlang])
  let source =
    "import probe/ffi\n\n"
    <> definitions
    <> "@target(javascript)\npub fn make() -> Box {\n  Box(run: fn(_) { ffi.shout() })\n}\n"
  let assert #(_, [violation]) =
    layout("arity", False, "check probe.Box.run : fn(x) -> []\n", [
      #("src/probe.gleam", source),
    ])
  assert string.contains(violation, "make wires probe.Box.run with effects")
}
