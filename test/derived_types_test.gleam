// The types girard records nowhere, derived from what it does record: a
// parameter's from a scheme or a closure's type, a reference's instantiation,
// a pattern's variables from the subject and the constructor registry, and a
// `use` callback's at its slot. Each is cross-checked against the type girard
// recorded where the variable is read.

import girard
import glance
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import graded
import graded/internal/checker
import graded/internal/extract
import graded/internal/typedefs
import graded/internal/typeinfo
import graded/internal/types

const source =
  "pub type Pair(a) { Pair(left: a, right: fn() -> a) }
pub fn apply(f: fn(a) -> b, x: a) -> b { f(x) }
pub fn go() -> Int { apply(fn(n) { n + 1 }, 2) }
pub fn split(p: Pair(Int)) -> #(Int, fn() -> Int) {
  let Pair(right: r, left: l) = p
  #(l, r)
}
pub fn with(callback f: fn(Int) -> Nil, base b: Int) -> Nil { f(b) }
pub fn labelled() -> Nil {
  use n <- with(base: 1)
  echo n
  Nil
}
pub fn pairs(f: fn(#(Int, String)) -> Nil) -> Nil { f(#(1, \"a\")) }
pub fn destructured() -> Nil {
  use #(a, b) <- pairs()
  echo #(b, a)
  Nil
}
pub type Handler = fn() -> Nil
pub type Box { Box(run: Handler) }
pub fn unbox(box: Box) -> Handler {
  let Box(run: f) = box
  f
}
"

const int = types.NamedExpr("gleam", "Int", [])

const string_type = types.NamedExpr("gleam", "String", [])

fn reading(
  text: String,
  targets: List(girard.Target),
) -> typeinfo.ModuleReading {
  let assert Ok(module) = glance.module(text)
  graded.annotate_on_targets([#("app", module)], fn(_) { Error(Nil) }, targets)
  |> typeinfo.reading_for_module("app")
}

// The type girard recorded for the `length` bytes starting `skip` bytes into
// the first occurrence of `marker` in `text`, and the same read.
fn raw_at(
  reading: typeinfo.ModuleReading,
  text: String,
  marker: String,
  skip: Int,
  length: Int,
) -> option.Option(typeinfo.ReadType) {
  let assert Ok(#(before, _)) = string.split_once(text, marker)
  let start = string.byte_size(before) + skip
  typeinfo.read_type_at(reading, start, start + length)
}

fn read_at(
  reading: typeinfo.ModuleReading,
  text: String,
  marker: String,
  skip: Int,
  length: Int,
) -> option.Option(types.TypeExpr) {
  option.map(raw_at(reading, text, marker, skip, length), typedefs.from_girard)
}

fn function(text: String, name: String) -> glance.Function {
  let assert Ok(module) = glance.module(text)
  let assert Ok(definition) =
    list.find(module.functions, fn(def) { def.definition.name == name })
  definition.definition
}

pub fn parameter_types_come_from_the_scheme_and_the_closure_test() {
  let reading = reading(source, [girard.Erlang])
  let location = function(source, "apply").location
  let assert Some(scheme) =
    typeinfo.read_scheme_at(reading, location.start, location.end)
  let scheme = typedefs.from_scheme(scheme)
  let assert Ok(x) = typedefs.parameter_at(scheme, 1)
  let assert Ok(types.FnExpr([argument], _)) = typedefs.parameter_at(scheme, 0)
  assert argument == x
  let assert types.VarExpr(types.SchemeVariable(_), _) = x
  let assert Some(closure) = read_at(reading, source, "fn(n)", 0, 15)
  let assert Ok(n) = typedefs.parameter_at(closure, 0)
  assert typedefs.agreed(n, read_at(reading, source, "{ n + 1", 2, 1))
    == Ok(int)
  // A reference instantiates the scheme at the type recorded there.
  let assert Some(instance) = read_at(reading, source, "apply(fn", 0, 5)
  let assert Ok(bound) = typedefs.instantiation(scheme, instance)
  assert dict.values(bound) == [int, int]
  // A definition's own parameters, generic or not, agree with its body's reads.
  use #(name, position, marker, skip) <- list.each([
    #("apply", 1, "f(x)", 2),
    #("split", 0, "= p\n", 2),
  ])
  let location = function(source, name).location
  let assert Some(own) =
    typeinfo.read_scheme_at(reading, location.start, location.end)
  let assert Ok(parameter) =
    typedefs.parameter_at(typedefs.from_own_scheme(own), position)
  let assert Some(read) = read_at(reading, source, marker, skip, 1)
  assert typedefs.agreed(parameter, Some(read)) == Ok(read)
}

pub fn pattern_variables_take_their_types_from_the_subject_test() {
  let reading = reading(source, [girard.Erlang])
  let assert Ok(module) = glance.module(source)
  let registry = typedefs.from_module("app", module, types.every_target())
  let context =
    extract.build_import_context(module)
    |> extract.with_module_path("app")
    |> extract.with_constructors(typedefs.constructors(registry))
  let resolve = fn(alias, name) {
    extract.resolved_constructor(context, alias, name)
  }
  let assert [glance.Assignment(pattern:, ..), _] =
    function(source, "split").body
  let assert Some(subject) = read_at(reading, source, "= p\n", 2, 1)
  assert typedefs.pattern_types(pattern, subject, resolve, registry)
    == [#("r", types.FnExpr([], int)), #("l", int)]
  assert read_at(reading, source, "#(l, r)", 2, 1) == Some(int)
  assert read_at(reading, source, "#(l, r)", 5, 1)
    == Some(types.FnExpr([], int))
  // A field written through an alias reads as what the alias stands for.
  let assert [glance.Assignment(pattern:, ..), _] =
    function(source, "unbox").body
  let assert Some(subject) = read_at(reading, source, "= box\n", 2, 3)
  let assert [#("f", f)] =
    typedefs.pattern_types(pattern, subject, resolve, registry)
  let assert Some(read) = read_at(reading, source, "box\n  f\n", 6, 1)
  assert typedefs.agreed(f, Some(read))
    == Ok(types.FnExpr([], types.NamedExpr("gleam", "Nil", [])))
}

@external(erlang, "scope_test_ffi", "reductions")
fn reductions() -> Int

pub fn an_alias_chain_is_read_in_bounded_work_test() {
  let chain =
    int.range(1, 11, "pub type A0 =\n  Int\n", fn(chain, n) {
      let tuple = string.join(list.repeat("A" <> int.to_string(n - 1), 4), ", ")
      chain <> "pub type A" <> int.to_string(n) <> " =\n  #(" <> tuple <> ")\n"
    })
  let text = chain <> "pub type Box {\n  Big(A10, A10, A10, A10, x: A10)\n}\n"
  let assert Ok(module) = glance.module(text)
  // A pattern over a field past the expansion bound derives nothing, and
  // expands no field it leaves out or discards.
  let source =
    "fn f(b) {\n  let Big(x: v, ..) = b\n  let Big(_, _, _, _, x: w) = b\n}\n"
  let assert [glance.Assignment(pattern:, ..), discards] =
    function(source, "f").body
  let assert glance.Assignment(pattern: discards, ..) = discards
  let before = reductions()
  let registry = typedefs.from_module("app", module, types.every_target())
  let _ = typedefs.kinds(registry)
  let constructors = typedefs.constructors(registry)
  let resolve = fn(_, name) {
    types.constructor_on(constructors, "app", name, types.every_target())
  }
  let subject = types.NamedExpr("app", "Box", [])
  assert typedefs.pattern_types(pattern, subject, resolve, registry) == []
  assert typedefs.pattern_types(discards, subject, resolve, registry) == []
  assert reductions() - before < 150_000
}

pub fn a_use_callback_takes_the_slot_its_labels_leave_test() {
  let reading = reading(source, [girard.Erlang])
  let assert [glance.Use(function: glance.Call(arguments:, ..), ..), ..] =
    function(source, "labelled").body
  let assert Some(with) = read_at(reading, source, "with(base", 0, 4)
  let labels = [Some("callback"), Some("base")]
  let assert Ok(callback) = typedefs.use_callback_type(with, labels, arguments)
  let assert Ok(n) = typedefs.parameter_at(callback, 0)
  assert typedefs.agreed(n, read_at(reading, source, "echo n", 5, 1)) == Ok(int)
  // A destructuring pattern reads the callback's parameter.
  let assert [glance.Use(patterns: [glance.UsePattern(pattern:, ..)], ..), ..] =
    function(source, "destructured").body
  let assert Some(callee) = read_at(reading, source, "pairs()", 0, 5)
  let assert Ok(callback) = typedefs.use_callback_type(callee, [None], [])
  let assert Ok(tuple) = typedefs.parameter_at(callback, 0)
  assert typedefs.pattern_types(
      pattern,
      tuple,
      fn(_, _) { Error(Nil) },
      typedefs.empty(),
    )
    == [#("a", int), #("b", string_type)]
  assert read_at(reading, source, "#(b, a)", 2, 1) == Some(string_type)
  // Labels that are not one per parameter, a repeated or unknown label, two
  // free slots, or a free slot that is no function place no callback.
  let nil = types.NamedExpr("gleam", "Nil", [])
  let callee = types.FnExpr([types.FnExpr([], nil), int], nil)
  assert typedefs.use_callback_type(callee, [Some("callback")], [])
    == Error(Nil)
  use call <- list.each([
    "with(base: 1, base: 2)", "with(other: 1)", "with()", "with(callback: f)",
  ])
  let assert [glance.Expression(glance.Call(arguments:, ..))] =
    function("fn x() {\n  " <> call <> "\n}\n", "x").body
  assert typedefs.use_callback_type(with, labels, arguments) == Error(Nil)
}

pub fn a_constructor_resolves_through_the_import_its_body_reads_test() {
  let text =
    "@target(erlang)\nimport app/a.{Box}\n@target(javascript)\nimport app/b.{Box}
pub fn f(x) {\n  let Box(run: v) = x\n}\n"
  let assert Ok(main) = glance.module(text)
  let read = fn(path, field) {
    let assert Ok(module) =
      glance.module("pub type Box {\n  Box(run: " <> field <> ")\n}\n")
    typedefs.from_module(path, module, types.every_target())
  }
  let registry =
    typedefs.merge(read("app/a", "Int"), read("app/b", "String"))
    |> typedefs.constructors
  let resolve = fn(target) {
    extract.build_import_context(main)
    |> extract.with_constructors(registry)
    |> extract.imports_on(set.from_list([target]))
    |> extract.resolved_constructor(None, "Box")
  }
  let assert Ok(on_erlang) = resolve("erlang")
  let assert Ok(on_javascript) = resolve("javascript")
  assert #(on_erlang.module, on_javascript.module) == #("app/a", "app/b")
  let assert [glance.Assignment(pattern:, ..)] = function(text, "f").body
  let subject = types.NamedExpr("app/b", "Box", [])
  assert typedefs.pattern_types(
      pattern,
      subject,
      fn(_, _) { Ok(on_javascript) },
      typedefs.empty(),
    )
    == [#("v", string_type)]
  // A qualified pattern names the module even where a local shadows it.
  let text = "import app/a\npub fn g(a) {\n  let a.Box(run: w) = a\n}\n"
  let assert Ok(shadowed) = glance.module(text)
  let context =
    extract.build_import_context(shadowed)
    |> extract.with_constructors(registry)
  let assert [glance.Assignment(pattern:, ..)] = function(text, "g").body
  assert typedefs.pattern_types(
      pattern,
      types.NamedExpr("app/a", "Box", []),
      fn(alias, name) { extract.resolved_constructor(context, alias, name) },
      typedefs.empty(),
    )
    == [#("w", int)]
}

pub fn a_declined_definition_yields_no_derived_type_test() {
  // A valid program glance reads differently from the compiler.
  let text =
    "pub fn tagged(x: String) -> String {\n  echo x as \"a\" <> \"b\"\n}\n"
  let reading = reading(text, [girard.Erlang])
  let location = function(text, "tagged").location
  assert typeinfo.read_scheme_at(reading, location.start, location.end) == None
  assert read_at(reading, text, "x as", 0, 1) == None
}

pub fn one_raw_variable_id_in_two_readings_is_two_variables_test() {
  let text =
    "@target(erlang)\npub fn e(x) {\n  x\n}\n\n@target(javascript)\npub fn j(y) {\n  y\n}\n"
  let reading = reading(text, [girard.Erlang, girard.JavaScript])
  let assert Some(x) = raw_at(reading, text, "{\n  x", 4, 1)
  let assert Some(y) = raw_at(reading, text, "{\n  y", 4, 1)
  assert x.type_ == y.type_
  assert #(x.reading.target, y.reading.target) == #("erlang", "javascript")
  assert typedefs.from_girard(x) != typedefs.from_girard(y)
  // A scheme from the secondary run's hole is that run's, as its body's reads.
  let location = function(text, "j").location
  let assert Some(scheme) =
    typeinfo.read_scheme_at(reading, location.start, location.end)
  assert typedefs.parameter_at(typedefs.from_own_scheme(scheme), 0)
    == Ok(typedefs.from_girard(y))
  // Two modules' readings number their variables alike.
  let text = "pub fn f(x) {\n  x\n}\n"
  let assert Ok(module) = glance.module(text)
  let info =
    graded.annotate_on_targets(
      [#("app/a", module), #("app/b", module)],
      fn(_) { Error(Nil) },
      [girard.Erlang],
    )
  let read = fn(path) {
    raw_at(typeinfo.reading_for_module(info, path), text, "{\n  x", 4, 1)
  }
  let assert #(Some(in_a), Some(in_b)) = #(read("app/a"), read("app/b"))
  assert in_a.type_ == in_b.type_
  assert typedefs.from_girard(in_a) != typedefs.from_girard(in_b)
}

pub fn an_access_reads_a_field_only_where_girard_settles_it_test() {
  let text =
    "pub type Box {\n  Box(map: fn(Int) -> Int)\n}\n\n"
    <> "pub fn settled(list: Box) -> Int {\n  list.map(1)\n}\n\n"
    <> "pub fn late(list) {\n  let run = list.map\n  let _ = Box(..list, map: run)\n  run(1)\n}\n"
  let reading = reading(text, [girard.Erlang])
  let access = fn(name, marker) {
    let assert Ok(#(before, _)) = string.split_once(text, marker)
    let start = string.byte_size(before)
    let span = glance.Span(start, start + 8)
    checker.classify_typed(span, function(text, name), reading.evidence)
  }
  // A settled access names the field, whose registry type agrees with the read.
  assert access("settled", "list.map(1)")
    == types.ProvedFieldCall(#("app", "Box"), "map")
  let assert Ok(module) = glance.module(text)
  let registry =
    typedefs.constructors(typedefs.from_module(
      "app",
      module,
      types.every_target(),
    ))
  let assert [types.Constructor(fields: [field], ..)] =
    types.type_constructors_on(registry, "app", "Box", types.every_target())
  let read = read_at(reading, text, "list.map(1)", 0, 8)
  assert typedefs.agreed(field.type_, read) == Ok(types.FnExpr([int], int))
  // One girard reads only once the receiver's type is fixed settles nothing.
  assert access("late", "list.map\n")
    == types.Undecided(types.ReceiverTypeUnknown)
}
