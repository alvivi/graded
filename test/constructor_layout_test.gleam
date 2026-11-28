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

// `probe`'s main module: `source` beside the import of the foreign `shout`.
fn probe(source: String) -> List(#(String, String)) {
  [#("src/probe.gleam", "import probe/ffi\n\n" <> source)]
}

// A four-cell order matrix: either definition written first, `run` first on
// either target. The cells whose JavaScript layout a single layout read chose
// already read `[Stdout]` before, and are controls.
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
    boxes(erlang_first, run_first_on_erlang)
    <> "@target(javascript)\npub fn main() -> Nil {\n  let box = Box("
    <> arguments
    <> ")\n  box.run()\n}\n"
  let #(lines, violations) = layout("gated", False, main_check, probe(source))
  assert lines == ["effects probe.main : [Stdout]"]
  assert list.length(violations) == 1
}

pub fn an_ungated_body_reads_the_default_targets_layout_test() {
  let source =
    boxes(True, True)
    <> "pub fn main() -> Nil {\n  let box = Box(quiet, ffi.shout)\n  box.run()\n}\n"
  assert layout("ungated", False, main_check, probe(source))
    == #(["effects probe.main : []"], [])
  let assert #(["effects probe.main : [Stdout]"], [violation]) =
    layout("ungated_both", True, main_check, probe(source))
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

pub fn a_field_check_weighs_a_site_at_its_own_targets_arity_test() {
  let erlang = "@target(erlang)\npub type Box {\n  Box(run: fn() -> Nil)\n}\n\n"
  let javascript =
    "@target(javascript)\npub type Box {\n  Box(run: fn(Int) -> Nil)\n}\n\n"
  // The same arities through a local alias defined once per target.
  let aliased =
    "@target(erlang)\npub type Run =\n  fn() -> Nil\n\n@target(javascript)\npub type Run =\n  fn(Int) -> Nil\n\n"
    <> string.replace(erlang <> javascript, "fn() -> Nil)\n}", "Run)\n}")
    |> string.replace("fn(Int) -> Nil)\n}", "Run)\n}")
  use definitions <- list.each([
    erlang <> javascript,
    javascript <> erlang,
    aliased,
  ])
  let source =
    definitions
    <> "@target(javascript)\npub fn make() -> Box {\n  Box(run: fn(_) { ffi.shout() })\n}\n"
  let assert #(_, [violation]) =
    layout("arity", False, "check probe.Box.run : fn(x) -> []\n", probe(source))
  assert string.contains(violation, "make wires probe.Box.run with effects")
}

pub fn an_ungated_template_wires_a_call_on_its_callers_targets_test() {
  let templates =
    "pub fn make(a: fn() -> Nil, b: fn() -> Nil) -> M.Box {\n  M.Box(a, b)\n}\n\npub fn with_run(box: M.Box, run: fn() -> Nil) -> M.Box {\n  M.Box(..box, run:)\n}\n\n"
  let flags = [True, False]
  // A JavaScript-gated main, an ungated one, an ungated one in a package
  // naming both targets, and a gated main calling templates gated with it,
  // each with the templates in the same module or an installed dependency.
  use #(gated, both_targets, gated_templates) <- list.each([
    #(True, False, False),
    #(False, False, False),
    #(False, True, False),
    #(True, False, True),
  ])
  use erlang_first <- list.each(flags)
  use dependency <- list.each(flags)
  use factory <- list.each(flags)
  let main = case factory {
    True ->
      "pub fn main() -> Nil {\n  let box = B.make(quiet, ffi.shout)\n  box.run()\n}\n"
    False ->
      "pub fn main() -> Nil {\n  let box = B.with_run(M.Box(ffi.shout, quiet), quiet)\n  box.idle()\n}\n"
  }
  let main = case gated {
    True -> "@target(javascript)\n" <> main
    False -> main
  }
  let templates = case gated_templates {
    True -> string.replace(templates, "pub fn", "@target(javascript)\npub fn")
    False -> templates
  }
  let #(spec, files) = case dependency {
    True -> #(
      "assume dep/build.make(a: [a], b: [b]) : [] where runs : []\nassume dep/build.with_run(box: [x], run: [r]) : [] where runs : []\n",
      [
        #("build/packages/dep/src/dep/model.gleam", boxes(erlang_first, True)),
        #(
          "build/packages/dep/src/dep/build.gleam",
          "import dep/model\n\n" <> string.replace(templates, "M.", "model."),
        ),
        consumer(
          "import dep/build\nimport dep/model\n",
          string.replace(main, "B.", "build.") |> string.replace("M.", "model."),
        ),
      ],
    )
    False -> #(
      "",
      probe(
        boxes(erlang_first, True)
        <> string.replace(templates <> main, "M.", "")
        |> string.replace("B.", ""),
      ),
    )
  }
  let #(lines, violations) =
    layout("caller_targets", both_targets, main_check <> spec, files)
  let #(answer, violated) = case gated || both_targets {
    True -> #("[Stdout]", 1)
    False -> #("[]", 0)
  }
  assert lines == ["effects probe.main : " <> answer]
  assert list.length(violations) == violated
}

