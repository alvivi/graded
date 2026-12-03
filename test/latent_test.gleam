// What a value carries and what a callback costs, read over constructed data:
// a resolver that answers from tables stands in for the checker, so every rule
// is exercised without the grammar or a call site.

import girard
import glance
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import gleeunit/should
import graded/internal/effect_term
import graded/internal/extract
import graded/internal/latent.{Carries, FunctionFree}
import graded/internal/typedefs
import graded/internal/types.{
  type ArgumentValue, type EffectTerm, CallbackKind, NonCallbackKind, ParamBound,
  QualifiedName, TAbs, TApp, TLabels, TUnion, TVar, UnknownKind,
}

// The stand-in resolver

fn span(n: Int) -> glance.Span {
  glance.Span(n, n + 1)
}

fn named(module: String, name: String, arguments: List(girard.Type)) {
  girard.Named(module:, name:, arguments:)
}

fn nil_type() -> girard.Type {
  named("gleam", "Nil", [])
}

fn int_type() -> girard.Type {
  named("gleam", "Int", [])
}

fn thunk() -> girard.Type {
  girard.Fn([], nil_type())
}

fn labels(names: List(String)) -> types.EffectTerm {
  TLabels(set.from_list(names))
}

fn stdout() -> latent.Latent {
  Carries(labels(["Stdout"]))
}

fn loud() -> ArgumentValue {
  types.FunctionRef(QualifiedName("app", "loud"))
}

fn quiet() -> ArgumentValue {
  types.FunctionRef(QualifiedName("app", "quiet"))
}

fn outer() -> ArgumentValue {
  types.FunctionRef(QualifiedName("app", "outer"))
}

