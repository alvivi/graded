import glance
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set.{type Set}
import gleam/string
import gleeunit/should
import graded/internal/extract
import graded/internal/typedefs
import graded/internal/types.{
  type QualifiedName, Build, CallResult, Choice, FieldParam, FieldPath,
  FieldValue, FunctionRef, Join, Opaque, OtherExpression, ParameterRoot,
  Passthrough, Path, QualifiedName, Untraceable,
}

// Return provenance
//
// `return_provenance` traces a function's return value back to its parameters
// — passthroughs, field paths, rebuilt records, joins over branches — and
// widens to `Opaque` wherever the value can't be traced.

// `target` and the import context it is read against, with the module's
// factories in scope — so a factory call binds like the construction it
// performs rather than as an opaque call result.
fn target_with_factories(
  src: String,
) -> #(glance.Function, extract.ImportContext) {
  let assert Ok(module) = glance.module(src)
  let ctx =
    own_context(module, "")
    |> extract.with_factories(extract.factory_map(
      "app",
      module,
      types.every_target(),
      own_constructors(module, "app"),
    ))
  let assert Ok(func) =
    list.find(module.functions, fn(def) { def.definition.name == "target" })
  #(func.definition, ctx)
}

fn provenance_of(src: String) -> types.ReturnProvenance {
  let #(function, ctx) = target_with_factories(src)
  extract.return_provenance(function, ctx)
}

pub fn provenance_passthrough_test() {
  provenance_of("fn target(o) { o }")
  |> should.equal(Passthrough(0))
}

pub fn provenance_passthrough_second_param_test() {
  provenance_of("fn target(a, b) { b }")
  |> should.equal(Passthrough(1))
}

pub fn provenance_path_test() {
  provenance_of("fn target(config) { config.options }")
  |> should.equal(Path(0, "options"))
}

pub fn provenance_nested_path_test() {
  provenance_of("fn target(config) { config.a.b }")
  |> should.equal(Path(0, "a.b"))
}

pub fn provenance_let_threaded_path_test() {
  provenance_of(
    "fn target(config) {
  let x = config.options
  x
}",
  )
  |> should.equal(Path(0, "options"))
}

pub fn provenance_build_field_path_test() {
  provenance_of(
    "pub type Options {
  Options(resolver: fn() -> Nil)
}
fn target(o) { Options(resolver: o.resolver) }",
  )
  |> should.equal(
    Build(dict.from_list([#("resolver", FieldPath(0, "resolver"))])),
  )
}

pub fn provenance_build_field_param_test() {
  provenance_of(
    "pub type Options {
  Options(resolver: fn() -> Nil)
}
fn target(r) { Options(resolver: r) }",
  )
  |> should.equal(Build(dict.from_list([#("resolver", FieldParam(0))])))
}

pub fn provenance_call_is_opaque_test() {
  provenance_of(
    "fn get(o) { o }
fn target(o) { get(o) }",
  )
  |> should.equal(Opaque)
}

// The provenance walk threads bindings through the body before folding the tail,
// so a parameter reached through a chain of `let`s, a `use` scope, or a
// `let`-bound `case` still resolves rather than widening at the binding.

pub fn provenance_survives_multi_let_test() {
  // A parameter aliased through two `let` hops still folds to a `Passthrough`.
  provenance_of(
    "fn target(config) {
  let a = config
  let b = a
  b
}",
  )
  |> should.equal(Passthrough(0))
}

pub fn provenance_survives_use_binding_test() {
  // A `use` scope threads its bound patterns; the tail parameter beneath it still
  // folds to a `Passthrough`.
  provenance_of(
    "fn with_x(f) { f(1) }
fn target(o) {
  use _x <- with_x()
  o
}",
  )
  |> should.equal(Passthrough(0))
}

pub fn provenance_survives_case_let_test() {
  // A `let` bound to a `case` whose branches all pass the same parameter through
  // folds to a single `Passthrough` (the redundant join collapses).
  provenance_of(
    "fn target(flag, o) {
  let picked = case flag {
    True -> o
    False -> o
  }
  picked
}",
  )
  |> should.equal(Passthrough(1))
}

// Bindings whose value can't be traced back to a parameter widen to `Opaque` at
// the binding rather than resolving to a wrong root — a pipe into a call, a
// closure, and a constructor destructure.

pub fn provenance_pipe_into_call_is_opaque_test() {
  provenance_of(
    "fn getopt(c) { c }
fn target(c) { c |> getopt }",
  )
  |> should.equal(Opaque)
}

pub fn provenance_returned_closure_is_opaque_test() {
  provenance_of("fn target(o) { fn() { o } }")
  |> should.equal(Opaque)
}

pub fn provenance_destructure_binding_is_opaque_test() {
  // A destructured field binds opaquely, so rebuilding from it can't forward the
  // parameter and the whole build widens.
  provenance_of(
    "pub type Options {
  Options(resolver: fn() -> Nil)
}
fn target(o) {
  let Options(resolver: r) = o
  Options(resolver: r)
}",
  )
  |> should.equal(Opaque)
}

pub fn provenance_tail_recursion_is_passthrough_test() {
  // A tail-recursive passthrough: the base branch returns `o` and the recursive
  // branch calls back with `o` at the same position. The fixpoint grounds the
  // recursive branch through the estimate and converges to `Passthrough(1)`,
  // where a naive walk (a call return is opaque) would widen.
  provenance_of(
    "fn target(stop, o) {
  case stop {
    True -> o
    False -> target(True, o)
  }
}",
  )
  |> should.equal(Passthrough(1))
}

pub fn provenance_recursion_returns_either_param_is_join_test() {
  // The recursive branch swaps the two parameters, so the function can return
  // either. The fixpoint converges to a `Join` of both passthroughs — never
  // under-reporting the branch it could take.
  provenance_of(
    "fn target(x, a, b) {
  case x {
    True -> a
    False -> target(x, b, a)
  }
}",
  )
  |> should.equal(Join([Passthrough(1), Passthrough(2)]))
}

pub fn provenance_recursion_rebuild_is_opaque_test() {
  // The recursive branch reconstructs the record rather than passing a parameter
  // through. A `Build` grounded through recursion isn't modelled, so the fixpoint
  // widens the whole function to `Opaque` instead of guessing.
  provenance_of(
    "pub type Options {
  Options(resolver: fn() -> Nil)
}
fn target(stop, o) {
  case stop {
    True -> o
    False -> target(True, Options(resolver: o.resolver))
  }
}",
  )
  |> should.equal(Opaque)
}

pub fn provenance_branch_is_join_test() {
  // A `case` over parameter branches folds to a `Join` of each branch's
  // provenance — here two `Passthrough`s onto parameters `a` and `b`.
  provenance_of(
    "fn target(x, a, b) {
  case x {
    True -> a
    False -> b
  }
}",
  )
  |> should.equal(Join([Passthrough(1), Passthrough(2)]))
}

pub fn provenance_branch_of_paths_is_join_test() {
  // A `case` whose branches are parameter-rooted *paths* (not bare parameters)
  // folds to a `Join` of each branch's `Path`. `classify_case_options` gates path
  // branches out of the called-value path; return provenance folds them itself.
  provenance_of(
    "pub type Config {
  Config(options: fn() -> Nil)
}
fn target(x, a, b) {
  case x {
    True -> a.options
    False -> b.options
  }
}",
  )
  |> should.equal(Join([Path(1, "options"), Path(2, "options")]))
}