// `probe`'s main module: `source` after `imports`, the foreign `shout`'s
// module and a `quiet` function.
fn consumer(imports: String, source: String) -> #(String, String) {
  let quiet = "fn quiet() -> Nil {\n  Nil\n}\n\n"
  #("src/probe.gleam", imports <> "import probe/ffi\n\n" <> quiet <> source)
}

pub fn a_field_check_on_a_type_no_target_builds_keeps_its_warning_test() {
  let handler =
    "@target(erlang)\npub type Handler =\n  Int\n\n@target(javascript)\npub type Handler =\n  fn() -> Nil\n\n"
  use #(field, prefix, warned) <- list.each([
    #(
      "fn() -> Nil",
      "",
      "names a callable field nothing in this package constructs",
    ),
    #("Handler", handler, "names a field no variant makes callable"),
  ])
  let directory =
    support.write_fixture("/tmp/graded_layout_excluded", [
      #("gleam.toml", "name = \"probe\"\ntarget = \"erlang\"\n"),
      #("probe.graded", "check probe.BrowserBox.run : []\n"),
      #(
        "src/probe.gleam",
        prefix
          <> "@target(javascript)\npub type BrowserBox {\n  BrowserBox(run: "
          <> field
          <> ")\n}\n\npub fn main() -> Nil {\n  Nil\n}\n",
      ),
    ])
  let assert Ok(reports) = graded.run(directory)
  support.cleanup(directory)
  let assert [warning] = list.flat_map(reports, fn(report) { report.warnings })
  assert string.contains(warning, "check probe.BrowserBox.run " <> warned)
}

pub fn a_constructor_another_module_defines_on_one_target_is_not_wired_test() {
  let dep =
    "@target(erlang)\nimport dep/model.{type Box, Box}\n\n@target(javascript)\npub type Box {\n  Box(run: fn() -> Nil, idle: fn() -> Nil)\n}\n\npub fn make(a: fn() -> Nil, b: fn() -> Nil) -> Box {\n  Box(a, b)\n}\n"
  let #(_, violations) =
    layout(
      "owned_on_one_target",
      False,
      main_check <> "assume dep.make(a: [a], b: [b]) : [] where runs : []\n",
      [
        #(
          "build/packages/dep/src/dep/model.gleam",
          "pub type Box {\n  Box(idle: fn() -> Nil, run: fn() -> Nil)\n}\n",
        ),
        #("build/packages/dep/src/dep.gleam", dep),
        consumer(
          "import dep\n",
          "pub fn main() -> Nil {\n  let box = dep.make(quiet, ffi.shout)\n  box.run()\n}\n",
        ),
      ],
    )
  assert violations != []
}

fn has(violations: List(String), text: String) -> Bool {
  list.any(violations, string.contains(_, text))
}

// Every field `check` site in `probe`'s modules, `a_source` in `probe/a` and
// `main` in `probe`, with `model`'s single `Box` beside them.
fn field_sites(name: String, spec: String, a_source: String, main: String) {
  layout(name, False, spec, [
    #("src/probe/model.gleam", "pub type Box {\n  Box(run: fn() -> Nil)\n}\n"),
    #("src/probe/a.gleam", "import probe/ffi\n\n" <> a_source),
    consumer("import probe/a\n", main),
  ]).1
}