type Tables {
  Tables(
    types: dict.Dict(glance.Span, girard.Type),
    lifts: List(#(ArgumentValue, types.EffectTerm)),
    groundings: List(#(ArgumentValue, latent.Grounding)),
    contracts: dict.Dict(types.QualifiedName, latent.CalleeContract),
    constants: dict.Dict(types.QualifiedName, latent.Latent),
    containers: typedefs.Containers,
    type_registry: typedefs.TypeRegistry,
  )
}

fn tables() -> Tables {
  Tables(
    types: dict.new(),
    lifts: [
      #(loud(), labels(["Stdout"])),
      #(quiet(), effect_term.pure()),
      #(outer(), effect_term.pure()),
    ],
    groundings: [],
    contracts: dict.new(),
    constants: dict.new(),
    containers: set.new(),
    type_registry: typedefs.empty(),
  )
}

fn typed(tables: Tables, at: glance.Span, type_: girard.Type) -> Tables {
  Tables(..tables, types: dict.insert(tables.types, at, type_))
}

// An operator applied to `arguments` in order: a binder past the ones stated
// receives `[Unknown]`, and only the binders its body names contribute.
fn applied_operator(
  operator: EffectTerm,
  arguments: List(EffectTerm),
) -> EffectTerm {
  let operator = effect_term.normalize(operator)
  case operator, arguments {
    TAbs(..), [argument, ..rest] ->
      applied_operator(TApp(operator, argument), rest)
    TAbs(..), [] -> applied_operator(TApp(operator, effect_term.unknown()), [])
    TUnion(members), _ ->
      case list.any(members, effect_term.is_abstraction) {
        True ->
          effect_term.normalize(
            TUnion(list.map(members, applied_operator(_, arguments))),
          )
        False -> operator
      }
    _, _ -> operator
  }
}

fn resolver(tables: Tables) -> latent.Resolver(Nil) {
  latent.Resolver(
    types_at: fn(at) { [dict.get(tables.types, at) |> option.from_result] },
    shapes: typedefs.shapes(tables.type_registry, tables.containers),
    shape_memo: fn(_memo) { dict.new() },
    with_shape_memo: fn(memo, _shapes) { memo },
    lift_operator: fn(value, _positions, memo) {
      #(
        lookup(tables.lifts, value) |> option.unwrap(effect_term.unknown()),
        memo,
      )
    },
    ground: fn(value) {
      lookup(tables.groundings, value) |> option.unwrap(latent.Ungrounded)
    },
    callable: fn(value, _at, positions, result_free, memo) {
      let cost = case lookup(tables.lifts, value) {
        Some(operator) ->
          applied_operator(
            operator,
            option.unwrap(positions, []) |> list.map(latent.to_term),
          )
        None -> effect_term.unknown()
      }
      let result = case result_free {
        True -> FunctionFree
        False -> latent.unknown()
      }
      #(latent.Callback(cost:, result:), memo)
    },
    contract: fn(callee, memo) {
      #(dict.get(tables.contracts, callee) |> option.from_result, memo)
    },
    match: fn(_callee, name, args) {
      list.find(args, fn(arg) { arg.label == Some(name) }) |> option.from_result
    },
    constant: fn(name) {
      dict.get(tables.constants, name) |> option.from_result
    },
  )
}

fn lookup(pairs: List(#(ArgumentValue, a)), value: ArgumentValue) -> Option(a) {
  list.find(pairs, fn(pair) { pair.0 == value })
  |> option.from_result
  |> option.map(fn(pair) { pair.1 })
}

fn latent_of(
  tables: Tables,
  value: ArgumentValue,
  at: glance.Span,
) -> latent.Latent {
  latent.argument_latent(value, at, resolver(tables), Nil).0
}

fn closure(params: List(String), marker: Int) -> ArgumentValue {
  // The body only tells two closures apart; the stand-in reads nothing of it.
  types.Closure(params:, captures: [], body: [
    glance.Expression(glance.Int(span(marker), "0")),
  ])
}

fn argument(label: String, value: ArgumentValue, at: glance.Span) {
  types.CallArgument(position: 0, label: Some(label), value:, span: at)
}

fn parameter(name: String, variable: String, kind: types.BoundKind) {
  latent.ContractParameter(
    bound: ParamBound(name, TVar(variable)),
    kind:,
    operator_positions: None,
  )
}

// The tiers, in precedence order

// Two ground effect sets join to their union, the empty set and `Unknown`
// included.
pub fn ground_carried_effects_join_to_their_union_test() {
  latent.escape(latent.Callback(
    cost: labels(["Stdout"]),
    result: Carries(labels(["Unknown"])),
  ))
  |> should.equal(Carries(labels(["Stdout", "Unknown"])))
  latent.escape(latent.Callback(cost: labels([]), result: Carries(labels([]))))
  |> should.equal(Carries(labels([])))
}

pub fn a_function_free_shape_carries_nothing_test() {
  tables()
  |> typed(span(1), int_type())
  |> latent_of(types.OtherExpression, span(1))
  |> should.equal(FunctionFree)
}

pub fn a_composite_carries_every_component_test() {
  let tables =
    tables()
    |> typed(span(2), thunk())
    |> typed(span(3), thunk())
    |> typed(span(4), int_type())
  latent_of(
    tables,
    types.Composite([
      types.Component(span(2), loud()),
      types.Component(span(3), quiet()),
      types.Component(span(4), types.OtherExpression),
    ]),
    span(1),
  )
  |> should.equal(Carries(labels(["Stdout"])))
  // One component nothing bounds leaves the whole partly unknown.
  latent_of(
    tables,
    types.Composite([
      types.Component(span(2), loud()),
      types.Component(span(5), types.OtherExpression),
    ]),
    span(1),
  )
  |> should.equal(Carries(labels(["Stdout", "Unknown"])))
}

pub fn a_construction_is_bounded_only_when_whole_test() {
  let tables = tables() |> typed(span(2), thunk())
  let components = [types.Component(span(2), loud())]
  latent_of(
    tables,
    types.Constructed(dict.new(), components, types.WholeValue),
    span(1),
  )
  |> should.equal(stdout())
  latent_of(
    tables,
    types.Constructed(dict.new(), components, types.PartialValue),
    span(1),
  )
  |> should.equal(latent.unknown())
}

pub fn a_declared_result_carries_what_its_line_says_test() {
  let fresh = QualifiedName("app/ffi", "fresh")
  let declaring = fn(carries) {
    Tables(
      ..tables(),
      contracts: dict.from_list([
        #(
          fresh,
          latent.CalleeContract(
            parameters: [],
            contract: types.LatentContract(..types.no_contract, carries:),
            reviewed: False,
          ),
        ),
      ]),
    )
  }
  let call = types.CallResult(fresh, [])
  // An external type and `Dynamic` prove nothing; the declaration does.
  [named("app/ffi", "Handle", []), named("gleam/dynamic", "Dynamic", [])]
  |> list.flat_map(fn(type_) {
    [
      declaring(Some(labels(["Stdout"])))
        |> typed(span(1), type_)
        |> latent_of(call, span(1)),
      declaring(Some(effect_term.pure()))
        |> typed(span(1), type_)
        |> latent_of(call, span(1)),
      declaring(None) |> typed(span(1), type_) |> latent_of(call, span(1)),
    ]
  })
  |> should.equal([
    stdout(),
    Carries(effect_term.pure()),
    latent.unknown(),
    stdout(),
    Carries(effect_term.pure()),
    latent.unknown(),
  ])
}

pub fn a_traced_value_carries_what_it_was_traced_to_test() {
  let call = types.CallResult(QualifiedName("app", "make"), [])
  let tables =
    Tables(..tables(), groundings: [
      #(
        call,
        latent.GroundedValue(
          types.Composite([types.Component(span(2), loud())]),
        ),
      ),
    ])
    |> typed(span(2), thunk())
  latent_of(tables, call, span(1)) |> should.equal(stdout())
}

pub fn a_described_constant_carries_what_the_audit_records_test() {
  let int_decoder =
    types.FunctionRef(QualifiedName("gleam/dynamic/decode", "int"))
  Tables(
    ..tables(),
    constants: dict.from_list([
      #(
        QualifiedName("gleam/dynamic/decode", "int"),
        Carries(effect_term.pure()),
      ),
    ]),
  )
  |> latent_of(int_decoder, span(1))
  |> should.equal(Carries(effect_term.pure()))
}