pub fn provenance_branch_of_builds_is_join_test() {
  // A `case` whose branches rebuild a record from a parameter-rooted field folds
  // to a `Join` of each branch's `Build`.
  provenance_of(
    "pub type Options {
  Options(resolver: fn() -> Nil)
}
fn target(x, a, b) {
  case x {
    True -> Options(resolver: a.resolver)
    False -> Options(resolver: b.resolver)
  }
}",
  )
  |> should.equal(
    Join([
      Build(dict.from_list([#("resolver", FieldPath(1, "resolver"))])),
      Build(dict.from_list([#("resolver", FieldPath(2, "resolver"))])),
    ]),
  )
}

pub fn provenance_branch_with_opaque_branch_is_opaque_test() {
  // Any untraceable branch (a literal here) widens the whole join to `Opaque`,
  // so a partially-traceable `case` never under-reports a branch.
  provenance_of(
    "fn target(x, a) {
  case x {
    True -> a
    False -> 42
  }
}",
  )
  |> should.equal(Opaque)
}

pub fn provenance_literal_is_opaque_test() {
  provenance_of("fn target() { 42 }")
  |> should.equal(Opaque)
}

pub fn provenance_non_param_local_is_opaque_test() {
  provenance_of(
    "fn other() { 1 }
fn target() {
  let x = other()
  x
}",
  )
  |> should.equal(Opaque)
}

pub fn provenance_build_with_concrete_field_keeps_value_test() {
  // A constructor field wired to a concrete construction-site value (a call
  // result here) is kept as a `FieldValue`, so a later field call on the returned
  // record resolves it per receiver instead of widening the whole `Build` to
  // `Opaque`. A field wired to a parameter would be a `FieldParam`/`FieldPath`.
  provenance_of(
    "pub type Options {
  Options(resolver: fn() -> Nil)
}
fn other() { fn() { Nil } }
fn target(o) { Options(resolver: other()) }",
  )
  |> should.equal(
    Build(
      dict.from_list([
        #("resolver", FieldValue(CallResult(QualifiedName("", "other"), []))),
      ]),
    ),
  )
}

pub fn provenance_partial_build_keeps_param_field_test() {
  // A constructor mixing a parameter-rooted field with a literal default keeps
  // the traceable field and drops the literal, rather than widening the whole
  // `Build` to `Opaque` — the smart-constructor shape.
  provenance_of(
    "pub type Options {
  Options(label: String, resolver: fn() -> Nil)
}
fn target(resolver) { Options(label: \"\", resolver: resolver) }",
  )
  |> should.equal(Build(dict.from_list([#("resolver", FieldParam(0))])))
}

// Imports kept to one target
//
// Two imports binding one name to different modules or items, each kept to its
// own target, make a module read once per target. Two imports of one module,
// each bringing in different items, bind its name to one module.

pub fn imports_of_two_modules_under_one_name_bind_it_per_target_test() {
  let assert Ok(module) =
    glance.module(
      "@target(erlang)
import louder as chosen

@target(javascript)
import quieter as chosen
",
    )
  extract.binds_an_import_name_per_target(module) |> should.be_true()
}

pub fn imports_of_one_module_on_each_target_bind_its_name_once_test() {
  let assert Ok(module) =
    glance.module(
      "@target(javascript)
import gleam/erlang/process.{type Selector}

@target(erlang)
import gleam/erlang/process.{type Selector, type Subject}
",
    )
  extract.binds_an_import_name_per_target(module) |> should.be_false()
  let context = extract.build_import_context(module)
  dict.get(context.aliases, "process")
  |> should.equal(Ok("gleam/erlang/process"))
}

// Call extraction
//
// `extract_calls` walks a function body and sorts every call it finds into the
// resolved (qualified), local (unqualified), reference, and field categories.

fn parse_and_extract(src: String) -> extract.ExtractResult {
  let assert Ok(module) = glance.module(src)
  let ctx = own_context(module, "")
  let assert Ok(func) =
    list.find(module.functions, fn(def) { def.definition.name == "target" })
  extract.extract_calls(func.definition.body, ctx)
}

// The same walk with `target`'s own parameters seeded, as every caller in the
// pipeline walks a body.
fn parse_and_extract_function(src: String) -> extract.ExtractResult {
  let assert Ok(module) = glance.module(src)
  let ctx = own_context(module, "")
  let assert Ok(func) =
    list.find(module.functions, fn(def) { def.definition.name == "target" })
  extract.extract_function_calls(func.definition, ctx)
}

pub fn qualified_call_test() {
  let src =
    "import gleam/io
pub fn target() { io.println(\"hi\") }"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
  result.local |> should.equal([])
}

pub fn unqualified_call_test() {
  let src =
    "import gleam/io.{println}
pub fn target() { println(\"hi\") }"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn local_call_test() {
  let src =
    "pub fn target() { helper() }
fn helper() { Nil }"
  let result = parse_and_extract(src)
  result.resolved |> should.equal([])
  result.local
  |> list.map(fn(l) { l.function })
  |> should.equal(["helper"])
}

pub fn local_call_scope_test() {
  // The name alone does not say what an unqualified call reaches: `sibling` is
  // whatever the module defines, while a parameter and a destructured local
  // name their own binding however a sibling is named. A reader matching the
  // module\'s own definitions by name attributes those calls to code the body
  // never reaches.
  let src =
    "pub fn target(shadowed: fn() -> Nil) {
  sibling()
  shadowed()
  let #(destructured, _) = #(fn() { Nil }, 1)
  destructured()
}
fn sibling() { Nil }"
  parse_and_extract_function(src).local
  |> list.map(fn(l) { #(l.function, l.scope) })
  |> should.equal([
    #("sibling", types.ModuleDefinition),
    #("shadowed", types.LexicalBinding(0)),
    #(
      "destructured",
      types.LexicalBinding(
        span_within(src, "#(destructured", "destructured").start,
      ),
    ),
  ])
}

pub fn pipe_qualified_test() {
  let src =
    "import gleam/io
pub fn target() { \"hi\" |> io.println }"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn pipe_unqualified_test() {
  let src =
    "import gleam/io.{println}
pub fn target() { \"hi\" |> println }"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

// Pipes into a function capture
//
// `x |> f(_, y)` is `f(x, y)`: the piped value takes the discard's position,
// carries the discard's label, and the callee is resolved by the shape the
// capture names.

// The arguments recorded for the one resolved call `src`'s `target` makes,
// as `#(position, label, value)` in position order.
fn captured_args(
  src: String,
) -> List(#(Int, option.Option(String), types.ArgumentValue)) {
  let result = parse_and_extract(src)
  let assert [call] = result.resolved
  let assert Ok(args) = dict.get(result.call_args, extract.span_key(call.span))
  args
  |> list.sort(fn(a, b) { int.compare(a.position, b.position) })
  |> list.map(fn(arg) { #(arg.position, arg.label, arg.value) })
}

pub fn pipe_into_capture_at_position_zero_test() {
  captured_args(
    "import gleam/io
import helper
pub fn target() { io.println |> helper.apply(_, 1) }",
  )
  |> should.equal([
    #(0, None, FunctionRef(QualifiedName("gleam/io", "println"))),
    #(1, None, types.Composite([])),
  ])
}

pub fn pipe_into_capture_at_a_later_position_test() {
  captured_args(
    "import gleam/io
import helper
pub fn target() { io.println |> helper.apply(1, _) }",
  )
  |> should.equal([
    #(0, None, types.Composite([])),
    #(1, None, FunctionRef(QualifiedName("gleam/io", "println"))),
  ])
}

pub fn pipe_into_a_labelled_capture_test() {
  // The labelled arguments are written in the other order than the callee
  // declares them, so only the label the discard carries binds it correctly.
  captured_args(
    "import gleam/io
import helper
pub fn target() { io.println |> helper.apply(times: 1, callback: _) }",
  )
  |> should.equal([
    #(0, Some("times"), types.Composite([])),
    #(1, Some("callback"), FunctionRef(QualifiedName("gleam/io", "println"))),
  ])
}

pub fn pipe_into_a_local_capture_test() {
  let result =
    parse_and_extract(
      "import gleam/io
pub fn target() { io.println |> helper(_, 1) }",
    )
  let assert [call] = result.local
  call.function |> should.equal("helper")
  let assert Ok(args) = dict.get(result.call_args, extract.span_key(call.span))
  let assert Ok(piped) = list.find(args, fn(a) { a.position == 0 })
  piped.value |> should.equal(FunctionRef(QualifiedName("gleam/io", "println")))
}

pub fn pipe_into_a_nested_field_capture_test() {
  let result =
    parse_and_extract(
      "import gleam/io
pub fn target(o) { io.println |> o.inner.run(_, 1) }",
    )
  let assert [call] = result.field
  call.label |> should.equal("run")
  let assert Ok(args) = dict.get(result.call_args, extract.span_key(call.span))
  let assert Ok(piped) = list.find(args, fn(a) { a.position == 0 })
  piped.value |> should.equal(FunctionRef(QualifiedName("gleam/io", "println")))
}

pub fn closure_test() {
  let src =
    "import gleam/io
pub fn target() { fn() { io.println(\"x\") } }"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn case_branches_test() {
  let src =
    "import gleam/io
pub fn target(x) {
  case x {
    True -> io.println(\"yes\")
    False -> io.println(\"no\")
  }
}"
  let result = parse_and_extract(src)
  result.resolved |> list.length() |> should.equal(2)
}

pub fn multiple_calls_test() {
  let src =
    "import gleam/io
import gleam/list
pub fn target(items) {
  list.map(items, io.println)
}"
  let result = parse_and_extract(src)
  // list.map is a resolved call
  result.resolved
  |> list.map(fn(r) { r.name })
  |> list.contains(QualifiedName("gleam/list", "map"))
  |> should.be_true()
}

pub fn nested_closure_test() {
  let src =
    "import gleam/io
pub fn target() { fn() { fn() { io.println(\"deep\") } } }"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn case_guard_test() {
  let src =
    "import gleam/io
pub fn target(x) {
  case x {
    n if n > 0 -> io.println(\"pos\")
    _ -> Nil
  }
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn assignment_expression_test() {
  let src =
    "import gleam/io
pub fn target() {
  let x = io.println(\"hi\")
  x
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn pipe_chain_test() {
  let src =
    "import gleam/string
import gleam/io
pub fn target(x) {
  x |> string.uppercase |> io.println
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> list.contains(QualifiedName("gleam/io", "println"))
  |> should.be_true()
  result.resolved
  |> list.map(fn(r) { r.name })
  |> list.contains(QualifiedName("gleam/string", "uppercase"))
  |> should.be_true()
}

pub fn block_expression_test() {
  let src =
    "import gleam/io
pub fn target() {
  {
    io.println(\"in block\")
  }
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn aliased_import_test() {
  let src =
    "import gleam/io as output
pub fn target() { output.println(\"hi\") }"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

// Field calls
//
// `object.field(args)` on a parameter receiver is recorded as a field call for
// type-directed resolution; a module import receiver is not.

pub fn field_access_call_test() {
  let src = "pub fn target(handler) { handler.on_click(event) }"
  let result = parse_and_extract(src)
  result.field |> list.length() |> should.equal(1)
  let assert [fc] = result.field
  fc.object |> should.equal("handler")
  fc.label |> should.equal("on_click")
  result.local |> should.equal([])
}

pub fn field_access_pipe_test() {
  let src = "pub fn target(handler) { event |> handler.on_click }"
  let result = parse_and_extract(src)
  result.field |> list.length() |> should.equal(1)
  let assert [fc] = result.field
  fc.object |> should.equal("handler")
  fc.label |> should.equal("on_click")
}

pub fn import_not_confused_with_field_test() {
  let src =
    "import gleam/io
pub fn target() { io.println(\"hi\") }"
  let result = parse_and_extract(src)
  result.resolved |> list.length() |> should.equal(1)
  result.field |> should.equal([])
}

// Constructors
//
// Record constructors are pure, so applying or piping into one is not tracked
// as a call.

pub fn constructors_not_tracked_as_calls_test() {
  let src =
    "import gleam/string
pub fn target(value) {
  let trimmed = string.trim(value)
  case trimmed {
    \"\" -> Error(Nil)
    _ -> Ok(trimmed)
  }
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/string", "trim")])
  result.local |> should.equal([])
}

pub fn custom_constructor_not_tracked_test() {
  let src =
    "pub type Id { Id(value: String) }
pub fn target(x) { Id(x) }"
  let result = parse_and_extract(src)
  result.resolved |> should.equal([])
  result.local |> should.equal([])
}

pub fn pipe_to_constructor_not_tracked_test() {
  let src = "pub fn target(x) { x |> Ok }"
  let result = parse_and_extract(src)
  result.resolved |> should.equal([])
  result.local |> should.equal([])
}

// Local binding resolution
//
// Same-function value flow: `let`-bound function references, block tails, case
// choices, and constructor fields resolve at the call or argument site.

pub fn case_of_function_refs_is_choice_arg_test() {
  // A `case` whose arms are all function references becomes a `Choice` argument.
  let src =
    "import gleam/io
pub fn target(flag) {
  print_with(case flag {
    True -> io.println
    False -> io.print
  })
}"
  let result = parse_and_extract(src)
  result.call_args
  |> dict.values
  |> list.flatten
  |> list.map(fn(arg) { arg.value })
  |> should.equal([
    Choice([
      FunctionRef(QualifiedName("gleam/io", "println")),
      FunctionRef(QualifiedName("gleam/io", "print")),
    ]),
  ])
}

pub fn case_with_non_function_arm_is_not_choice_test() {
  // A `case` with a non-function arm (a literal) is opaque, not a `Choice`.
  let src =
    "import gleam/io
pub fn target(flag) {
  print_with(case flag {
    True -> io.println
    False -> 42
  })
}"
  let result = parse_and_extract(src)
  result.call_args
  |> dict.values
  |> list.flatten
  |> list.map(fn(arg) { arg.value })
  |> should.equal([OtherExpression])
}

pub fn block_classifies_to_tail_expression_test() {
  // A block argument resolves to its tail expression (with the block's own lets
  // in scope) — here a function reference.
  let src =
    "import gleam/io
pub fn target() {
  call_with({
    let g = io.println
    g
  })
}"
  let result = parse_and_extract(src)
  result.call_args
  |> dict.values
  |> list.flatten
  |> list.map(fn(arg) { arg.value })
  |> should.equal([FunctionRef(QualifiedName("gleam/io", "println"))])
}

pub fn pipe_into_block_resolves_tail_test() {
  // Piping into a block re-targets the pipe at the block's tail expression
  // (with the block's lets in scope), so `x |> { let f = io.println; f }`
  // resolves the call to io.println.
  let src =
    "import gleam/io
pub fn target(x) {
  x |> {
    let f = io.println
    f
  }
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn function_ref_alias_call_test() {
  let src =
    "import gleam/io
pub fn target() {
  let f = io.println
  f(\"hi\")
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
  result.local |> should.equal([])
}

pub fn unqualified_ref_alias_call_test() {
  let src =
    "import gleam/io.{println}
pub fn target() {
  let f = println
  f(\"hi\")
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn transitive_alias_call_test() {
  let src =
    "import gleam/io
pub fn target() {
  let f = io.println
  let g = f
  g(\"hi\")
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn pipe_to_local_binding_test() {
  let src =
    "import gleam/io
pub fn target() {
  let f = io.println
  \"hi\" |> f
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn shadowing_overwrites_test() {
  let src =
    "import gleam/io
pub fn target() {
  let f = io.println
  let f = some_opaque_thing
  f(\"hi\")
}"
  let result = parse_and_extract(src)
  // Second `let f = <opaque>` overwrites; call resolves as local.
  result.resolved |> should.equal([])
  result.local
  |> list.map(fn(l) { l.function })
  |> should.equal(["f"])
}

pub fn block_scope_does_not_leak_test() {
  let src =
    "import gleam/io
pub fn target() {
  {
    let f = io.println
    Nil
  }
  f(\"hi\")
}"
  let result = parse_and_extract(src)
  // `f` inside the block doesn't leak; outer `f(\"hi\")` is a local call.
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([])
  result.local
  |> list.map(fn(l) { l.function })
  |> should.equal(["f"])
}

pub fn pattern_destructure_is_opaque_test() {
  let src =
    "import gleam/io
pub fn target() {
  let #(f, _) = #(io.println, 1)
  f(\"hi\")
}"
  let result = parse_and_extract(src)
  // Destructuring drops tracking — `f` is opaque, call stays local.
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([])
  result.local
  |> list.map(fn(l) { l.function })
  |> should.equal(["f"])
}

pub fn constructor_field_call_resolves_test() {
  let src =
    "import gleam/io
pub type Validator { Validator(to_error: fn(Int) -> Nil) }
pub fn target() {
  let v = Validator(to_error: io.println)
  v.to_error(1)
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
  result.field |> should.equal([])
}

pub fn constructor_field_call_unresolved_falls_back_test() {
  let src =
    "pub type Validator { Validator(to_error: fn(Int) -> Nil) }
pub fn target() {
  let v = Validator(to_error: some_closure())
  v.to_error(1)
}"
  let result = parse_and_extract(src)
  // The to_error value is a call result — OtherExpression — so we
  // fall back to a FieldCall so type-level annotations can still apply.
  result.field
  |> list.map(fn(f) { #(f.object, f.label) })
  |> should.equal([#("v", "to_error")])
}

pub fn constructor_positional_arg_matches_label_test() {
  let src =
    "import gleam/io
pub type Validator { Validator(to_error: fn(Int) -> Nil) }
pub fn target() {
  let v = Validator(io.println)
  v.to_error(1)
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn constructor_mixed_positional_and_labelled_test() {
  let src =
    "import gleam/io
pub type Handler {
  Handler(on_click: fn() -> Nil, on_hover: fn() -> Nil)
}
pub fn target() {
  let h = Handler(io.println, on_hover: fn() { Nil })
  h.on_click()
}"
  let result = parse_and_extract(src)
  // Positional fills on_click (first field); labelled on_hover is a
  // closure so field resolution picks up only the on_click call.
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn qualified_constructor_field_call_resolves_test() {
  let src =
    "import gleam/io
import other
pub fn target() {
  let v = other.Validator(to_error: io.println)
  v.to_error(1)
}"
  let result = parse_and_extract(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn positional_qualified_constructor_field_call_resolves_test() {
  // Another module's record is constructed positionally as readily as with
  // labels. Without that module's declared labels the unlabelled argument
  // routed to no field, so the construction wired nothing and the field call
  // fell back to `[Unknown]`.
  let src =
    "import gleam/io
import other
pub fn target() {
  let v = other.Validator(io.println)
  v.to_error(1)
}"
  let assert Ok(module) = glance.module(src)
  let assert Ok(other) =
    glance.module(
      "pub type Validator {\n  Validator(to_error: fn(Int) -> Nil)\n}\n",
    )
  let context =
    extract.build_import_context(module)
    |> extract.with_constructors(own_constructors(other, "other"))
  let assert Ok(func) =
    list.find(module.functions, fn(def) { def.definition.name == "target" })
  extract.extract_calls(func.definition.body, context).resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn alias_as_argument_classified_as_function_ref_test() {
  let src =
    "import gleam/io
import gleam/list
pub fn target(xs) {
  let f = io.println
  list.map(xs, f)
}"
  let result = parse_and_extract(src)
  // Confirm list.map resolves and its second arg is classified as a
  // function ref to io.println (drives effect-variable binding).
  let assert Ok(call) =
    list.find(result.resolved, fn(r) {
      r.name == QualifiedName("gleam/list", "map")
    })
  let assert Ok(args) = dict.get(result.call_args, extract.span_key(call.span))
  let assert Ok(second_arg) = list.find(args, fn(a) { a.position == 1 })
  second_arg.value
  |> should.equal(FunctionRef(QualifiedName("gleam/io", "println")))
}

// Effects inside panic, todo, echo, and bitstring sub-expressions
//
// These positions hold arbitrary expressions; a call inside them must still
// be counted, not dropped as a leaf node.

fn resolved_names(src: String) -> List(QualifiedName) {
  parse_and_extract(src).resolved |> list.map(fn(r) { r.name })
}

pub fn panic_message_effects_test() {
  resolved_names(
    "import gleam/io
pub fn target() { panic as io.println(\"boom\") }",
  )
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn todo_message_effects_test() {
  resolved_names(
    "import gleam/io
pub fn target() { todo as io.println(\"boom\") }",
  )
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn echo_expression_effects_test() {
  resolved_names(
    "import gleam/io
pub fn target() { echo io.println(\"hi\") }",
  )
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn echo_message_effects_test() {
  // The optional `as` message is a separate expression from the echoed value.
  resolved_names(
    "import gleam/io
pub fn target() { echo 1 as io.println(\"label\") }",
  )
  |> should.equal([QualifiedName("gleam/io", "println")])
}

pub fn bitstring_segment_effects_test() {
  resolved_names(
    "import gleam/io
pub fn target() { <<io.println(\"x\")>> }",
  )
  |> should.equal([QualifiedName("gleam/io", "println")])
}

// Foreign declarations
//
// Which definitions `is_foreign_definition` holds foreign, and what an
// `@external` whose target argument cannot be read counts as.

fn is_foreign(src: String) -> Bool {
  is_foreign_for(src, types.every_target())
}

fn is_foreign_for(src: String, package_targets: Set(String)) -> Bool {
  let assert Ok(module) = glance.module(src)
  let assert Ok(definition) =
    list.find(module.functions, fn(def) { def.definition.name == "target" })
  extract.is_foreign_definition(definition, package_targets)
}

pub fn a_declaration_naming_its_target_is_foreign_test() {
  is_foreign("@external(erlang, \"m\", \"f\")\npub fn target() { Nil }")
  |> should.be_true()
}

pub fn a_target_excluded_declaration_is_not_foreign_test() {
  // No implementation is compiled for a target the function is not built for,
  // so the Gleam body is the only one that exists.
  is_foreign(
    "@target(erlang)\n@external(javascript, \"m\", \"f\")\npub fn target() { Nil }",
  )
  |> should.be_false()
}

pub fn a_definition_built_for_no_target_stays_foreign_test() {
  // A `@target` disjoint from the package's own: the function is compiled on no
  // channel, so its body is nobody's implementation. "Compiled for no target"
  // and "compiled without foreign code" are the same empty intersection and
  // mean opposite things — read as the latter, this counted as ordinary Gleam
  // and the body was walked for a function that is never built.
  is_foreign_for(
    "@target(javascript)\n@external(javascript, \"m\", \"f\")\npub fn target() { Nil }",
    set.from_list(["erlang"]),
  )
  |> should.be_true()
}

pub fn an_unreadable_target_argument_stays_foreign_test() {
  // A string where the target belongs declares a target this cannot read, and
  // "unreadable" is the same empty set as "none declared". Read as the latter,
  // the declaration counted as excluded from every compiled target — making
  // the Gleam body the trusted implementation of foreign code and publishing
  // its `[]` in place of `[Unknown]`. The compiler rejects this source, so the
  // conservative reading stands behind an assumption rather than a live case.
  is_foreign("@external(\"erlang\", \"m\", \"f\")\npub fn target() { Nil }")
  |> should.be_true()
}

// Construction sites
//
// Where a body builds a value of a custom type, with the constructor resolved
// to its defining module through the import context. A field `check` weighs
// the values wired at these sites, so a site that resolves to no module is not
// recorded at all rather than attributed to the wrong type.

fn constructions_of(src: String) -> List(types.Construction) {
  let assert Ok(module) = glance.module(src)
  let ctx = own_context(module, "app")
  let assert Ok(func) =
    list.find(module.functions, fn(def) { def.definition.name == "target" })
  extract.extract_function_calls(func.definition, ctx).constructions
}

// `module`'s context at `path`, its own constructors in reach.
fn own_context(module: glance.Module, path: String) -> extract.ImportContext {
  extract.build_import_context(module)
  |> extract.with_module_path(path)
  |> extract.with_constructors(own_constructors(module, path))
}

fn own_constructors(
  module: glance.Module,
  path: String,
) -> types.ConstructorRegistry {
  typedefs.constructors(typedefs.from_module(path, module, types.every_target()))
}

pub fn a_tail_another_module_builds_on_one_target_awaits_labels_test() {
  let assert Ok(module) =
    glance.module(
      "@target(erlang)\nimport dep/model.{type Box, Box}\n\n@target(javascript)\npub type Box {\n  Box(run: fn() -> Nil)\n}\n\npub fn make(a: fn() -> Nil) -> Box {\n  Box(a)\n}\n",
    )
  let context = own_context(module, "dep")
  assert extract.awaits_declared_labels(module, context, types.every_target())
}

pub fn construction_records_a_same_module_constructor_test() {
  constructions_of(
    "pub type Handler {
  Handler(run: fn() -> Nil)
}

fn logger() { Nil }

fn target() {
  Handler(run: logger)
}
",
  )
  |> list.map(fn(c) { #(c.constructor, dict.to_list(c.fields)) })
  |> should.equal([
    #(types.BuiltConstructor(module: "app", variant: "Handler"), [
      #("run", types.LocalRef("logger", types.ModuleDefinition)),
    ]),
  ])
}

pub fn construction_routes_a_positional_argument_to_its_label_test() {
  // A same-module constructor has declared labels, so a positional argument
  // reaches the field it fills.
  constructions_of(
    "pub type Handler {
  Handler(run: fn() -> Nil)
}

fn logger() { Nil }

fn target() {
  Handler(logger)
}
",
  )
  |> list.map(fn(c) { dict.to_list(c.fields) })
  |> should.equal([[#("run", types.LocalRef("logger", types.ModuleDefinition))]])
}

pub fn construction_records_a_qualified_constructor_by_defining_module_test() {
  constructions_of(
    "import app/handler

fn logger() { Nil }

fn target() {
  handler.Handler(run: logger)
}
",
  )
  |> list.map(fn(c) { c.constructor })
  |> should.equal([
    types.BuiltConstructor(module: "app/handler", variant: "Handler"),
  ])
}

pub fn construction_records_an_unqualified_import_by_defining_module_test() {
  constructions_of(
    "import app/handler.{Handler}

fn logger() { Nil }

fn target() {
  Handler(run: logger)
}
",
  )
  |> list.map(fn(c) { c.constructor })
  |> should.equal([
    types.BuiltConstructor(module: "app/handler", variant: "Handler"),
  ])
}

pub fn construction_skips_an_unresolvable_constructor_test() {
  // Neither this module's own types nor an import names it, so no check could
  // own the site.
  constructions_of(
    "fn target() {
  Handler(run: logger)
}

fn logger() { Nil }
",
  )
  |> should.equal([])
}

pub fn record_update_records_only_the_written_fields_test() {
  constructions_of(
    "pub type Handler {
  Handler(run: fn() -> Nil, name: String)
}

fn logger() { Nil }

fn target(base) {
  Handler(..base, run: logger)
}
",
  )
  |> list.map(fn(c) { #(c.constructor.variant, dict.to_list(c.fields)) })
  |> should.equal([
    #("Handler", [#("run", types.LocalRef("logger", types.ModuleDefinition))]),
  ])
}

pub fn construction_records_a_nested_site_test() {
  // The walk reaches a construction wherever it sits, so a site inside a
  // closure is a site.
  constructions_of(
    "pub type Handler {
  Handler(run: fn() -> Nil)
}

fn logger() { Nil }

fn target() {
  fn() { Handler(run: logger) }
}
",
  )
  |> list.map(fn(c) { c.constructor.variant })
  |> should.equal(["Handler"])
}

// Receivers that shadow an import alias
//
// `receiver.label` where `receiver` names both a local binding and an imported
// module resolves the way the compiler resolves it: the binding's type has a
// field `label` → the field call, and the module is the fallback where it does
// not. Two shapes prove "does not" — an inline `fn` literal, and a construction
// whose routing wired every field the type declares — and nothing else does.

pub fn a_shadowed_receivers_wired_field_beats_the_module_test() {
  // `int` shadows `gleam/int`, and the record it holds has a `to_string` field
  // wired to an impure function. Reading the alias first resolved this to
  // `gleam/int.to_string` — pure — for a body that calls `shout`.
  let src =
    "import gleam/int
pub type Fmt {
  Fmt(to_string: fn(String) -> Nil)
}

fn shout(s) {
  Nil
}

pub fn target() {
  let int = Fmt(to_string: shout)
  int.to_string(\"hi\")
}"
  let result = parse_and_extract_function(src)
  result.resolved |> should.equal([])
  result.local |> list.map(fn(l) { l.function }) |> should.equal(["shout"])
}

pub fn a_complete_construction_without_the_label_takes_the_module_test() {
  // Every field this construction's type declares was wired, so a label the
  // dict does not hold is a label the type does not have — the compiler's
  // fallback, and the reading that compiles.
  let src =
    "import gleam/int
pub type Fmt {
  Fmt(other: fn(String) -> Nil)
}

fn shout(s) {
  Nil
}

pub fn target() {
  let int = Fmt(other: shout)
  int.to_string(\"hi\")
}"
  let result = parse_and_extract_function(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/int", "to_string")])
  result.field |> should.equal([])
}

pub fn a_shadowing_closure_takes_the_module_test() {
  // An inline `fn` literal is a function, and a function value has no fields:
  // the module is the only reading that compiles.
  let src =
    "import gleam/io
pub fn target() {
  let io = fn(_n: Int) { Nil }
  io.println(\"hi\")
}"
  let result = parse_and_extract_function(src)
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/io", "println")])
  result.field |> should.equal([])
}

pub fn a_partial_construction_without_the_label_is_untraceable_test() {
  // A positional construction of a type whose declared labels are not in reach
  // wires nothing, so the absent label means untraced, not absent. Answering
  // the module here is the undercharge one level over.
  let src =
    "import gleam/int
import other

pub fn target() {
  let int = other.Fmt(shout)
  int.to_string(\"hi\")
}

fn shout(s) {
  Nil
}"
  let result = parse_and_extract_function(src)
  result.resolved |> should.equal([])
  let assert [call] = result.field
  call.label |> should.equal("to_string")
  call.provenance |> should.equal(Untraceable)
}

pub fn a_shadowing_imported_constant_is_untraceable_test() {
  // `classify_expression` mints a `BoundFunctionRef` for any lowercase imported
  // name, and a Gleam constant may be a record whose field is callable. It
  // proves nothing about the value's type, so it takes the field branch.
  let src =
    "import dep_mod
import gleam/int

pub fn target() {
  let int = dep_mod.default_fmt
  int.to_string(\"hi\")
}"
  let result = parse_and_extract_function(src)
  result.resolved |> should.equal([])
  let assert [call] = result.field
  call.provenance |> should.equal(Untraceable)
}

pub fn a_shadowing_case_over_call_results_is_untraceable_test() {
  // `classify_case_options` admits call results, so "function-like" is a
  // lifting property, not proof of a function value: a `case` over
  // record-returning calls has fields.
  let src =
    "import gleam/int

fn make() {
  Nil
}

pub fn target(flag) {
  let int = case flag {
    True -> make()
    False -> make()
  }
  int.to_string(\"hi\")
}"
  let result = parse_and_extract_function(src)
  result.resolved |> should.equal([])
  let assert [call] = result.field
  call.provenance |> should.equal(Untraceable)
}

pub fn a_shadowing_binding_extraction_cannot_type_is_untraceable_test() {
  // The stage-1 residual: extraction cannot ask what type the binding has, so
  // an opaque one funnels to `[Unknown]` rather than to the module's effects.
  // Over-approximate, and the direction that cannot undercharge.
  let src =
    "import gleam/int

pub fn target() {
  let int = 42
  int.to_string(\"hi\")
}"
  let result = parse_and_extract_function(src)
  result.resolved |> should.equal([])
  let assert [call] = result.field
  call.provenance |> should.equal(Untraceable)
}

pub fn a_clause_pattern_binding_shadows_the_parameter_it_names_test() {
  // `case r { Runner(..) as list -> .. }` binds its own `list`, so the field
  // call names the clause's value and not the parameter of the same name.
  // Read through the parameter, the receiver would carry the annotation of a
  // value the body never reaches.
  let src =
    "pub fn target(list: Empty, r: Runner) {
  case r {
    Runner(..) as list -> list.map(\"hi\")
  }
}"
  let result = parse_and_extract_function(src)
  let assert [call] = result.field
  call.object |> should.equal("list")
  call.provenance |> should.equal(Untraceable)
}

pub fn an_unshadowed_parameter_receiver_stays_parameter_rooted_test() {
  // The counterpart: a clause that binds nothing of the name leaves the
  // parameter in scope, so the receiver still roots at it.
  let src =
    "pub fn target(list: Empty, r: Runner) {
  case r {
    Runner(..) -> list.map(\"hi\")
  }
}"
  let result = parse_and_extract_function(src)
  let assert [call] = result.field
  call.provenance |> should.equal(ParameterRoot("list"))
}

// The alternative reading of a shadowed receiver
//
// A field call whose receiver's name shadows an import carries the module it
// shadows, so the checker can re-read the call once it knows the receiver's
// type. Everything extraction already proved about the value records `None`,
// and so does every receiver that shadows nothing.

pub fn an_unshadowed_receiver_carries_no_alternative_test() {
  let src =
    "pub fn target(thing) {
  thing.emit(\"hi\")
}"
  let result = parse_and_extract_function(src)
  let assert [call] = result.field
  call.shadowed_module |> should.equal(None)
}

pub fn a_nested_receiver_carries_no_alternative_test() {
  // `d.svc.find(..)` is not a bare identifier, so it can shadow no alias.
  let src =
    "import gleam/int

pub fn target(d) {
  d.int.to_string(\"hi\")
}"
  let result = parse_and_extract_function(src)
  let assert [call] = result.field
  call.object |> should.equal("d.int")
  call.shadowed_module |> should.equal(None)
}

pub fn a_shadowing_parameter_carries_the_module_test() {
  let src =
    "import gleam/int

pub fn target(int) {
  int.to_string(\"hi\")
}"
  let result = parse_and_extract_function(src)
  let assert [call] = result.field
  call.shadowed_module |> should.equal(Some("gleam/int"))
}

pub fn a_shadowing_opaque_local_carries_the_module_test() {
  let src =
    "import gleam/int

pub fn target() {
  let int = 42
  int.to_string(\"hi\")
}"
  let result = parse_and_extract_function(src)
  let assert [call] = result.field
  call.shadowed_module |> should.equal(Some("gleam/int"))
}

pub fn a_shadowing_partial_construction_carries_the_module_test() {
  let src =
    "import gleam/int
import other

pub fn target() {
  let int = other.Fmt(shout)
  int.to_string(\"hi\")
}

fn shout(s) {
  Nil
}"
  let result = parse_and_extract_function(src)
  let assert [call] = result.field
  call.shadowed_module |> should.equal(Some("gleam/int"))
}

pub fn a_wired_field_on_a_shadowing_receiver_carries_no_alternative_test() {
  // The construction wired the label, which is the type's own answer that it
  // has the field — no module reading of the call survives.
  let src =
    "import gleam/int

pub type Fmt {
  Fmt(to_string: fn(String) -> Nil)
}

pub fn target() {
  let int = Fmt(to_string: fn(_s) { Nil })
  int.to_string(\"hi\")
}"
  let result = parse_and_extract_function(src)
  let assert [call] = result.field
  call.label |> should.equal("to_string")
  call.shadowed_module |> should.equal(None)
}

pub fn a_complete_construction_without_the_label_is_a_module_call_test() {
  // Every field the type declares was wired, so the absent label is absent from
  // the type: extraction settles it without the checker's help.
  let src =
    "import gleam/int

pub type Fmt {
  Fmt(shout: fn(String) -> Nil)
}

pub fn target() {
  let int = Fmt(shout: fn(_s) { Nil })
  int.to_string(\"hi\")
}"
  let result = parse_and_extract_function(src)
  result.field |> should.equal([])
  result.resolved
  |> list.map(fn(r) { r.name })
  |> should.equal([QualifiedName("gleam/int", "to_string")])
}

// Import aliases
//
// The name a module is written under here decides which module a qualified call
// reaches. An import whose alias is discarded binds no module name at all.

pub fn a_discarded_alias_leaves_the_name_to_another_import_test() {
  // `import gleam/http as _ghttp` is there for its unqualified items alone, so
  // `http` names the other import — which is what the compiler reads, and what
  // decides whose `add_default_headers` the call charges.
  let result =
    parse_and_extract_function(
      "import gleam/http.{type Header} as _ghttp
import app/http

pub fn target(h: Header) -> Nil {
  http.add_default_headers(h)
}",
    )
  result.resolved
  |> list.map(fn(call) { call.name })
  |> should.equal([QualifiedName("app/http", "add_default_headers")])
}

pub fn a_discarded_alias_alone_binds_no_module_name_test() {
  // With no other import of the name, the call resolves to no module at all
  // rather than to the discarded one: the body names a local, not the import.
  let result =
    parse_and_extract_function(
      "import gleam/http.{type Header} as _ghttp

pub fn target(http: Header) -> Nil {
  http.add_default_headers()
}",
    )
  result.resolved |> should.equal([])
  let assert [call] = result.field
  call.label |> should.equal("add_default_headers")
  call.shadowed_module |> should.equal(None)
}

// Ambiguous calls
//
// Every `name.label(args)` the walk has to decide between a module call and a
// field call is recorded beside the call it is lowered to, keyed by the span
// glance gives the `name.label` access — which is the span girard keys its own
// resolution by. Four of the lowerings say nothing about where they came from
// (a wired function reads as an ordinary module call, a wired local as a
// lexical one, a wired constructor as nothing at all), so the verdict is what
// the row carries.

// The source text a span cuts out, so a span assertion reads as the code it
// names rather than as a pair of offsets.
fn sliced(src: String, span: glance.Span) -> String {
  string.slice(src, span.start, span.end - span.start)
}

// The one ambiguous row `target` records, with the source it was read from.
fn one_ambiguous(src: String) -> #(String, extract.AmbiguousCall) {
  let result = parse_and_extract_function(src)
  let assert [row] = result.ambiguous
  #(src, row)
}

// Every row's access span is the `object.label` text, starts where the receiver
// starts, and ends where the label ends — the three properties that make it the
// same key girard records.
fn access_span_names_the_access(
  src: String,
  row: extract.AmbiguousCall,
) -> Nil {
  sliced(src, row.site.access_span)
  |> should.equal(row.site.object <> "." <> row.site.label)
  row.site.access_span.start |> should.equal(row.site.receiver_span.start)
  sliced(src, row.site.receiver_span) |> should.equal(row.site.object)
  Nil
}

pub fn a_module_call_on_a_non_binding_alias_is_recorded_test() {
  // Not ambiguous — the alias names no binding — but a girard `RecordField` at
  // this span would be a finding worth seeing rather than a silence, so the row
  // is recorded anyway.
  let #(src, row) =
    one_ambiguous(
      "import gleam/io
pub fn target() -> Nil {
  io.println(\"hi\")
}",
    )
  access_span_names_the_access(src, row)
  row.verdict |> should.equal(extract.AsModule("gleam/io"))
  sliced(src, row.site.call_span) |> should.equal("io.println(\"hi\")")
}

pub fn a_module_calls_row_carries_the_lowered_calls_span_test() {
  let result =
    parse_and_extract_function(
      "import gleam/io
pub fn target() -> Nil {
  io.println(\"hi\")
}",
    )
  let assert [row] = result.ambiguous
  let assert [call] = result.resolved
  row.site.call_span |> should.equal(call.span)
}

pub fn a_plain_field_call_is_recorded_test() {
  let #(src, row) =
    one_ambiguous(
      "pub type Client {
  Live(send: fn(String) -> Nil)
  Dead(n: Int)
}

pub fn target(client: Client) -> Nil {
  client.send(\"hi\")
}",
    )
  access_span_names_the_access(src, row)
  row.verdict |> should.equal(extract.AsField(None))
}

pub fn a_shadowed_field_calls_row_names_the_module_it_shadows_test() {
  let #(src, row) =
    one_ambiguous(
      "import gleam/list

pub type Client {
  Live(send: fn(String) -> Nil)
  Dead(n: Int)
}

pub fn target(list: Client) -> Nil {
  list.send(\"hi\")
}",
    )
  access_span_names_the_access(src, row)
  row.verdict |> should.equal(extract.AsField(Some("gleam/list")))
}

pub fn a_field_wired_to_a_function_reference_is_recorded_test() {
  // Lowered to a plain `ResolvedCall`, which the `module_call` arm produces
  // too: without the row the two are indistinguishable.
  let #(src, row) =
    one_ambiguous(
      "import gleam/io

pub type Fmt {
  Fmt(shout: fn(String) -> Nil)
}

pub fn target() -> Nil {
  let f = Fmt(shout: io.println)
  f.shout(\"hi\")
}",
    )
  access_span_names_the_access(src, row)
  row.verdict
  |> should.equal(
    extract.AsWired(types.WiredFunction(QualifiedName("gleam/io", "println"))),
  )
}

pub fn a_field_wired_to_a_local_reference_is_recorded_test() {
  // Lowered to a `LocalCall`, which says nothing about the field it came
  // through.
  let #(src, row) =
    one_ambiguous(
      "pub type Fmt {
  Fmt(shout: fn(String) -> Nil)
}

fn quiet(_s: String) -> Nil {
  Nil
}

pub fn target() -> Nil {
  let f = Fmt(shout: quiet)
  f.shout(\"hi\")
}",
    )
  access_span_names_the_access(src, row)
  row.verdict |> should.equal(extract.AsWired(types.WiredLocal("quiet")))
}

pub fn a_field_wired_to_a_constructor_is_recorded_test() {
  // The one lowering that emits nothing at all: a constructor is pure, so no
  // call is recorded for the site and the row is the only trace it leaves.
  let src =
    "pub type Fmt {
  Fmt(wrap: fn(String) -> Result(String, Nil))
}

pub fn target() -> Result(String, Nil) {
  let f = Fmt(wrap: Ok)
  f.wrap(\"hi\")
}"
  let result = parse_and_extract_function(src)
  result.resolved |> should.equal([])
  result.local |> should.equal([])
  result.field |> should.equal([])
  let assert [row] = result.ambiguous
  access_span_names_the_access(src, row)
  row.verdict |> should.equal(extract.AsWired(types.WiredConstructor))
}

pub fn a_nested_inline_construction_receiver_is_recorded_test() {
  // The receiver is a construction rather than a bare name, so it has no source
  // path to name — but the access span still cuts out the whole access.
  let src =
    "import gleam/io

pub type Fmt {
  Fmt(shout: fn(String) -> Nil)
}

pub fn target() -> Nil {
  Fmt(shout: io.println).shout(\"hi\")
}"
  let result = parse_and_extract_function(src)
  let assert [row] = result.ambiguous
  row.site.object |> should.equal(extract.computed_receiver)
  row.site.label |> should.equal("shout")
  sliced(src, row.site.access_span)
  |> should.equal("Fmt(shout: io.println).shout")
  row.site.access_span.start |> should.equal(row.site.receiver_span.start)
  row.verdict
  |> should.equal(
    extract.AsWired(types.WiredFunction(QualifiedName("gleam/io", "println"))),
  )
}

pub fn a_nested_field_call_is_recorded_test() {
  let #(src, row) =
    one_ambiguous(
      "pub type Inner {
  Inner(run: fn() -> Nil)
}

pub type Outer {
  Outer(inner: Inner)
}

pub fn target(o: Outer) -> Nil {
  o.inner.run()
}",
    )
  access_span_names_the_access(src, row)
  row.site.object |> should.equal("o.inner")
  row.verdict |> should.equal(extract.AsField(None))
}

// Ambiguous calls under each call shape
//
// The four shapes a `name.label` callee can be written in desugar to the same
// builders, and each has to key the row by the access glance reports for it —
// the pipe target and the `use` callee being the two where the access span and
// the call span come apart differently from the direct shape.

pub fn a_bare_pipe_target_records_its_access_as_the_whole_call_test() {
  // `"hi" |> io.println` has no argument list of its own, so the access is the
  // whole call.
  let #(src, row) =
    one_ambiguous(
      "import gleam/io
pub fn target() -> Nil {
  \"hi\" |> io.println
}",
    )
  access_span_names_the_access(src, row)
  row.site.access_span |> should.equal(row.site.call_span)
  row.verdict |> should.equal(extract.AsModule("gleam/io"))
}

pub fn a_pipe_target_with_arguments_records_the_access_alone_test() {
  let #(src, row) =
    one_ambiguous(
      "import gleam/string
pub fn target() -> String {
  \"hi\" |> string.append(\"!\")
}",
    )
  access_span_names_the_access(src, row)
  sliced(src, row.site.call_span) |> should.equal("string.append(\"!\")")
  row.verdict |> should.equal(extract.AsModule("gleam/string"))
}

pub fn a_use_callee_records_its_access_test() {
  let #(src, row) =
    one_ambiguous(
      "import gleam/result
pub fn target(r: Result(Int, Nil)) -> Result(Int, Nil) {
  use v <- result.try(r)
  Ok(v)
}",
    )
  access_span_names_the_access(src, row)
  row.verdict |> should.equal(extract.AsModule("gleam/result"))
}

pub fn a_bare_name_call_records_no_row_test() {
  parse_and_extract_function(
    "fn helper() -> Nil {
  Nil
}

pub fn target() -> Nil {
  helper()
}",
  ).ambiguous
  |> should.equal([])
}

pub fn a_qualified_constructor_call_records_no_row_test() {
  // A constructor is pure and skipped at extraction, and girard resolves it to
  // `Constructor` rather than to a member a call could reach.
  parse_and_extract_function(
    "import app/types

pub fn target() -> types.Thing {
  types.Thing(1)
}",
  ).ambiguous
  |> should.equal([])
}

pub fn every_ambiguous_call_in_a_body_is_recorded_once_test() {
  // Two calls through the same label, one receiver narrowed by a construction
  // and one an un-narrowed parameter: two rows, each keyed by its own access.
  let src =
    "import gleam/list

pub type Client {
  Live(send: fn(String) -> Nil)
  Dead(n: Int)
}

fn quiet(_s: String) -> Nil {
  Nil
}

pub fn target(list: Client) -> Nil {
  list.send(\"one\")
  let wired = Live(quiet)
  wired.send(\"two\")
}"
  let result = parse_and_extract_function(src)
  let assert [first, second] = result.ambiguous
  first.site.object |> should.equal("list")
  first.verdict |> should.equal(extract.AsField(Some("gleam/list")))
  second.site.object |> should.equal("wired")
  second.verdict |> should.equal(extract.AsWired(types.WiredLocal("quiet")))
  access_span_names_the_access(src, first)
  access_span_names_the_access(src, second)
}

// The lowered field call's own access span
//
// A `FieldCall` carries the access span so the checker can ask girard what the
// site resolved to. It is the same span the row records, on every shape a
// field call is written in.

// The one `FieldCall` and the one ambiguous row `target` produces.
fn one_field_call(src: String) -> #(types.FieldCall, extract.AmbiguousCall) {
  let result = parse_and_extract_function(src)
  let assert [call] = result.field
  let assert [row] = result.ambiguous
  #(call, row)
}

// The call's access span is the row's, and it cuts out the access text.
fn field_call_access_matches(src: String) -> Nil {
  let #(call, row) = one_field_call(src)
  call.access_span |> should.equal(row.site.access_span)
  sliced(src, call.access_span)
  |> should.equal(row.site.object <> "." <> call.label)
  Nil
}

pub fn a_direct_field_calls_access_span_is_the_rows_test() {
  field_call_access_matches(
    "pub type Client {
  Live(send: fn(String) -> Nil)
  Dead(n: Int)
}

pub fn target(client: Client) -> Nil {
  client.send(\"hi\")
}",
  )
}

pub fn a_nested_field_calls_access_span_is_the_rows_test() {
  field_call_access_matches(
    "pub type Inner {
  Inner(run: fn() -> Nil)
}

pub type Outer {
  Outer(inner: Inner)
}

pub fn target(o: Outer) -> Nil {
  o.inner.run()
}",
  )
}

pub fn a_piped_field_calls_access_span_is_the_rows_test() {
  field_call_access_matches(
    "pub type Client {
  Live(send: fn(String) -> Nil)
  Dead(n: Int)
}

pub fn target(client: Client) -> Nil {
  \"hi\" |> client.send
}",
  )
}

pub fn a_use_field_calls_access_span_is_the_rows_test() {
  field_call_access_matches(
    "pub type Runner {
  Runner(each: fn(fn(Int) -> Nil) -> Nil)
  Empty(n: Int)
}

pub fn target(runner: Runner) -> Nil {
  use v <- runner.each
  echo v
  Nil
}",
  )
}

// Complete argument values
//
// Every argument carries the span girard keys its type by. A construction
// keeps every argument it was given, labelled or not, beside the labelled
// view; a list or tuple literal keeps its elements; a record update keeps its
// base and replacements; a factory view says whether it is the whole value.

// The span of the first occurrence of `text` in `src`.
fn span_of(src: String, text: String) -> glance.Span {
  span_within(src, text, text)
}

// The span of the first occurrence of `text` inside the first occurrence of
// `around` in `src`.
fn span_within(src: String, around: String, text: String) -> glance.Span {
  let assert Ok(#(before, _)) = string.split_once(src, around)
  let assert Ok(#(inner, _)) = string.split_once(around, text)
  let start = string.byte_size(before) + string.byte_size(inner)
  glance.Span(start, start + string.byte_size(text))
}

// The arguments recorded for the one resolved call `target` makes, in
// position order, with `target`'s parameters and the module's factories in
// scope.
fn call_arguments(src: String) -> List(types.CallArgument) {
  let #(function, context) = target_with_factories(src)
  let result = extract.extract_function_calls(function, context)
  let assert [call] = result.resolved
  let assert Ok(args) = dict.get(result.call_args, extract.span_key(call.span))
  list.sort(args, fn(a, b) { int.compare(a.position, b.position) })
}

pub fn argument_spans_cover_every_spelling_test() {
  let src =
    "import helper
pub fn target(cb) { helper.apply(first, times: 1 + 2, cb:) }"
  call_arguments(src)
  |> list.map(fn(arg) { arg.span })
  |> should.equal([
    span_of(src, "first"),
    span_of(src, "1 + 2"),
    span_of(src, "cb:"),
  ])
}

pub fn a_piped_argument_keeps_its_own_span_test() {
  let src =
    "import helper
pub fn target(xs) { xs |> helper.run(42) }"
  call_arguments(src)
  |> list.map(fn(arg) { #(arg.position, arg.span) })
  |> should.equal([
    #(0, span_within(src, "xs |>", "xs")),
    #(1, span_of(src, "42")),
  ])
}

pub fn a_construction_keeps_its_unlabelled_arguments_test() {
  let src =
    "import helper
pub type Mixed { Mixed(fn() -> Nil, keep: fn() -> Nil) }
fn loud() { Nil }
fn quiet() { Nil }
pub fn target() { helper.run(Mixed(loud, keep: quiet)) }"
  let construction = "Mixed(loud, keep: quiet)"
  let assert [arg] = call_arguments(src)
  arg.value
  |> should.equal(types.Constructed(
    fields: dict.from_list([
      #("keep", types.LocalRef("quiet", types.ModuleDefinition)),
    ]),
    components: [
      types.Component(
        span_within(src, construction, "loud"),
        types.LocalRef("loud", types.ModuleDefinition),
      ),
      types.Component(
        span_within(src, construction, "quiet"),
        types.LocalRef("quiet", types.ModuleDefinition),
      ),
    ],
    coverage: types.WholeValue,
  ))
}

pub fn an_all_positional_construction_keeps_every_argument_test() {
  let src =
    "import helper
pub type Pair { Pair(left: Int, right: fn() -> Nil) }
fn loud() { Nil }
pub fn target() { helper.run(Pair(1, loud)) }"
  let assert [arg] = call_arguments(src)
  let assert types.Constructed(fields:, components:, coverage:) = arg.value
  dict.to_list(fields)
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  |> should.equal([
    #("left", types.Composite([])),
    #("right", types.LocalRef("loud", types.ModuleDefinition)),
  ])
  components
  |> list.map(fn(component) { component.value })
  |> should.equal([
    types.Composite([]),
    types.LocalRef("loud", types.ModuleDefinition),
  ])
  coverage |> should.equal(types.WholeValue)
}

pub fn a_nested_construction_is_a_component_test() {
  let src =
    "import helper
pub type Inner { Inner(fn() -> Nil) }
pub type Outer { Outer(Inner) }
fn loud() { Nil }
pub fn target() { helper.run(Outer(Inner(loud))) }"
  let assert [arg] = call_arguments(src)
  let assert types.Constructed(components: [outer_component], ..) = arg.value
  outer_component.span |> should.equal(span_of(src, "Inner(loud)"))
  let assert types.Constructed(components: [inner_component], ..) =
    outer_component.value
  inner_component.value
  |> should.equal(types.LocalRef("loud", types.ModuleDefinition))
}

pub fn a_factory_with_a_fixed_field_is_a_partial_view_test() {
  let src =
    "import helper
pub type Config { Config(on_item: fn() -> Nil, name: String) }
fn make(f) { Config(on_item: f, name: \"fixed\") }
fn loud() { Nil }
pub fn target() { helper.run(make(loud)) }"
  let assert [arg] = call_arguments(src)
  let assert types.Constructed(fields:, components:, coverage:) = arg.value
  dict.to_list(fields)
  |> should.equal([#("on_item", types.LocalRef("loud", types.ModuleDefinition))])
  components
  |> should.equal([
    types.Component(
      span_within(src, "make(loud)", "loud"),
      types.LocalRef("loud", types.ModuleDefinition),
    ),
  ])
  coverage |> should.equal(types.PartialValue)
}

pub fn a_factory_wiring_every_field_is_the_whole_value_test() {
  let src =
    "import helper
pub type Config { Config(on_item: fn() -> Nil, name: String) }
fn make(f, n) { Config(on_item: f, name: n) }
fn loud() { Nil }
pub fn target() { helper.run(make(loud, \"x\")) }"
  let assert [arg] = call_arguments(src)
  let assert types.Constructed(coverage:, components:, ..) = arg.value
  coverage |> should.equal(types.WholeValue)
  list.length(components) |> should.equal(2)
}

pub fn a_record_update_keeps_its_base_and_replacements_test() {
  let src =
    "import helper
pub type Config { Config(on_item: fn() -> Nil, name: String) }
fn loud() { Nil }
pub fn target(base: Config) { helper.run(Config(..base, on_item: loud)) }"
  let assert [arg] = call_arguments(src)
  let assert types.Updated(base:, fields:, components:) = arg.value
  base
  |> should.equal(types.LocalRef(
    "base",
    types.LexicalBinding(span_of(src, "pub fn target").start),
  ))
  dict.to_list(fields)
  |> should.equal([#("on_item", types.LocalRef("loud", types.ModuleDefinition))])
  components
  |> should.equal([
    types.Component(
      span_within(src, "..base", "base"),
      types.LocalRef(
        "base",
        types.LexicalBinding(span_of(src, "pub fn target").start),
      ),
    ),
    types.Component(
      span_within(src, "on_item: loud", "loud"),
      types.LocalRef("loud", types.ModuleDefinition),
    ),
  ])
}

pub fn list_and_tuple_literals_keep_their_elements_test() {
  let src =
    "import helper
fn loud() { Nil }
pub fn target(rest) { helper.run([loud, ..rest], #(1, loud)) }"
  let assert [list_arg, tuple_arg] = call_arguments(src)
  list_arg.value
  |> should.equal(
    types.Composite([
      types.Component(
        span_within(src, "[loud, ..rest]", "loud"),
        types.LocalRef("loud", types.ModuleDefinition),
      ),
      types.Component(
        span_within(src, "..rest]", "rest"),
        types.LocalRef(
          "rest",
          types.LexicalBinding(span_of(src, "pub fn target").start),
        ),
      ),
    ]),
  )
  let assert types.Composite([first, second]) = tuple_arg.value
  first.value |> should.equal(types.Composite([]))
  second.value |> should.equal(types.LocalRef("loud", types.ModuleDefinition))
}

pub fn a_let_bound_literal_keeps_its_elements_test() {
  let src =
    "import helper
fn loud() { Nil }
pub fn target() {
  let fs = [loud]
  helper.run(fs)
}"
  let assert [arg] = call_arguments(src)
  arg.value
  |> should.equal(
    types.Composite([
      types.Component(
        span_within(src, "[loud]", "loud"),
        types.LocalRef("loud", types.ModuleDefinition),
      ),
    ]),
  )
}

// A shorthand field of a record update has no span of its own.
pub fn a_shorthand_update_field_has_no_site_test() {
  let src =
    "import helper
pub type Duo { Duo(a: Int, b: fn() -> Nil) }
fn loud() { Nil }
pub fn target(value: Duo) {
  let b = loud
  helper.run(Duo(..value, b:))
}"
  let assert [arg] = call_arguments(src)
  let assert types.Updated(components:, ..) = arg.value
  components
  |> list.map(fn(component) { component.span })
  |> list.contains(extract.no_site)
  |> should.be_true()
  components
  |> list.map(fn(component) { component.span })
  |> list.contains(glance.Span(0, 0))
  |> should.be_false()
}