// A field `check` weighs a site on every target its body is built on, and
// decides that on what the site reads there, the value it wires aside. Each
// site is reported once: `make_loud`'s on JavaScript, the labelled factory's
// JavaScript call, its Erlang copy no call reaches, the uncalled `pair`, and
// each of the three sites alone.
pub fn a_field_check_weighs_a_site_on_every_target_its_body_is_built_on_test() {
  use erlang_first <- list.each([True, False])
  let source =
    boxes(erlang_first, True)
    <> "pub fn make_loud() -> Box {\n  Box(quiet, ffi.shout)\n}\n\npub fn labelled(f: fn() -> Nil) -> Box {\n  Box(run: f, idle: quiet)\n}\n\npub fn pair(a: fn() -> Nil, b: fn() -> Nil) -> Box {\n  Box(a, b)\n}\n\npub fn sites() -> #(Box, Box, Box) {\n  #(Box(ffi.shout, quiet), Box(quiet, ffi.shout), Box(quiet, ffi.shout))\n}\n"
  let main =
    "@target(javascript)\npub fn main() -> Nil {\n  let _ = a.labelled(ffi.shout)\n  a.make_loud().run()\n}\n"
  let spec = "check probe/a.Box.run : []\n" <> main_check
  let found = field_sites("every_target", spec, source, main)
  let count = fn(text) { list.count(found, string.contains(_, text)) }
  let kinds = ["make_loud wires", "main calls field `run`", "main wires"]
  let kinds = list.append(kinds, ["at labelled", "at pair", "sites wires"])
  assert list.map(kinds, count) == [1, 1, 1, 1, 1, 3]
  // One `Box`, and a value two imports bind once per target; and in `probe/e`,
  // two definitions of `Box` with one layout. Neither splits, as on the base.
  let source =
    "@target(erlang)\nimport probe/e as selected\n\n@target(javascript)\nimport probe/j as selected\n\npub type Box {\n  Box(run: fn() -> Nil)\n}\n\npub fn main() -> Nil {\n  let b = Box(selected.chosen)\n  b.run()\n}\n"
  let foreign =
    "@target(javascript)\n@external(javascript, \"./j.mjs\", \"chosen\")\npub fn chosen() -> Nil\n"
  let same =
    string.replace(
      boxes(erlang_first, True),
      "idle: fn() -> Nil, run",
      "run: fn() -> Nil, idle",
    )
    <> "pub fn make(f: fn() -> Nil) -> Box {\n  Box(run: f, idle: quiet)\n}\n\npub fn bare(f: fn() -> Nil) -> Box {\n  Box(f, quiet)\n}\n\n@target(javascript)\npub fn main() -> Nil {\n  let _ = bare(quiet)\n  make(quiet).run()\n}\n"
  let e = #("src/probe/e.gleam", "pub fn chosen() -> Nil {\n  Nil\n}\n" <> same)
  let files = [e, #("src/probe/j.gleam", foreign), #("src/probe.gleam", source)]
  let spec = "check probe.Box.run : []\ncheck probe/e.Box.run : []\n"
  assert layout("invariant", False, spec, files).1 == []
}

pub fn a_bare_constructor_binds_on_each_target_what_is_built_there_test() {
  let own = "pub type Box {\n  Box(run: fn() -> Nil)\n}\n\n"
  let make = "pub fn make(f: fn() -> Nil) -> Box {\n  Box(f)\n}\n"
  // The target importing `model`'s `Box`, whether `main` keeps to JavaScript,
  // and the type checked.
  use #(importer, other, gated, checked) <- list.each([
    #("erlang", "javascript", False, "model"),
    #("javascript", "erlang", True, "model"),
    #("erlang", "javascript", True, "a"),
  ])
  let source =
    "@target("
    <> importer
    <> ")\nimport probe/model.{type Box, Box}\n\n@target("
    <> other
    <> ")\n"
    <> own
    <> make
  let main = "pub fn main() -> Nil {\n  let _ = a.make(ffi.shout)\n  Nil\n}\n"
  let main = case gated {
    True -> "@target(javascript)\n" <> main
    False -> main
  }
  let spec = "check probe/" <> checked <> ".Box.run : []\n"
  let violations = field_sites("bare_" <> importer, spec, source, main)
  assert violations != []
  assert checked == "model" || has(violations, "main wires probe/a.Box.run")
}