pub fn container_arguments_locate_positions_and_prove_nothing_test() {
  let assert Ok(dict_module) = glance.module("pub type Dict(key, value)")
  let tables =
    Tables(
      ..tables(),
      containers: set.from_list([#("gleam/dict", "Dict")]),
      type_registry: typedefs.from_module(
        "gleam/dict",
        dict_module,
        set.from_list(["erlang"]),
      ),
    )
  let parameter = types.LocalRef("handlers", types.LexicalBinding(0))
  tables
  |> typed(span(1), named("gleam/dict", "Dict", [int_type(), thunk()]))
  |> latent_of(parameter, span(1))
  |> should.equal(latent.unknown())
  tables
  |> typed(span(1), named("gleam/dict", "Dict", [int_type(), int_type()]))
  |> latent_of(parameter, span(1))
  |> should.equal(FunctionFree)
}

// One callback-resolution path

pub fn a_choice_resolves_every_option_before_joining_test() {
  let relayed = closure(["f"], 10)
  let ignoring = closure(["_"], 11)
  let returned = types.ReturnedOperator(QualifiedName("app", "pick"), [])
  let tables =
    Tables(..tables(), lifts: [
      #(relayed, TAbs("f", TVar("f"))),
      #(ignoring, TAbs("_", effect_term.pure())),
      #(returned, TAbs("g", labels(["Dom"]))),
      ..tables().lifts
    ])
  let resolve = fn(options) {
    latent.callable(
      types.Choice(options),
      span(1),
      Some([stdout()]),
      resolver(tables),
      Nil,
    ).0.cost
  }
  resolve([relayed, ignoring]) |> should.equal(labels(["Stdout"]))
  resolve([quiet(), returned]) |> should.equal(labels(["Dom"]))
  resolve([relayed, types.OtherExpression])
  |> should.equal(labels(["Stdout", "Unknown"]))
}

pub fn a_relay_through_a_choice_reaches_the_relayed_option_test() {
  // `list.each([loud], case flag { True -> fn(f) { f() } False -> fn(_) { Nil } })`
  let each = QualifiedName("gleam/list", "each")
  let relayed = closure(["f"], 10)
  let ignoring = closure(["_"], 11)
  let tables =
    Tables(
      ..tables(),
      lifts: [
        #(relayed, TAbs("f", TVar("f"))),
        #(ignoring, TAbs("_", effect_term.pure())),
        ..tables().lifts
      ],
      contracts: dict.from_list([
        #(
          each,
          latent.CalleeContract(
            parameters: [
              parameter("list", "l", NonCallbackKind),
              parameter("f", "f", CallbackKind),
            ],
            contract: types.LatentContract(
              runs: Some([]),
              relays: [types.Relay(callback: "f", positions: [Some("l")])],
              carries: None,
            ),
            reviewed: False,
          ),
        ),
      ]),
    )
    |> typed(span(2), thunk())
  let args = [
    argument(
      "list",
      types.Composite([types.Component(span(2), loud())]),
      span(1),
    ),
    argument("f", types.Choice([relayed, ignoring]), span(3)),
  ]
  let assert Ok(contract) = dict.get(tables.contracts, each)
  let #(bindings, Nil) =
    latent.bind_contract(each, contract, args, resolver(tables), Nil)
  dict.get(bindings, "f") |> should.equal(Ok(labels(["Stdout"])))
  dict.get(bindings, "l") |> should.equal(Ok(labels(["Stdout"])))
}

// What calling a returned function returns

pub fn a_result_holding_functions_is_unknown_unless_declared_test() {
  let make = QualifiedName("app", "make_record")
  let call = types.CallResult(make, [])
  let assert Ok(record) =
    glance.module("pub type Handlers { Handlers(run: fn() -> Nil) }")
  let base =
    Tables(
      ..tables(),
      type_registry: typedefs.from_module(
        "app",
        record,
        set.from_list(["erlang"]),
      ),
    )
    |> typed(span(1), named("app", "Handlers", []))
  latent_of(base, call, span(1)) |> should.equal(latent.unknown())
  Tables(
    ..base,
    contracts: dict.from_list([
      #(
        make,
        latent.CalleeContract(
          parameters: [],
          contract: types.LatentContract(
            ..types.no_contract,
            carries: Some(labels(["Stdout"])),
          ),
          reviewed: False,
        ),
      ),
    ]),
  )
  |> latent_of(call, span(1))
  |> should.equal(stdout())
}

// Shared variables

pub fn a_shared_variable_takes_the_join_of_every_argument_test() {
  let run_two = QualifiedName("app/ffi", "run_two")
  let contract =
    latent.CalleeContract(
      parameters: [
        parameter("left", "e", NonCallbackKind),
        parameter("right", "e", NonCallbackKind),
      ],
      contract: types.LatentContract(
        runs: Some(["e"]),
        relays: [],
        carries: Some(TVar("e")),
      ),
      reviewed: False,
    )
  let tables =
    Tables(..tables(), contracts: dict.from_list([#(run_two, contract)]))
    |> typed(span(1), thunk())
    |> typed(span(2), thunk())
  let bind = fn(args) {
    latent.bind_contract(run_two, contract, args, resolver(tables), Nil).0
    |> dict.get("e")
  }
  let left = argument("left", loud(), span(1))
  let right = argument("right", quiet(), span(2))
  let unknown_right = argument("right", types.OtherExpression, span(3))
  // Either order, and with a side nothing bounds.
  bind([left, right]) |> should.equal(Ok(labels(["Stdout"])))
  bind([right, left]) |> should.equal(Ok(labels(["Stdout"])))
  bind([unknown_right, left]) |> should.equal(Ok(labels(["Stdout", "Unknown"])))
  // The same join reaches `carries`.
  latent.call_carries(run_two, [right, left], resolver(tables), Nil).0
  |> should.equal(Some(stdout()))
  latent.call_carries(run_two, [left, unknown_right], resolver(tables), Nil).0
  |> should.equal(Some(Carries(labels(["Stdout", "Unknown"]))))
}

pub fn an_unknown_kind_carries_unknown_test() {
  let run = QualifiedName("app/ffi", "run_any")
  let contract =
    latent.CalleeContract(
      parameters: [parameter("x", "x", UnknownKind)],
      contract: types.LatentContract(
        ..types.no_contract,
        carries: Some(TVar("x")),
      ),
      reviewed: False,
    )
  let tables =
    Tables(..tables(), contracts: dict.from_list([#(run, contract)]))
    |> typed(span(1), thunk())
  latent.call_carries(
    run,
    [argument("x", quiet(), span(1))],
    resolver(tables),
    Nil,
  ).0
  |> should.equal(Some(latent.unknown()))
}

pub fn a_scalar_literal_carries_nothing_without_types_test() {
  // Extraction reads `1`, `1.0` and `"x"` as values with no components.
  latent_of(tables(), types.Composite([]), span(90))
  |> should.equal(FunctionFree)
}

// Values at a span no expression is written at are each read: none stands for
// another.
pub fn values_at_no_site_are_each_read_test() {
  latent_of(
    tables(),
    types.Composite([
      types.Component(extract.no_site, quiet()),
      types.Component(extract.no_site, loud()),
    ]),
    span(1),
  )
  |> should.equal(Carries(labels(["Stdout", "Unknown"])))
}

// The latent language, over a host that answers named functions from a table

fn form_host() -> latent.Host(Int) {
  latent.Host(
    apply_ref: fn(form, args, steps) {
      let assert latent.Ref(name:, ..) = form
      case name.function {
        "loud" -> #(labels(["Stdout"]), latent.Free, steps + 1)
        _ -> {
          let #(escaped, steps) =
            latent.deep(latent.Alt(args), form_host(), steps)
          #(escaped, latent.Unknown(None), steps + 1)
        }
      }
    },
    deep_ref: fn(form, steps) {
      let assert latent.Ref(name:, ..) = form
      case name.function {
        "loud" -> #(labels(["Stdout"]), steps + 1)
        _ -> #(effect_term.pure(), steps + 1)
      }
    },
    summary_ref: fn(name: types.QualifiedName, _free_result, steps) {
      let cost = case name.function {
        "loud" -> labels(["Stdout"])
        _ -> effect_term.pure()
      }
      #(latent.Summary([], cost, latent.Free), steps)
    },
    summary_var: fn(name) { latent.Summary([], TVar(name), latent.Free) },
    print_ref: fn(name: types.QualifiedName, _target, _positions, steps) {
      case name.function {
        "loud" -> #(labels(["Stdout"]), steps)
        _ -> #(effect_term.pure(), steps)
      }
    },
    apply_var: fn(name, _args, steps) { #(TVar(name), steps) },
    var_term: TVar,
    deep_var: TVar,
    spend: fn(steps, _) { steps },
    exhausted: fn(_) { False },
  )
}

fn ref(name: String) -> latent.Form {
  latent.Ref(QualifiedName("app", name), "erlang", False)
}

fn param(var: String, name: String, positions: List(Int)) -> latent.Parameter {
  latent.Parameter(var:, name:, position: 0, positions:, unbound: TVar(name))
}

// `fn(cb) { cb(); io.println(..) }`, returning what calling `cb` returns.
fn calls_back() -> latent.Form {
  latent.Closure(
    1,
    latent.Summary(
      [param("$cb", "cb", [])],
      TUnion([TVar("$cb"), labels(["Stdout"])]),
      latent.Applied(latent.Var("$cb"), []),
    ),
  )
}

pub fn a_join_keeps_callables_of_different_forms_apart_test() {
  latent.join(latent.Never, ref("loud")) |> should.equal(ref("loud"))
  latent.join(latent.Pending, latent.Free) |> should.equal(latent.Free)
  latent.join(ref("loud"), ref("quiet"))
  |> should.equal(latent.Alt([ref("loud"), ref("quiet")]))
  let views = latent.Views(Some(ref("loud")), None, None)
  latent.join(views, latent.Views(None, Some(latent.Free), None))
  |> should.equal(
    latent.Alt([views, latent.Views(None, Some(latent.Free), None)]),
  )
  // Past the join bound, named functions and parameters collapse in lockstep
  // through their summaries, and every other member is bounded by its deep
  // charge.
  let wide = fn(member) {
    list.repeat(Nil, latent.join_bound)
    |> list.index_map(fn(_, n) { member(int.to_string(n)) })
    |> list.prepend(ref("loud"))
    |> latent.join_all
    |> latent.collapse(form_host(), 0)
  }
  let loud =
    latent.Closure(-1, latent.Summary([], labels(["Stdout"]), latent.Free))
  wide(fn(n) { ref("quiet" <> n) }).0 |> should.equal(loud)
  let assert latent.Closure(-1, latent.Summary([], cost, _)) =
    wide(latent.Var).0
  effect_term.free_vars(cost) |> set.size |> should.equal(latent.join_bound)
  wide(fn(n) { latent.Applied(latent.Var(n), []) }).0
  |> should.equal(latent.Alt([loud, latent.Bounded(effect_term.unknown())]))
}

pub fn closures_join_in_lockstep_over_their_parameters_test() {
  let other =
    latent.Closure(
      2,
      latent.Summary([param("$k", "k", [])], TVar("$k"), latent.Free),
    )
  let assert latent.Closure(1, summary) = latent.join(calls_back(), other)
  summary.cost
  |> should.equal(
    effect_term.normalize(TUnion([labels(["Stdout"]), TVar("$cb")])),
  )
}

// A host whose state is the work left, out of work at none.
fn allowance_host() -> latent.Host(Int) {
  latent.Host(
    ..form_host(),
    spend: fn(left, units) { left - units },
    exhausted: fn(left) { left <= 0 },
  )
}

// A closure costing [Stdout] and returning nothing: on an allowance its own
// debit spends, it answers `[Unknown]`, never the cost it had no work left to
// state; with work to spare, `[Stdout]`.
pub fn an_application_past_its_allowance_answers_unknown_test() {
  let printing =
    latent.Closure(1, latent.Summary([], labels(["Stdout"]), latent.Free))
  let #(cost, result, _) = latent.apply(printing, [], allowance_host(), 3)
  #(cost, result)
  |> should.equal(#(effect_term.unknown(), latent.Unknown(None)))
  let #(cost, result, _) = latent.apply(printing, [], allowance_host(), 100)
  #(cost, result) |> should.equal(#(labels(["Stdout"]), latent.Free))
}

// Alternatives stop at the member that spends the allowance: the next one is
// never applied, and the answer is `[Unknown]`.
pub fn alternatives_stop_once_the_allowance_is_spent_test() {
  let heavy =
    latent.Closure(1, latent.Summary([], labels(["Stdout"]), nested(8)))
  let host =
    latent.Host(..allowance_host(), apply_ref: fn(_, _, _) {
      panic as "applied past the allowance"
    })
  let #(cost, result, _) =
    latent.apply(latent.Alt([heavy, ref("next")]), [], host, 6)
  #(cost, result)
  |> should.equal(#(effect_term.unknown(), latent.Unknown(None)))
}

// A collapse on an allowance its own debit spends reads `[Unknown]` and asks
// the host for no member's summary: 33 references on an allowance of two.
pub fn a_collapse_past_its_allowance_reads_no_summary_test() {
  let wide =
    latent.Alt(
      list.repeat(Nil, latent.join_bound + 1)
      |> list.index_map(fn(_, n) { ref("m" <> int.to_string(n)) }),
    )
  latent.collapse(wide, strict_host(), 2).0
  |> should.equal(latent.Unknown(None))
}

// Alternatives whose fold stops on the allowance are not collapsed, and an
// application entered with no work left neither sizes its arguments nor
// spends: 33 references, each applied to a result of its own, gather more
// alternatives than the join bound before the 34th spends the allowance.
pub fn no_host_call_follows_a_spent_allowance_test() {
  let members =
    list.repeat(Nil, latent.join_bound + 2)
    |> list.index_map(fn(_, n) { ref("m" <> int.to_string(n)) })
  latent.apply(latent.Alt(members), [], strict_host(), 68)
  |> should.equal(#(effect_term.unknown(), latent.Unknown(None), 0))
  latent.apply(ref("loud"), [ref("loud")], strict_host(), 0)
  |> should.equal(#(effect_term.unknown(), latent.Unknown(None), 0))
}

// Each slot keeps its own identity through a join and a collapse. A closure
// running its first callback, joined with one whose two parameters are both
// discards, still runs the first argument; a closure whose two parameters
// share one name, as `fn(f, f) -> [f]` writes, runs the second, as the name
// reads lexically. Below the collapse threshold the two join in lockstep;
// past it, among 32 discarding closures, they collapse.
pub fn each_slot_keeps_its_identity_through_a_join_test() {
  let slot = fn(var, name, position) {
    latent.Parameter(var:, name:, position:, positions: [], unbound: TVar(name))
  }
  let closure = fn(site, params, cost) {
    latent.Closure(site, latent.Summary(params, cost, latent.Free))
  }
  let discards = fn(site) {
    closure(site, [slot("_", "_", 0), slot("_", "_", 1)], effect_term.pure())
  }
  let first = closure(1, [slot("f", "f", 0), slot("g", "g", 1)], TVar("f"))
  let repeated = closure(2, [slot("f", "f", 0), slot("f", "f", 1)], TVar("f"))
  let cost = fn(form, args) {
    let #(cost, _, _) = latent.apply(form, args, form_host(), 0)
    cost
  }
  let wide = fn(member) {
    latent.Alt([
      member,
      ..list.repeat(Nil, latent.join_bound)
      |> list.index_map(fn(_, n) { discards(10 + n) })
    ])
  }
  let collapsed = fn(member) { latent.collapse(wide(member), form_host(), 0).0 }
  let loud_first = [ref("loud"), ref("quiet")]
  let loud_second = [ref("quiet"), ref("loud")]
  #(
    cost(latent.join(discards(3), first), loud_first),
    cost(latent.join(discards(3), repeated), loud_first),
    cost(latent.join(discards(3), repeated), loud_second),
    cost(collapsed(first), loud_first),
    cost(collapsed(repeated), loud_first),
    cost(collapsed(repeated), loud_second),
  )
  |> should.equal(#(
    labels(["Stdout"]),
    effect_term.pure(),
    labels(["Stdout"]),
    labels(["Stdout"]),
    effect_term.pure(),
    labels(["Stdout"]),
  ))
}

// No debit or reference print follows a spent allowance: a collapse entered
// with none left; one whose size leaves a single unit, which the first of its
// members' deep charges spends; and an application binding a parameter to two
// references, the first of whose prints spends the last unit.
pub fn no_debit_or_print_follows_a_spent_allowance_test() {
  let wide =
    latent.Alt(
      list.repeat(Nil, latent.join_bound + 1)
      |> list.index_map(fn(_, n) { latent.Bounded(labels([int.to_string(n)])) }),
    )
  latent.collapse(wide, strict_host(), 0)
  |> should.equal(#(latent.Unknown(None), 0))
  latent.collapse(wide, strict_host(), latent.size(wide) + 1).1
  |> should.equal(0)
  let closure =
    latent.Closure(
      0,
      latent.Summary([param("$a", "a", [])], effect_term.pure(), latent.Free),
    )
  latent.applied(
    closure,
    [latent.Alt([ref("one"), ref("two")])],
    strict_host(),
    1,
  )
  |> should.equal(#(effect_term.unknown(), latent.Unknown(None), 0))
}

// No variable is read past a spent allowance: an application binding a
// parameter to a reference and then a variable, the reference's print
// spending the last unit, and a print entered with none left, which reads
// `[Unknown]` even over a ground value.
pub fn no_variable_is_read_past_a_spent_allowance_test() {
  let host =
    latent.Host(..strict_host(), var_term: fn(_) {
      panic as "variable read past the allowance"
    })
  let closure =
    latent.Closure(
      0,
      latent.Summary([param("$a", "a", [])], effect_term.pure(), latent.Free),
    )
  latent.applied(
    closure,
    [latent.Alt([ref("one"), latent.Var("second")])],
    host,
    1,
  )
  |> should.equal(#(effect_term.unknown(), latent.Unknown(None), 0))
  latent.print(latent.Bounded(labels(["Stdout"])), [], host, 0)
  |> should.equal(#(effect_term.unknown(), 0))
}

// A reference whose print spends the last unit reads `[Unknown]`, never the
// operator the host printed with no work left: a reference printing as
// `[Stdout]`, printed on an allowance of one.
pub fn a_reference_printed_on_its_last_unit_reads_unknown_test() {
  let host =
    latent.Host(..strict_host(), print_ref: fn(_, _, _, left) {
      #(labels(["Stdout"]), left - 1)
    })
  latent.print(ref("first"), [], host, 1)
  |> should.equal(#(effect_term.unknown(), 0))
}

// An allowance host that refuses any debit, application, summary read or
// reference print once the allowance is spent; each reference it applies or
// prints costs one unit, and each it applies returns a reference of its own.
fn strict_host() -> latent.Host(Int) {
  let refuse = fn(left) {
    case left <= 0 {
      True -> panic as "host called past the allowance"
      False -> Nil
    }
  }
  latent.Host(
    ..allowance_host(),
    spend: fn(left, units) {
      refuse(left)
      left - units
    },
    apply_ref: fn(form, _, left) {
      refuse(left)
      let assert latent.Ref(name:, ..) = form
      #(effect_term.pure(), ref("r" <> name.function), left - 1)
    },
    summary_ref: fn(_, _, left) {
      refuse(left)
      #(latent.Summary([], effect_term.pure(), latent.Free), left)
    },
    print_ref: fn(_, _, _, left) {
      refuse(left)
      #(effect_term.pure(), left - 1)
    },
  )
}

// An argument nested `depth` closures deep around `loud`, each returning the
// one inside it.
fn nested(depth: Int) -> latent.Form {
  list.fold(list.repeat(Nil, depth), ref("loud"), fn(inner, _) {
    latent.Closure(1, latent.Summary([], effect_term.pure(), inner))
  })
}

// An application keeps an argument to the depth bound: `loud` just inside it
// is the identity's result, and just past it reads `[Unknown]`.
pub fn an_application_keeps_its_arguments_to_the_depth_bound_test() {
  let identity =
    latent.Closure(
      1,
      latent.Summary(
        [param("$x", "x", [])],
        effect_term.pure(),
        latent.Var("$x"),
      ),
    )
  let below = nested(latent.application_depth_bound - 1)
  latent.apply(identity, [below], form_host(), 0).1 |> should.equal(below)
  let above = nested(latent.application_depth_bound)
  let #(_, kept, steps) = latent.apply(identity, [above], form_host(), 0)
  kept |> should.not_equal(above)
  latent.deep(kept, form_host(), steps).0 |> should.equal(effect_term.unknown())
  latent.deep(below, form_host(), 0).0 |> should.equal(labels(["Stdout"]))
}

// Collapsing more call results than the join bound, one with no callable view:
// the callable view keeps every known callable beside `[Unknown]`.
pub fn a_collapsed_view_some_call_lacks_keeps_the_known_ones_test() {
  let known =
    list.map(
      int.range(from: 0, to: latent.join_bound, with: [], run: fn(acc, n) {
        [n, ..acc]
      }),
      fn(n) {
        latent.Views(
          callable: Some(ref("f" <> int.to_string(n))),
          carried: None,
          origin: None,
        )
      },
    )
  let lacking =
    latent.Views(callable: None, carried: Some(latent.Free), origin: None)
  let #(collapsed, _) =
    latent.collapse(latent.Alt([lacking, ..known]), form_host(), 0)
  let assert latent.Views(callable: Some(latent.Alt(members)), ..) = collapsed
  #(
    list.contains(members, ref("f0")),
    list.contains(members, latent.Unknown(None)),
    list.length(members),
  )
  |> should.equal(#(True, True, latent.join_bound + 1))
}

pub fn applying_a_closure_substitutes_its_parameters_test() {
  let #(cost, result, _) =
    latent.apply(calls_back(), [ref("loud")], form_host(), 0)
  cost |> should.equal(labels(["Stdout"]))
  result |> should.equal(latent.Applied(ref("loud"), []))
  // An argument left out reads `[Unknown]`.
  let #(cost, _, _) = latent.apply(calls_back(), [], form_host(), 0)
  effect_term.to_effect_set(cost)
  |> should.equal(types.from_labels(["Stdout", "Unknown"]))
}

pub fn an_alt_is_applied_member_by_member_test() {
  let #(cost, _, _) =
    latent.apply(
      latent.Alt([calls_back(), ref("loud")]),
      [ref("quiet")],
      form_host(),
      0,
    )
  cost |> should.equal(labels(["Stdout"]))
}

pub fn deep_reads_a_carried_view_before_a_callable_one_test() {
  let callable = latent.Views(Some(ref("loud")), None, None)
  latent.deep(callable, form_host(), 0).0 |> should.equal(labels(["Stdout"]))
  latent.deep(
    latent.Views(Some(ref("loud")), Some(latent.Free), None),
    form_host(),
    0,
  ).0
  |> should.equal(effect_term.pure())
  latent.deep(latent.Views(None, None, None), form_host(), 0).0
  |> should.equal(effect_term.unknown())
  effect_term.to_effect_set(latent.deep(calls_back(), form_host(), 0).0)
  |> should.equal(types.from_labels(["Stdout", "Unknown"]))
}

pub fn a_closure_prints_as_an_operator_over_its_callback_positions_test() {
  latent.print(calls_back(), [0], form_host(), 0).0
  |> should.equal(TAbs(
    "cb",
    effect_term.normalize(TUnion([labels(["Stdout"]), TVar("cb")])),
  ))
  latent.print(calls_back(), [], form_host(), 0).0
  |> should.equal(
    effect_term.normalize(TUnion([labels(["Stdout"]), TVar("cb")])),
  )
  latent.print(latent.Unknown(None), [0], form_host(), 0).0
  |> should.equal(effect_term.unknown())
}

// A printed operator spells each binder its body names apart from every
// other binder of its spine, a discarded spelling included: a closure whose
// two parameters are both spelled `_same`, the first named by its cost, and
// the join of an operator discarding both binders as `_same` with one whose
// body names its first binder. Each, applied to `[Stdout]` and then
// `[Stderr]`, costs the first.
pub fn a_printed_operator_spells_each_named_binder_apart_test() {
  let spelled = fn(var, position) {
    latent.Parameter(
      var:,
      name: "_same",
      position:,
      positions: [],
      unbound: TVar("_same"),
    )
  }
  let closure =
    latent.Closure(
      0,
      latent.Summary(
        [spelled("$a", 0), spelled("$b", 1)],
        TVar("$a"),
        latent.Free,
      ),
    )
  let printed = latent.print(closure, [0, 1], form_host(), 0).0
  let joined =
    latent.join_operators([
      TAbs("_same", TAbs("_same", effect_term.pure())),
      TAbs("_first", TAbs("_second", TVar("_first"))),
    ])
  let applied = fn(operator) {
    effect_term.normalize(types.TApp(
      types.TApp(operator, labels(["Stdout"])),
      labels(["Stderr"]),
    ))
  }
  #(printed, applied(printed), joined, applied(joined))
  |> should.equal(#(
    TAbs("_same0", TAbs("_same", TVar("_same0"))),
    labels(["Stdout"]),
    TAbs("_same", TAbs("_same0", TVar("_same"))),
    labels(["Stdout"]),
  ))
}

// A closure whose two parameters are both spelled `_h`, its cost naming the
// second, printed over the first alone: the second reads as the free `_h`,
// and the first, which its cost never names, is spelled apart from it, so the
// operator applied to `[Stdout]` costs `_h`.
pub fn a_projected_discard_is_spelled_apart_from_a_free_name_test() {
  let spelled = fn(var, position) {
    latent.Parameter(
      var:,
      name: "_h",
      position:,
      positions: [],
      unbound: TVar("_h"),
    )
  }
  let closure =
    latent.Closure(
      0,
      latent.Summary(
        [spelled("first", 0), spelled("second", 1)],
        TVar("second"),
        latent.Free,
      ),
    )
  let printed = latent.print(closure, [0], form_host(), 0).0
  #(printed, effect_term.normalize(types.TApp(printed, labels(["Stdout"]))))
  |> should.equal(#(TAbs("_h0", TVar("_h")), TVar("_h")))
}

// A closure printed over its first parameter, whose identity is `f0`, while
// the second, which its cost names, reads the free `f0` unbound: the first
// does not bind that `f0`, so the operator applied to `[Stdout]` costs `f0`.
pub fn a_projected_unbound_name_is_bound_by_no_kept_parameter_test() {
  let closure =
    latent.Closure(
      0,
      latent.Summary(
        [
          latent.Parameter(
            var: "f0",
            name: "f",
            position: 0,
            positions: [],
            unbound: TVar("f"),
          ),
          latent.Parameter(
            var: "carried",
            name: "f0",
            position: 1,
            positions: [],
            unbound: TVar("f0"),
          ),
        ],
        TVar("carried"),
        latent.Free,
      ),
    )
  let printed = latent.print(closure, [0], form_host(), 0).0
  #(printed, effect_term.normalize(types.TApp(printed, labels(["Stdout"]))))
  |> should.equal(#(TAbs("f", TVar("f0")), TVar("f0")))
}

// A closure whose parameters stand in order for want of placement binds
// them where it is applied to as many arguments as it has parameters, and is
// an unknown function at any other count, charging what it is handed. Joined
// with a placed closure, the two stay apart.
pub fn an_unplaced_closure_applies_only_at_its_own_arity_test() {
  let unplaced =
    latent.Closure(
      latent.unplaced_site,
      latent.Summary(
        [
          latent.Parameter(
            var: "cb",
            name: "cb",
            position: 0,
            positions: [],
            unbound: types.TVar("cb"),
          ),
        ],
        types.TVar("cb"),
        latent.Free,
      ),
    )
  let loud = latent.Bounded(labels(["Stdout"]))
  let quiet = latent.Bounded(labels(["Quiet"]))
  latent.apply(unplaced, [loud], form_host(), 0).0
  |> should.equal(labels(["Stdout"]))
  latent.apply(unplaced, [quiet, loud], form_host(), 0).0
  |> should.equal(
    effect_term.normalize(
      types.TUnion([effect_term.unknown(), labels(["Quiet", "Stdout"])]),
    ),
  )
  let placed =
    latent.Closure(7, latent.Summary([], effect_term.pure(), latent.Free))
  latent.join(placed, unplaced)
  |> should.equal(latent.Alt([placed, unplaced]))
}

// An unplaced closure keeps its own arity where it is joined or collapsed: a
// placed closure's parameter at the second position does not make it a
// closure of two, so applied to two arguments the join charges what the
// unplaced one alone charges; collapsed among more alternatives than the join
// bound, it reads `[Unknown]`, and the collapse charges the same.
pub fn a_join_keeps_an_unplaced_closures_arity_test() {
  let parameter = fn(name, position) {
    latent.Parameter(
      var: name,
      name:,
      position:,
      positions: [],
      unbound: types.TVar(name),
    )
  }
  let unplaced =
    latent.Closure(
      latent.unplaced_site,
      latent.Summary([parameter("f", 0)], types.TVar("f"), latent.Free),
    )
  let placed =
    latent.Closure(
      -1,
      latent.Summary([parameter("q", 1)], effect_term.pure(), latent.Free),
    )
  let args = [latent.Free, latent.Bounded(labels(["Stdout"]))]
  let alone = latent.apply(unplaced, args, form_host(), 0).0
  alone
  |> should.equal(
    effect_term.normalize(
      types.TUnion([effect_term.unknown(), labels(["Stdout"])]),
    ),
  )
  latent.apply(latent.join(unplaced, placed), args, form_host(), 0).0
  |> should.equal(alone)
  let many =
    list.repeat(Nil, latent.join_bound)
    |> list.index_map(fn(_, n) {
      latent.Closure(
        n,
        latent.Summary(
          [parameter("q" <> int.to_string(n), 1)],
          effect_term.pure(),
          latent.Free,
        ),
      )
    })
  let #(collapsed, _) =
    latent.collapse(latent.Alt([unplaced, ..many]), form_host(), 0)
  latent.apply(collapsed, args, form_host(), 0).0
  |> should.equal(alone)
}