pub fn a_template_names_the_constructor_its_callers_target_builds_test() {
  let selected =
    "@target(erlang)\nimport probe/erl_box as selected\n\n@target(javascript)\nimport probe/js_box as selected\n\nimport probe/ffi\n\nfn quiet() -> Nil {\n  Nil\n}\n\n"
  use #(template, call) <- list.each([
    #(
      "pub fn make(a: fn() -> Nil, b: fn() -> Nil) -> selected.Box {\n  selected.Box(a, b)\n}\n\n",
      "make(quiet, ffi.shout)",
    ),
    #(
      "pub fn with_run(box: selected.Box, run: fn() -> Nil) -> selected.Box {\n  selected.Box(..box, run:)\n}\n\n",
      "with_run(selected.Box(quiet, quiet), ffi.shout)",
    ),
  ])
  let spec =
    "check probe/erl_box.Box.run : []\ncheck probe/js_box.Box.run : []\n"
  let box = fn(fields) { "pub type Box {\n  Box(" <> fields <> ")\n}\n" }
  let main = "@target(javascript)\npub fn main() -> Nil {\n  let box = "
  let #(_, violations) =
    layout("owner", False, spec, [
      #("src/probe/erl_box.gleam", box("run: fn() -> Nil, idle: fn() -> Nil")),
      #("src/probe/js_box.gleam", box("idle: fn() -> Nil, run: fn() -> Nil")),
      #(
        "src/probe.gleam",
        selected <> template <> main <> call <> "\n  box.run()\n}\n",
      ),
    ])
  assert has(violations, "main wires probe/js_box.Box.run")
  assert !has(violations, "main wires probe/erl_box")
  // A dependency's factory whose default wiring routes nothing is read on the
  // target whose wiring routes its parameter.
  let dep =
    "@target(javascript)\npub type Box {\n  Box(run: fn() -> Nil, idle: fn() -> Nil)\n}\n\n@target(erlang)\npub type Box {\n  Box(fn() -> Nil, run: fn() -> Nil)\n}\n\nfn quiet() -> Nil {\n  Nil\n}\n\npub fn make(f: fn() -> Nil) -> Box {\n  Box(f, quiet)\n}\n"
  let spec = "assume dep.make(f: [f]) : [] where runs : []\n"
  let main = main <> "dep.make(ffi.shout)\n  box.run()\n}\n"
  let files = [
    #("build/packages/dep/src/dep.gleam", dep),
    consumer("import dep\n", main),
  ]
  assert layout("empty_default", False, spec, files).0
    == ["effects probe.main : [Stdout]"]
}

pub fn an_alias_over_a_per_target_import_reads_the_runs_own_test() {
  let payload = fn(t) {
    "pub type Payload {\n  Payload(value: " <> t <> ")\n}\n"
  }
  let source =
    "@target(erlang)\nimport probe/erl_payload as selected\n\n@target(javascript)\nimport probe/js_payload as selected\n\nimport probe/ffi\n\npub type Alias =\n  selected.Payload\n\npub type Box {\n  Box(held: Alias)\n}\n\n@target(javascript)\n@external(javascript, \"./probe_ffi.mjs\", \"consume\")\npub fn consume(box: Box) -> Nil\n\n@target(javascript)\npub fn main() -> Nil {\n  consume(Box(selected.Payload(ffi.shout)))\n}\n"
  let #(lines, violations) =
    layout("alias_import", True, "assume probe.consume : []\n" <> main_check, [
      #("src/probe/erl_payload.gleam", payload("Int")),
      #("src/probe/js_payload.gleam", payload("fn() -> Nil")),
      #("src/probe.gleam", source),
    ])
  assert lines == ["effects probe.main : [Stdout]"]
  assert list.length(violations) == 1
}
