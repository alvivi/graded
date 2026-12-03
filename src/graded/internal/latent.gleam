// What a value carries: the latent effects of every function value reachable
// in it, and what a callback costs when the callee runs it.
//
// Every value is read by one precedence. A type proven to hold no function
// carries nothing. Otherwise evidence that bounds the whole value is used — a
// traced reference or closure, a literal or construction whose every component
// is bounded, a call whose winning line declares what its result carries, a
// value the checker traces through provenance or field resolution, a constant
// the audit describes. Anything else carries `[Unknown]`.
//
// The checker hands in what this module cannot compute alone — types, lifting,
// tracing, contracts — through a `Resolver`, together with its memo state, so
// this module imports no checker code.

import girard
import glance.{type Span}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import graded/internal/effect_term
import graded/internal/extract
import graded/internal/typedefs
import graded/internal/types.{
  type ArgumentValue, type BoundKind, type CallArgument, type EffectTerm,
  type LatentContract, type ParamBound, type QualifiedName, CallbackKind,
  NonCallbackKind, TAbs, TUnion, TVar, UnknownKind,
}

// Latents

// What a value carries. `FunctionFree` is proven: the value holds no function.
// `Carries` is an upper bound on the latent effects of every function value in
// it; it holds `Unknown` where part of the value is not known.
pub type Latent {
  FunctionFree
  Carries(term: EffectTerm)
}

pub fn unknown() -> Latent {
  Carries(effect_term.unknown())
}

// Two values together: `FunctionFree` is the unit.
fn join_latent(left: Latent, right: Latent) -> Latent {
  case left, right {
    FunctionFree, other | other, FunctionFree -> other
    Carries(types.TLabels(a)), Carries(types.TLabels(b)) ->
      Carries(types.TLabels(set.union(a, b)))
    Carries(a), Carries(b) -> Carries(effect_term.normalize(TUnion([a, b])))
  }
}

// The effect a latent charges where the value may run: nothing for a value
// holding no function.
pub fn to_term(latent: Latent) -> EffectTerm {
  case latent {
    FunctionFree -> effect_term.pure()
    Carries(term:) -> term
  }
}

// What a callback costs when it is run, kept apart from what its result
// carries: a contract may name either, and an unknown consumer may activate
// both.
pub type Callback {
  Callback(cost: EffectTerm, result: Latent)
}

// What a function value carries where something that may call it, and call
// what it returns, receives it.
pub fn escape(callback: Callback) -> Latent {
  join_latent(Carries(callback.cost), callback.result)
}

// The resolver

// What the checker traces a value to.
pub type Grounding {
  // The value the expression holds, to read on.
  GroundedValue(value: ArgumentValue)
  // A function value: lift it.
  GroundedFunction
  // What the value carries, stated directly: a parameter's bound.
  GroundedLatent(latent: Latent)
  // Nothing is known.
  Ungrounded
}

// One bound of a callee's contract with what the run knows of its parameter.
pub type ContractParameter {
  ContractParameter(
    bound: ParamBound,
    kind: BoundKind,
    // The callback positions of an operator parameter: what a callback
    // argument is lifted over when the term applies the bound's variable.
    operator_positions: Option(List(Int)),
  )
}

// What the winning line for a callee says about function values.
pub type CalleeContract {
  CalleeContract(
    parameters: List(ContractParameter),
    contract: LatentContract,
    // Whether the line is a reviewed catalog line, whose contract the review
    // vouches for whatever kind its parameters resolve to. A written line
    // promises nothing for a parameter of unknown kind.
    reviewed: Bool,
  )
}

pub type Resolver(memo) {
  Resolver(
    // girard's type of the expression written at a span, once for every
    // target that compiles it: `None` for one that typed nothing there.
    types_at: fn(Span) -> List(Option(girard.Type)),
    // Every type constructor's summary, solved once for the run.
    shapes: typedefs.Shapes,
    // The shapes read so far, kept in the checker's memo from one reading to
    // the next.
    shape_memo: fn(memo) -> ShapeMemo,
    with_shape_memo: fn(memo, ShapeMemo) -> memo,
    // A function value as an operator over an operator parameter's callback
    // positions.
    lift_operator: fn(ArgumentValue, List(Int), memo) -> #(EffectTerm, memo),
    // What the checker traces a value this module cannot read alone to.
    ground: fn(ArgumentValue) -> Grounding,
    // What a function value costs when it is run with its parameters
    // receiving `positions` (`None`: `[Unknown]` each), and what its result
    // carries — nothing where its return type is proven to hold no function.
    callable: fn(ArgumentValue, Span, Option(List(Latent)), Bool, memo) ->
      #(Callback, memo),
    // The winning line's contract for a callee, where it states one.
    contract: fn(QualifiedName, memo) -> #(Option(CalleeContract), memo),
    // The argument a callee's bound takes at a call.
    match: fn(QualifiedName, String, List(CallArgument)) -> Option(CallArgument),
    // What a constant the audit describes carries.
    constant: fn(QualifiedName) -> Option(Latent),
  )
}

// The part of the type at a span a shape is asked of.
pub type TypePart {
  WholeType
  // A function type's return.
  ReturnedType
}

// Shapes already read, by the span's start and end and the part asked of.
pub type ShapeMemo =
  Dict(#(Int, Int, TypePart), typedefs.Shape)

// How deep a value is read before what is left carries `[Unknown]`.
pub const depth_bound = 24

// How many values one reading reads before what is left carries `[Unknown]`.
const read_budget = 10_000

// What one reading threads: the checker's memo; what each value written at a
// site read to, by the site's span and the depth it was read at; and how many
// more values it may read.
//
// A value named in several places is held at each of them, and the sites
// inside it are the same wherever it is reached, so each of those is read once
// per depth however many paths reach it.
type Reading(memo) {
  Reading(memo: memo, sites: Dict(#(Int, Int, Int), Latent), budget: Int)
}

// Run a reading from a fresh state over `memo`.
fn read_with(
  memo: memo,
  read: fn(Reading(memo)) -> #(a, Reading(memo)),
) -> #(a, memo) {
  let #(result, reading) =
    read(Reading(memo:, sites: dict.new(), budget: read_budget))
  #(result, reading.memo)
}

// Run something that threads the checker's memo inside a reading.
fn with_memo(
  reading: Reading(memo),
  run: fn(memo) -> #(a, memo),
) -> #(a, Reading(memo)) {
  let #(result, memo) = run(reading.memo)
  #(result, Reading(..reading, memo:))
}

// Whether the reading may read one more value.
fn exhausted(reading: Reading(memo), depth: Int) -> Bool {
  depth > depth_bound || reading.budget <= 0
}

fn spend(reading: Reading(memo)) -> Reading(memo) {
  Reading(..reading, budget: reading.budget - 1)
}

// Argument values

// What the value written at `span` carries.
pub fn argument_latent(
  value: ArgumentValue,
  span: Span,
  resolver: Resolver(memo),
  memo: memo,
) -> #(Latent, memo) {
  read_with(memo, site_latent(value, span, resolver, _, 0))
}

// What the value written at `span` carries, from the reading's record of that
// site where it read it at this depth. A span no expression is
// written at names no site.
fn site_latent(
  value: ArgumentValue,
  span: Span,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Latent, Reading(memo)) {
  let key = #(span.start, span.end, depth)
  case span.start < 0, dict.get(reading.sites, key) {
    False, Ok(latent) -> #(latent, reading)
    True, _ -> value_latent(value, span, resolver, reading, depth)
    False, Error(Nil) -> {
      let #(latent, reading) =
        value_latent(value, span, resolver, reading, depth)
      #(
        latent,
        Reading(..reading, sites: dict.insert(reading.sites, key, latent)),
      )
    }
  }
}

fn value_latent(
  value: ArgumentValue,
  span: Span,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Latent, Reading(memo)) {
  use <- bool.guard(when: exhausted(reading, depth), return: #(
    unknown(),
    reading,
  ))
  case shape_at(span, WholeType, resolver, reading) {
    #(typedefs.NoArrows, reading) -> #(FunctionFree, reading)
    #(typedefs.HasArrows, reading) | #(typedefs.UnknownShape, reading) ->
      evidence(value, span, resolver, spend(reading), depth)
  }
}

// The shape of one part of the type girard gave the expression at `span`,
// read once per span and part for as long as the checker keeps its memo.
fn shape_at(
  span: Span,
  part: TypePart,
  resolver: Resolver(memo),
  reading: Reading(memo),
) -> #(typedefs.Shape, Reading(memo)) {
  let key = #(span.start, span.end, part)
  let memo = resolver.shape_memo(reading.memo)
  case dict.get(memo, key) {
    Ok(shape) -> #(shape, reading)
    Error(Nil) -> {
      let shape = joined_shape(resolver.types_at(span), part, resolver.shapes)
      let memo =
        resolver.with_shape_memo(reading.memo, dict.insert(memo, key, shape))
      #(shape, Reading(..reading, memo:))
    }
  }
}

// The join of one part's shape in every target's type, `UnknownShape` where
// no target types it.
pub fn joined_shape(
  types: List(Option(girard.Type)),
  part: TypePart,
  shapes: typedefs.Shapes,
) -> typedefs.Shape {
  case types {
    [] -> typedefs.UnknownShape
    _ ->
      list.fold_until(types, typedefs.NoArrows, fn(acc, type_) {
        case typedefs.join(acc, part_shape(type_, part, shapes)) {
          typedefs.UnknownShape -> list.Stop(typedefs.UnknownShape)
          joined -> list.Continue(joined)
        }
      })
  }
}

fn part_shape(
  type_: Option(girard.Type),
  part: TypePart,
  shapes: typedefs.Shapes,
) -> typedefs.Shape {
  case option.then(type_, type_part(_, part)) {
    Some(type_) -> typedefs.shape(type_, shapes)
    None -> typedefs.UnknownShape
  }
}

// girard's type of the expression at `span` where every target that compiles
// it typed it with the same outermost form: a function of one arity, a named
// type, a tuple or a variable. Read for that form alone.
fn type_at(resolver: Resolver(memo), span: Span) -> Option(girard.Type) {
  case resolver.types_at(span) {
    [Some(first), ..rest] ->
      case list.all(rest, fn(other) { same_form(Some(first), other) }) {
        True -> Some(first)
        False -> None
      }
    [] | [None, ..] -> None
  }
}

fn same_form(left: Option(girard.Type), right: Option(girard.Type)) -> Bool {
  case left, right {
    Some(girard.Fn(arguments: left, ..)), Some(girard.Fn(arguments: right, ..))
    -> list.length(left) == list.length(right)
    Some(girard.Named(..)), Some(girard.Named(..))
    | Some(girard.Tuple(..)), Some(girard.Tuple(..))
    | Some(girard.Var(..)), Some(girard.Var(..))
    -> True
    _, _ -> False
  }
}

fn type_part(type_: girard.Type, part: TypePart) -> Option(girard.Type) {
  case part, type_ {
    WholeType, _ -> Some(type_)
    ReturnedType, girard.Fn(return:, ..) -> Some(return)
    ReturnedType, _ -> None
  }
}

fn evidence(
  value: ArgumentValue,
  span: Span,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Latent, Reading(memo)) {
  let read = fn(value, span, reading) {
    value_latent(value, span, resolver, reading, depth + 1)
  }
  let read_site = fn(value, span, reading) {
    site_latent(value, span, resolver, reading, depth + 1)
  }
  case value {
    types.FunctionRef(name:) ->
      case resolver.constant(name) {
        Some(latent) -> #(latent, reading)
        None -> escaped_latent(value, span, resolver, reading)
      }
    types.Closure(..) | types.Capture(..) ->
      escaped_latent(value, span, resolver, reading)
    types.LocalRef(..) -> grounded(value, span, resolver, reading, depth)
    types.Choice(options:) -> read_all(options, span, read, reading)
    types.Composite(elements:) -> read_components(elements, read_site, reading)
    types.Constructed(components:, coverage: types.WholeValue, ..) ->
      read_components(components, read_site, reading)
    types.Constructed(coverage: types.PartialValue, ..) -> #(unknown(), reading)
    types.Updated(components:, ..) ->
      read_components(components, read_site, reading)
    types.CallResult(callee:, args:) | types.ReturnedOperator(callee:, args:) -> {
      let #(carried, reading) = carries_reading(callee, args, resolver, reading)
      case carried, type_at(resolver, span) {
        Some(latent), _ -> #(latent, reading)
        None, Some(girard.Fn(..)) ->
          escaped_latent(value, span, resolver, reading)
        None, _ -> grounded(value, span, resolver, reading, depth)
      }
    }
    types.ReceiverPath(..) -> grounded(value, span, resolver, reading, depth)
    // A constructor is a function whose result holds what it is given; one
    // typed as a named type or a tuple is a value holding nothing, and an
    // unresolved type establishes neither.
    types.ConstructorRef ->
      case type_at(resolver, span) {
        Some(girard.Fn(..)) | None ->
          escaped_latent(value, span, resolver, reading)
        Some(girard.Var(..)) -> #(unknown(), reading)
        Some(girard.Named(..)) | Some(girard.Tuple(..)) -> #(
          FunctionFree,
          reading,
        )
      }
    types.OtherExpression -> #(unknown(), reading)
  }
}

fn read_all(
  values: List(ArgumentValue),
  span: Span,
  read: fn(ArgumentValue, Span, Reading(memo)) -> #(Latent, Reading(memo)),
  reading: Reading(memo),
) -> #(Latent, Reading(memo)) {
  list.fold(values, #(FunctionFree, reading), fn(acc, value) {
    let #(latent, reading) = acc
    let #(next, reading) = read(value, span, reading)
    #(join_latent(latent, next), reading)
  })
}

fn read_components(
  components: List(types.Component),
  read: fn(ArgumentValue, Span, Reading(memo)) -> #(Latent, Reading(memo)),
  reading: Reading(memo),
) -> #(Latent, Reading(memo)) {
  list.fold(components, #(FunctionFree, reading), fn(acc, component) {
    let #(latent, reading) = acc
    let #(next, reading) = read(component.value, component.span, reading)
    #(join_latent(latent, next), reading)
  })
}

fn grounded(
  value: ArgumentValue,
  span: Span,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Latent, Reading(memo)) {
  let grounding = resolver.ground(value)
  case grounding {
    GroundedValue(value: traced) ->
      value_latent(traced, span, resolver, reading, depth + 1)
    GroundedFunction -> escaped_latent(value, span, resolver, reading)
    GroundedLatent(latent:) -> #(latent, reading)
    Ungrounded -> #(unknown(), reading)
  }
}

// Callbacks

// A function value reaching code that may call it, and call what it returns:
// its cost with every parameter it calls receiving `[Unknown]`, and what its
// result carries.
fn escaped_latent(
  value: ArgumentValue,
  span: Span,
  resolver: Resolver(memo),
  reading: Reading(memo),
) -> #(Latent, Reading(memo)) {
  let #(callback, reading) = callable_at(value, span, None, resolver, reading)
  #(escape(callback), reading)
}

// What a callback argument costs when the callee runs it, its parameters
// receiving `positions` — `None` where the callee says nothing of them, which
// gives every parameter the callback calls `[Unknown]` — and what its result
// carries.
pub fn callable(
  value: ArgumentValue,
  span: Span,
  positions: Option(List(Latent)),
  resolver: Resolver(memo),
  memo: memo,
) -> #(Callback, memo) {
  read_with(memo, callable_at(value, span, positions, resolver, _))
}

// A choice of callbacks is resolved option by option, each receiving the same
// parameters, and joined after; a closure parameter being read through costs
// what it receives; any other value is the checker's to answer.
fn callable_at(
  value: ArgumentValue,
  span: Span,
  positions: Option(List(Latent)),
  resolver: Resolver(memo),
  reading: Reading(memo),
) -> #(Callback, Reading(memo)) {
  use <- bool.guard(when: exhausted(reading, 0), return: #(
    Callback(cost: effect_term.unknown(), result: unknown()),
    reading,
  ))
  let reading = spend(reading)
  let #(returned, reading) = shape_at(span, ReturnedType, resolver, reading)
  let result_free = returned == typedefs.NoArrows
  case value {
    types.Choice(options:) ->
      list.fold(
        options,
        #(Callback(cost: effect_term.pure(), result: FunctionFree), reading),
        fn(acc, option) {
          let #(joined, reading) = acc
          let #(callback, reading) =
            callable_at(option, span, positions, resolver, reading)
          #(
            Callback(
              cost: effect_term.normalize(TUnion([joined.cost, callback.cost])),
              result: join_latent(joined.result, callback.result),
            ),
            reading,
          )
        },
      )
    types.FunctionRef(..)
    | types.LocalRef(..)
    | types.ConstructorRef
    | types.Closure(..)
    | types.Capture(..)
    | types.ReturnedOperator(..)
    | types.CallResult(..)
    | types.ReceiverPath(..)
    | types.Constructed(..)
    | types.Updated(..)
    | types.Composite(..)
    | types.OtherExpression ->
      with_memo(reading, resolver.callable(
        value,
        span,
        positions,
        result_free,
        _,
      ))
  }
}

// The name a capture's own parameter takes while its call is read: no Gleam
// identifier can spell it. It is bound at the capture's own start.
pub const capture_hole = "$hole"

// The arguments a capture calls its target with: the ones it was written with
// and its own parameter at the hole.
pub fn capture_arguments(value: ArgumentValue) -> List(CallArgument) {
  case value {
    types.Capture(span:, hole:, label:, arguments:, ..) ->
      [
        types.CallArgument(
          position: hole,
          label:,
          value: types.LocalRef(
            capture_hole,
            types.LexicalBinding(binder: span.start),
          ),
          span: extract.no_site,
        ),
        ..arguments
      ]
      |> list.sort(fn(left, right) {
        int.compare(left.position, right.position)
      })
    types.FunctionRef(..)
    | types.LocalRef(..)
    | types.ConstructorRef
    | types.Closure(..)
    | types.Choice(..)
    | types.ReturnedOperator(..)
    | types.CallResult(..)
    | types.ReceiverPath(..)
    | types.Constructed(..)
    | types.Updated(..)
    | types.Composite(..)
    | types.OtherExpression -> []
  }
}

// Contracts

// What a call's result carries, where the winning line for its callee
// declares it.
pub fn call_carries(
  callee: QualifiedName,
  args: List(CallArgument),
  resolver: Resolver(memo),
  memo: memo,
) -> #(Option(Latent), memo) {
  read_with(memo, carries_reading(callee, args, resolver, _))
}

fn carries_reading(
  callee: QualifiedName,
  args: List(CallArgument),
  resolver: Resolver(memo),
  reading: Reading(memo),
) -> #(Option(Latent), Reading(memo)) {
  let #(contract, reading) = with_memo(reading, resolver.contract(callee, _))
  case contract {
    None -> #(None, reading)
    Some(contract) ->
      case contract.contract.carries {
        None -> #(None, reading)
        Some(carried) -> {
          let #(bindings, reading) =
            contract_reading(callee, contract, args, resolver, reading)
          #(
            Some(
              Carries(effect_term.close(effect_term.subst(carried, bindings))),
            ),
            reading,
          )
        }
      }
  }
}

// The terms a contract's variables take at a call. A carried variable takes
// what its argument carries, a callback's variable what the callback costs
// with its parameters receiving what the line relays to them, and a
// callback's `.returns` what its result carries. A variable several bounds
// share takes the join of all of them. A variable whose argument is missing
// stays unbound.
pub fn bind_contract(
  callee: QualifiedName,
  contract: CalleeContract,
  args: List(CallArgument),
  resolver: Resolver(memo),
  memo: memo,
) -> #(Dict(String, EffectTerm), memo) {
  read_with(memo, contract_reading(callee, contract, args, resolver, _))
}

fn contract_reading(
  callee: QualifiedName,
  contract: CalleeContract,
  args: List(CallArgument),
  resolver: Resolver(memo),
  reading: Reading(memo),
) -> #(Dict(String, EffectTerm), Reading(memo)) {
  let #(carried, reading) =
    list.fold(contract.parameters, #(dict.new(), reading), fn(acc, parameter) {
      let #(bindings, reading) = acc
      case
        parameter.kind,
        contract.reviewed,
        resolver.match(callee, parameter.bound.name, args)
      {
        CallbackKind, _, _ | _, _, None -> #(bindings, reading)
        // A written line's parameter of unknown kind gets no promise: what it
        // carries reads unknown.
        UnknownKind, False, Some(_) -> #(
          bind_all(bindings, parameter.bound, effect_term.unknown()),
          reading,
        )
        NonCallbackKind, _, Some(arg) | UnknownKind, True, Some(arg) -> {
          let #(latent, reading) =
            site_latent(arg.value, arg.span, resolver, reading, 0)
          #(bind_all(bindings, parameter.bound, to_term(latent)), reading)
        }
      }
    })
  list.fold(contract.parameters, #(carried, reading), fn(acc, parameter) {
    let #(bindings, reading) = acc
    let variables = effect_term.free_vars(parameter.bound.effects)
    case
      parameter.kind,
      set.is_empty(variables),
      resolver.match(callee, parameter.bound.name, args)
    {
      CallbackKind, False, Some(arg) ->
        bind_callback(
          bindings,
          carried,
          parameter,
          arg,
          contract.contract.relays,
          resolver,
          reading,
        )
      // A ground bound answers for the whole callback.
      CallbackKind, True, _ | CallbackKind, _, None -> #(bindings, reading)
      NonCallbackKind, _, _ | UnknownKind, _, _ -> #(bindings, reading)
    }
  })
}

fn bind_callback(
  bindings: Dict(String, EffectTerm),
  carried: Dict(String, EffectTerm),
  parameter: ContractParameter,
  arg: CallArgument,
  relays: List(types.Relay),
  resolver: Resolver(memo),
  reading: Reading(memo),
) -> #(Dict(String, EffectTerm), Reading(memo)) {
  let variables = effect_term.free_vars(parameter.bound.effects)
  case parameter.operator_positions {
    // An operator bound applied in the term keeps its application.
    Some(positions) -> {
      let #(operator, reading) =
        with_memo(reading, resolver.lift_operator(arg.value, positions, _))
      #(bind_all(bindings, parameter.bound, operator), reading)
    }
    None -> {
      let positions =
        list.find(relays, fn(relay) { set.contains(variables, relay.callback) })
        |> option.from_result
        |> option.map(relayed_positions(_, carried))
      let #(callback, reading) =
        callable_at(arg.value, arg.span, positions, resolver, reading)
      let bindings = bind_all(bindings, parameter.bound, callback.cost)
      #(
        set.fold(variables, bindings, fn(bindings, variable) {
          insert_joined(
            bindings,
            variable <> types.returns_suffix,
            to_term(callback.result),
          )
        }),
        reading,
      )
    }
  }
}

// What each parameter of a relayed callback receives: the carried latent the
// relay maps to it, or `[Unknown]` at an unmapped position.
fn relayed_positions(
  relay: types.Relay,
  carried: Dict(String, EffectTerm),
) -> List(Latent) {
  list.map(relay.positions, fn(position) {
    case
      option.then(position, fn(variable) {
        dict.get(carried, variable) |> option.from_result
      })
    {
      Some(term) -> Carries(term)
      None -> unknown()
    }
  })
}

// Each free variable of `bound` bound to `term`, joined with what it is already
// bound to.
pub fn bind_all(
  bindings: Dict(String, EffectTerm),
  bound: ParamBound,
  term: EffectTerm,
) -> Dict(String, EffectTerm) {
  effect_term.free_vars(bound.effects)
  |> set.fold(bindings, fn(bindings, variable) {
    insert_joined(bindings, variable, term)
  })
}

// Bind `variable` to `term`, joined with what it is already bound to.
pub fn insert_joined(
  bindings: Dict(String, EffectTerm),
  variable: String,
  term: EffectTerm,
) -> Dict(String, EffectTerm) {
  dict.upsert(bindings, variable, fn(existing) {
    case existing {
      None -> term
      Some(existing) -> effect_term.normalize(TUnion([existing, term]))
    }
  })
}

// The latent language
//
// A form says what a value holds, for the function values in it; a summary says
// what calling a function costs and what its result holds, over its
// parameters. Costs are effect terms: a parameter's variable stands for the
// cost of calling it, and its operator applications for calling it with
// callbacks. What the language cannot compute alone — named functions, the
// parameters in scope — it reads through a `Host`, threading the host's state.

// What a value holds.
pub type Form {
  // Proven to hold no function value on every target the package is read on.
  Free
  // No value reaches here: the result of a function that never returns.
  Never
  // The provisional bottom inside a fixpoint, never left in a converged answer.
  Pending
  // A closure or capture, by the offset it is written at, with its summary.
  Closure(site: Int, summary: Summary)
  // A named function on one target, read from its summary or its line, and
  // whether what calling it returns is proven to hold no function.
  Ref(name: QualifiedName, target: String, free_result: Bool)
  // Callables of different forms, kept apart until they are applied.
  Alt(members: List(Form))
  // A call's result answered by a line: what applying it costs, and what it
  // carries, each where the line says, and the source that said it. Without
  // a callable view, applying it reads `[Unknown]`.
  Views(
    callable: Option(Form),
    carried: Option(Form),
    origin: Option(types.LookupOrigin),
  )
  // Every function value reachable in it, through positions and through the
  // results of applying them, costs at most `effect`.
  Bounded(effect: EffectTerm)
  // Nothing is known: bounded by `[Unknown]`.
  Unknown(reason: Option(types.UnknownReason))
  // A parameter's value.
  Var(name: String)
  // The result of applying a symbolic value.
  Applied(of: Form, args: List(Form))
}

// A summary's parameter: the variable its cost and result name it by, the
// spelling an operator binds it by, the position of its argument at a call,
// the callback positions of its own type, which that argument is read at, and
// what it reads in an operator that does not bind it.
pub type Parameter {
  Parameter(
    var: String,
    name: String,
    position: Int,
    positions: List(Int),
    unbound: EffectTerm,
  )
}

pub type Summary {
  Summary(params: List(Parameter), cost: EffectTerm, result: Form)
}

// What the language reads from outside.
pub type Host(state) {
  Host(
    // Applying a named function to argument values.
    apply_ref: fn(Form, List(Form), state) -> #(EffectTerm, Form, state),
    // What activating everything a named function holds can cost.
    deep_ref: fn(Form, state) -> #(EffectTerm, state),
    // A named function's summary, its line's operator stated as one where a
    // line answers for it, given whether what it returns holds no function.
    summary_ref: fn(QualifiedName, Bool, state) -> #(Summary, state),
    // A parameter's summary: calling it with the callbacks its operator shape
    // reads.
    summary_var: fn(String) -> Summary,
    // A named function as an operator over the callback positions given.
    print_ref: fn(QualifiedName, String, List(Int), state) ->
      #(EffectTerm, state),
    // Calling a parameter with arguments: the cost, by its operator shape.
    apply_var: fn(String, List(Form), state) -> #(EffectTerm, state),
    // A parameter as an operator: the term its bound in scope names.
    var_term: fn(String) -> EffectTerm,
    // What activating a parameter's value can cost.
    deep_var: fn(String) -> EffectTerm,
    // The state with `units` of work charged to the computation running now.
    spend: fn(state, Int) -> state,
    // Whether the computation running now has no work left.
    exhausted: fn(state) -> Bool,
  )
}

// How deep an argument value is kept at an application; deeper positions read
// `[Unknown]`.
pub const application_depth_bound = 12

// How many forms a value holds, for the work it costs to handle.
pub fn size(form: Form) -> Int {
  case form {
    Alt(members) -> list.fold(members, 1, fn(n, member) { n + size(member) })
    Views(callable:, carried:, ..) -> {
      let part = fn(form) { option.map(form, size) |> option.unwrap(0) }
      1 + part(callable) + part(carried)
    }
    Closure(summary:, ..) -> 1 + size(summary.result)
    Applied(of:, args:) ->
      list.fold(args, 1 + size(of), fn(n, arg) { n + size(arg) })
    Free | Never | Pending | Ref(..) | Bounded(_) | Unknown(_) | Var(_) -> 1
  }
}

// A value with every position past `depth` read as `[Unknown]`.
fn within(form: Form, depth: Int) -> Form {
  use <- bool.guard(when: depth <= 0, return: Unknown(None))
  let inner = within(_, depth - 1)
  case form {
    Alt(members) -> Alt(list.map(members, inner))
    Views(callable:, carried:, origin:) ->
      Views(option.map(callable, inner), option.map(carried, inner), origin)
    Closure(site:, summary:) ->
      Closure(site, Summary(..summary, result: inner(summary.result)))
    Applied(of:, args:) -> Applied(inner(of), list.map(args, inner))
    Free | Never | Pending | Ref(..) | Bounded(_) | Unknown(_) | Var(_) -> form
  }
}

// How many members one position holds before a join widens it.
pub const join_bound = 32

// The site of a closure whose parameters stand at the first positions in
// order for want of anything placing them: applied to as many arguments as it
// has parameters it binds them in order, and to any other count it is an
// unknown function.
pub const unplaced_site = -2

// The site of a closure a written operator states with one binder for each
// parameter of the function it describes, in order.
pub const written_site = -3

// Two values together. A value nothing reaches, or a provisional bottom, adds
// nothing; bounds join by union, closures in lockstep over their parameters
// where `in_lockstep` says so; callables of different forms, other closures,
// call results, and a value nothing is known of, are kept apart in an `Alt`,
// applied member by member, so a known member keeps its charge beside the
// unknown one.
pub fn join(left: Form, right: Form) -> Form {
  case left, right {
    Never, other | other, Never | Pending, other | other, Pending -> other
    Free, other | other, Free -> other
    Bounded(a), Bounded(b) -> Bounded(effect_term.normalize(TUnion([a, b])))
    Closure(site:, summary: a), Closure(site: other, summary: b) ->
      case in_lockstep(site, a, other, b) {
        True -> Closure(site:, summary: joined_summary(a, b))
        False -> alternatives([left, right])
      }
    Closure(..), _
    | Ref(..), _
    | Alt(_), _
    | Views(..), _
    | Bounded(_), _
    | Var(_), _
    | Applied(..), _
    | Unknown(_), _
    -> alternatives([left, right])
  }
}

// Whether two closures join in lockstep: neither is unplaced, or both are
// over as many parameters.
fn in_lockstep(site: Int, a: Summary, other: Int, b: Summary) -> Bool {
  case site == unplaced_site, other == unplaced_site {
    False, False -> True
    True, True -> list.length(a.params) == list.length(b.params)
    True, False | False, True -> False
  }
}

// Whether two values are the same, alternatives compared whatever their
// order.
pub fn agree(left: Form, right: Form) -> Bool {
  case left, right {
    Alt(a), Alt(b) -> set.from_list(a) == set.from_list(b)
    _, _ -> left == right
  }
}

// A converged value: a provisional bottom left anywhere in it is a value
// nothing reaches.
pub fn converged(form: Form) -> Form {
  case form {
    Pending -> Never
    Alt(members) ->
      case
        list.map(members, converged)
        |> list.filter(fn(member) { member != Never })
      {
        [] -> Never
        kept -> alternatives(kept)
      }
    Views(callable:, carried:, origin:) ->
      Views(
        option.map(callable, converged),
        option.map(carried, converged),
        origin,
      )
    Closure(site:, summary:) ->
      Closure(site, Summary(..summary, result: converged(summary.result)))
    Applied(of:, args:) -> Applied(converged(of), list.map(args, converged))
    Free | Never | Ref(..) | Bounded(_) | Unknown(_) | Var(_) -> form
  }
}

// The join of every value in `forms`.
pub fn join_all(forms: List(Form)) -> Form {
  list.fold(forms, Never, join)
}

// Members flattened and deduplicated; one member is itself.
fn alternatives(forms: List(Form)) -> Form {
  let members =
    list.flat_map(forms, fn(form) {
      case form {
        Alt(members) -> members
        Free
        | Never
        | Pending
        | Closure(..)
        | Ref(..)
        | Views(..)
        | Bounded(_)
        | Unknown(_)
        | Var(_)
        | Applied(..) -> [form]
      }
    })
    |> list.unique
  case members {
    [single] -> single
    _ -> Alt(members)
  }
}

// An `Alt` holding more than the join bound of members collapsed into one
// value that covers every use of each: callables in lockstep through their
// summaries, call results view by view, a view some member lacks reading
// `[Unknown]`, an unplaced closure reading `[Unknown]`, and every other member
// bounded by its deep charge. A collapse with no work left reads `[Unknown]`.
pub fn collapse(form: Form, host: Host(state), state: state) -> #(Form, state) {
  case form {
    Alt(members) ->
      case list.length(members) > join_bound {
        True -> collapsed(members, host, state)
        False -> #(form, state)
      }
    Free
    | Never
    | Pending
    | Closure(..)
    | Ref(..)
    | Views(..)
    | Bounded(_)
    | Unknown(_)
    | Var(_)
    | Applied(..) -> #(form, state)
  }
}

fn collapsed(
  members: List(Form),
  host: Host(state),
  state: state,
) -> #(Form, state) {
  use <- bool.guard(when: host.exhausted(state), return: #(Unknown(None), state))
  let state = host.spend(state, size(Alt(members)))
  use <- bool.guard(when: host.exhausted(state), return: #(Unknown(None), state))
  let #(callables, calls, others, state) =
    list.fold_until(members, #([], [], [], state), fn(acc, member) {
      case host.exhausted(acc.3) {
        True -> list.Stop(acc)
        False -> list.Continue(sort_member(acc, member, host))
      }
    })
  use <- bool.guard(when: host.exhausted(state), return: #(Unknown(None), state))
  let #(callable, state) =
    collapsed_view(list.map(calls, fn(c) { c.0 }), host, state)
  let #(carried, state) =
    collapsed_view(list.map(calls, fn(c) { c.1 }), host, state)
  let #(effect, state) = deep_all(others, host, state)
  #(
    join_all([
      case callables {
        [first, ..rest] -> Closure(-1, list.fold(rest, first, joined_summary))
        [] -> Never
      },
      case calls {
        [] -> Never
        [_, ..] -> Views(callable:, carried:, origin: None)
      },
      case others {
        [] -> Never
        [_, ..] -> Bounded(effect)
      },
    ]),
    state,
  )
}

// One member of a collapsing `Alt` filed as a callable's summary, a call's
// views, or another form.
fn sort_member(
  acc: #(List(Summary), List(#(Option(Form), Option(Form))), List(Form), state),
  member: Form,
  host: Host(state),
) -> #(List(Summary), List(#(Option(Form), Option(Form))), List(Form), state) {
  let #(callables, calls, others, state) = acc
  case member {
    Closure(site:, ..) if site == unplaced_site -> #(
      callables,
      calls,
      [Unknown(None), ..others],
      state,
    )
    Closure(summary:, ..) -> #([summary, ..callables], calls, others, state)
    Ref(name:, free_result:, ..) -> {
      let #(summary, state) = host.summary_ref(name, free_result, state)
      #([summary, ..callables], calls, others, state)
    }
    Var(name) -> #([host.summary_var(name), ..callables], calls, others, state)
    Views(callable:, carried:, ..) -> #(
      callables,
      [#(callable, carried), ..calls],
      others,
      state,
    )
    Free | Never | Pending | Alt(_) | Bounded(_) | Unknown(_) | Applied(..) -> #(
      callables,
      calls,
      [member, ..others],
      state,
    )
  }
}

// One view of the collapsed calls: absent where no call holds it, else the
// collapsed join of every call's, joined with `[Unknown]` where some call lacks
// it.
fn collapsed_view(
  views: List(Option(Form)),
  host: Host(state),
  state: state,
) -> #(Option(Form), state) {
  case option.values(views) {
    [] -> #(None, state)
    held -> {
      let #(joined, state) = collapse(join_all(held), host, state)
      case option.all(views) {
        Some(_) -> #(Some(joined), state)
        None -> #(Some(join(joined, Unknown(None))), state)
      }
    }
  }
}

// Two summaries joined in lockstep: each of the second's parameters renamed to
// the first's at its position, or to a fresh variable where the first has none
// there, the costs unioned and the results joined. Each of the first's
// parameters keeps an identity of its own, and a discarded spelling gives way
// to the second's at its position.
fn joined_summary(a: Summary, b: Summary) -> Summary {
  let avoid =
    list.append(a.params, b.params)
    |> list.map(fn(param) { param.var })
    |> set.from_list
  let #(a, avoid) = distinct_params(a, b, avoid)
  let #(extra, renamed) =
    list.fold(b.params, #([], empty_bindings()), fn(acc, theirs) {
      let #(extra, Bindings(forms:, terms:)) = acc
      let #(var, extra) = case
        list.find(a.params, fn(mine) { mine.position == theirs.position })
      {
        Ok(mine) -> #(mine.var, extra)
        Error(Nil) -> {
          let var = effect_term.fresh(theirs.var, avoid)
          #(var, [Parameter(..theirs, var:), ..extra])
        }
      }
      #(
        extra,
        Bindings(
          dict.insert(forms, theirs.var, Var(var)),
          dict.insert(terms, theirs.var, TVar(var)),
        ),
      )
    })
  Summary(
    params: list.append(a.params, list.reverse(extra)),
    cost: effect_term.normalize(
      TUnion([a.cost, effect_term.subst(b.cost, renamed.terms)]),
    ),
    result: join(a.result, substitute(b.result, renamed)),
  )
}

// A summary whose parameters each have an identity of their own: one sharing
// its variable with a later parameter, which the body's references name, takes
// a fresh one. A parameter spelled as a discard takes the spelling `other`
// gives its position, where that is no discard.
fn distinct_params(
  summary: Summary,
  other: Summary,
  avoid: set.Set(String),
) -> #(Summary, set.Set(String)) {
  let #(avoid, params) =
    list.map_fold(
      list.index_map(summary.params, fn(param, index) { #(param, index) }),
      avoid,
      fn(avoid, entry) {
        let #(param, index) = entry
        let spelled = case
          string.starts_with(param.name, "_"),
          list.find(other.params, fn(theirs) {
            theirs.position == param.position
          })
        {
          True, Ok(theirs) ->
            case string.starts_with(theirs.name, "_") {
              True -> param
              False ->
                Parameter(..param, name: theirs.name, unbound: theirs.unbound)
            }
          True, Error(Nil) | False, _ -> param
        }
        let shadowed =
          list.drop(summary.params, index + 1)
          |> list.any(fn(later) { later.var == param.var })
        case shadowed {
          False -> #(avoid, spelled)
          True -> {
            let var = effect_term.fresh(param.var, avoid)
            #(set.insert(avoid, var), Parameter(..spelled, var:))
          }
        }
      },
    )
  #(Summary(..summary, params:), avoid)
}

// What parameters stand for at one application: each one's value, and the
// term an argument contributes where a cost names it.
type Bindings {
  Bindings(forms: Dict(String, Form), terms: Dict(String, EffectTerm))
}

fn empty_bindings() -> Bindings {
  Bindings(forms: dict.new(), terms: dict.new())
}

// A value with each bound parameter replaced. A closure's own parameters
// shadow what they spell.
fn substitute(form: Form, bindings: Bindings) -> Form {
  case form {
    Var(name) -> dict.get(bindings.forms, name) |> result.unwrap(form)
    Applied(of:, args:) ->
      Applied(substitute(of, bindings), list.map(args, substitute(_, bindings)))
    Closure(site:, summary:) -> {
      let vars = list.map(summary.params, fn(param) { param.var })
      let inner =
        Bindings(
          forms: dict.drop(bindings.forms, vars),
          terms: dict.drop(bindings.terms, vars),
        )
      Closure(
        site:,
        summary: Summary(
          params: summary.params,
          cost: effect_term.normalize(effect_term.subst(
            summary.cost,
            inner.terms,
          )),
          result: substitute(summary.result, inner),
        ),
      )
    }
    Alt(members) -> join_all(list.map(members, substitute(_, bindings)))
    Views(callable:, carried:, origin:) ->
      Views(
        option.map(callable, substitute(_, bindings)),
        option.map(carried, substitute(_, bindings)),
        origin,
      )
    Bounded(effect) ->
      Bounded(effect_term.normalize(effect_term.subst(effect, bindings.terms)))
    Free | Never | Pending | Unknown(_) | Ref(..) -> form
  }
}

// What applying a value to `args` costs, and what the application yields.
// The arguments are kept to the depth bound, and the application's work is
// charged to the computation running now: an application with none left reads
// `[Unknown]`.
pub fn apply(
  form: Form,
  args: List(Form),
  host: Host(state),
  state: state,
) -> #(EffectTerm, Form, state) {
  use <- bool.guard(when: host.exhausted(state), return: out_of_work(state))
  let args = list.map(args, within(_, application_depth_bound))
  let state =
    host.spend(state, list.fold(args, 1, fn(n, arg) { n + size(arg) }))
  applied(form, args, host, state)
}

// What applying a value to arguments already kept and charged for costs, and
// what it yields: `[Unknown]` where the computation has no work left before
// the application or after it.
pub fn applied(
  form: Form,
  args: List(Form),
  host: Host(state),
  state: state,
) -> #(EffectTerm, Form, state) {
  use <- bool.guard(when: host.exhausted(state), return: out_of_work(state))
  let #(cost, result, state) = applied_form(form, args, host, state)
  case host.exhausted(state) {
    True -> out_of_work(state)
    False -> #(cost, result, state)
  }
}

// An application past the work its computation is allowed.
fn out_of_work(state: state) -> #(EffectTerm, Form, state) {
  #(effect_term.unknown(), Unknown(None), state)
}

fn applied_form(
  form: Form,
  args: List(Form),
  host: Host(state),
  state: state,
) -> #(EffectTerm, Form, state) {
  case form {
    Closure(site:, summary:) -> {
      use <- bool.lazy_guard(
        when: site == unplaced_site
          && list.length(args) != list.length(summary.params),
        return: fn() { applied_form(Unknown(None), args, host, state) },
      )
      let #(bindings, state) = bind(summary.params, args, host, state)
      use <- bool.guard(when: host.exhausted(state), return: out_of_work(state))
      let state =
        host.spend(state, size(summary.result) + effect_term.size(summary.cost))
      use <- bool.guard(when: host.exhausted(state), return: out_of_work(state))
      #(
        applied_cost(summary, bindings),
        substitute(summary.result, bindings),
        state,
      )
    }
    Ref(..) -> host.apply_ref(form, args, state)
    Alt(members) -> {
      let #(cost, result, state) =
        list.fold_until(
          members,
          #(effect_term.pure(), Never, state),
          fn(acc, member) {
            let #(cost, result, state) = acc
            let #(more, next, state) = apply(member, args, host, state)
            let acc = #(
              effect_term.normalize(TUnion([cost, more])),
              join(result, next),
              state,
            )
            case host.exhausted(state) {
              True -> list.Stop(acc)
              False -> list.Continue(acc)
            }
          },
        )
      use <- bool.guard(when: host.exhausted(state), return: out_of_work(state))
      let #(result, state) = collapse(result, host, state)
      #(cost, result, state)
    }
    Views(callable: Some(callable), ..) -> applied(callable, args, host, state)
    Bounded(effect) -> {
      let #(escaped, state) = deep_all(args, host, state)
      #(effect_term.normalize(TUnion([effect, escaped])), form, state)
    }
    Views(callable: None, ..) | Unknown(_) | Applied(..) -> {
      let #(escaped, state) = deep_all(args, host, state)
      #(
        effect_term.normalize(TUnion([effect_term.unknown(), escaped])),
        Unknown(None),
        state,
      )
    }
    Var(name) -> {
      let #(cost, state) = host.apply_var(name, args, state)
      #(cost, Applied(form, args), state)
    }
    Free | Never -> #(effect_term.pure(), Never, state)
    Pending -> #(effect_term.pure(), Pending, state)
  }
}

// What each parameter stands for at an application, read in order: the
// argument at its position, read at the parameter's own callback positions
// where a cost names it. A parameter with no argument stands for `[Unknown]`,
// as does each one left once the allowance is spent, unread.
fn bind(
  params: List(Parameter),
  args: List(Form),
  host: Host(state),
  state: state,
) -> #(Bindings, state) {
  list.fold(params, #(empty_bindings(), state), fn(acc, param) {
    let #(bindings, state) = acc
    let #(form, term, state) = case host.exhausted(state) {
      True -> #(Unknown(None), effect_term.unknown(), state)
      False -> {
        let form =
          extract.at(args, param.position) |> result.unwrap(Unknown(None))
        let #(term, state) = print(form, param.positions, host, state)
        #(form, term, state)
      }
    }
    #(
      Bindings(
        forms: dict.insert(bindings.forms, param.var, form),
        terms: dict.insert(bindings.terms, param.var, term),
      ),
      state,
    )
  })
}

// A summary's cost with its parameters bound.
fn applied_cost(summary: Summary, bindings: Bindings) -> EffectTerm {
  effect_term.normalize(effect_term.subst(summary.cost, bindings.terms))
}

// What activating everything reachable in a value can cost: a callable's cost
// with every parameter receiving `[Unknown]`, and what its result holds; every
// position of data; every member of an `Alt`. A call result reads its carried
// view, else one application of its callable view and whatever that returns.
// With no work left, `[Unknown]`.
pub fn deep(
  form: Form,
  host: Host(state),
  state: state,
) -> #(EffectTerm, state) {
  use <- bool.guard(when: host.exhausted(state), return: #(
    effect_term.unknown(),
    state,
  ))
  let state = host.spend(state, 1)
  use <- bool.guard(when: host.exhausted(state), return: #(
    effect_term.unknown(),
    state,
  ))
  case form {
    Free | Never | Pending -> #(effect_term.pure(), state)
    Bounded(effect) -> #(effect, state)
    Unknown(_) | Applied(..) -> #(effect_term.unknown(), state)
    Closure(summary:, ..) -> {
      let unknown_args = list.map(summary.params, fn(_) { Unknown(None) })
      let #(bindings, state) = bind(summary.params, unknown_args, host, state)
      let state =
        host.spend(state, size(summary.result) + effect_term.size(summary.cost))
      use <- bool.guard(when: host.exhausted(state), return: #(
        effect_term.unknown(),
        state,
      ))
      let #(next, state) =
        deep(substitute(summary.result, bindings), host, state)
      #(
        effect_term.normalize(TUnion([applied_cost(summary, bindings), next])),
        state,
      )
    }
    Ref(..) -> host.deep_ref(form, state)
    Alt(members) -> deep_all(members, host, state)
    Views(carried: Some(carried), ..) -> deep(carried, host, state)
    Views(callable: Some(callable), carried: None, ..) ->
      deep(callable, host, state)
    Views(callable: None, carried: None, ..) -> #(effect_term.unknown(), state)
    Var(name) -> #(host.deep_var(name), state)
  }
}

fn deep_all(
  forms: List(Form),
  host: Host(state),
  state: state,
) -> #(EffectTerm, state) {
  list.fold(forms, #(effect_term.pure(), state), fn(acc, form) {
    let #(effect, state) = acc
    let #(more, state) = deep(form, host, state)
    #(effect_term.normalize(TUnion([effect, more])), state)
  })
}

// A callable as the operator today's terms state it by: abstracted over the
// parameters at `positions`, each bound by its spelling, so an application in
// a cost beta-reduces against the matching argument. Members of an `Alt` are
// joined in lockstep. What is no callable reads `[Unknown]`, and what holds
// none `[]`. With no work left, `[Unknown]`, as is a reference whose print
// spends what is left, and an `Alt` whose members' prints do, the members
// after that one unread.
pub fn print(
  form: Form,
  positions: List(Int),
  host: Host(state),
  state: state,
) -> #(EffectTerm, state) {
  use <- bool.guard(when: host.exhausted(state), return: #(
    effect_term.unknown(),
    state,
  ))
  case form {
    Closure(summary:, ..) -> #(abstraction(summary, positions), state)
    Ref(name:, target:, ..) -> {
      let #(operator, state) = host.print_ref(name, target, positions, state)
      case host.exhausted(state) {
        True -> #(effect_term.unknown(), state)
        False -> #(operator, state)
      }
    }
    Alt(members) -> {
      let #(operators, state) =
        list.fold_until(members, #([], state), fn(acc, member) {
          let #(operators, state) = acc
          let #(operator, state) = print(member, positions, host, state)
          let acc = #([operator, ..operators], state)
          case host.exhausted(state) {
            True -> list.Stop(acc)
            False -> list.Continue(acc)
          }
        })
      use <- bool.guard(when: host.exhausted(state), return: #(
        effect_term.unknown(),
        state,
      ))
      #(join_operators(list.reverse(operators)), state)
    }
    Views(callable: Some(callable), ..) ->
      print(callable, positions, host, state)
    Bounded(effect) -> #(effect, state)
    Var(name) -> #(host.var_term(name), state)
    Free | Never | Pending -> #(effect_term.pure(), state)
    Views(callable: None, ..) | Unknown(_) | Applied(..) -> #(
      effect_term.unknown(),
      state,
    )
  }
}

// A summary's cost abstracted over its parameters at `positions`, the first
// outermost. A parameter elsewhere reads what it reads unbound, a name of
// which no binder of the spine captures: the spine's binders and the others'
// unbound terms are substituted at once.
fn abstraction(summary: Summary, positions: List(Int)) -> EffectTerm {
  let chosen =
    list.filter_map(positions, fn(position) {
      list.find(summary.params, fn(param) { param.position == position })
    })
  let spelled =
    list.fold(summary.params, dict.new(), fn(acc, param) {
      case list.contains(chosen, param) {
        True -> acc
        False -> dict.insert(acc, param.var, param.unbound)
      }
    })
  let named = effect_term.free_vars(summary.cost)
  let free =
    dict.fold(
      spelled,
      set.difference(
        named,
        set.from_list(list.map(summary.params, fn(param) { param.var })),
      ),
      fn(free, var, unbound) {
        case set.contains(named, var) {
          True -> set.union(free, effect_term.free_vars(unbound))
          False -> free
        }
      },
    )
  let discarded = fn(param: Parameter) {
    string.starts_with(param.name, "_")
    && !set.contains(named, param.var)
    && !set.contains(free, param.name)
  }
  let avoid =
    free
    |> set.union(
      list.filter(chosen, discarded)
      |> list.map(fn(param) { param.name })
      |> set.from_list,
    )
  // Only a parameter the cost never names, spelled as no free name of the
  // operator is, keeps a discarded spelling; every other one takes a spelling
  // no other binder of the spine has.
  let #(_, binders) =
    list.map_fold(chosen, avoid, fn(avoid, param) {
      case discarded(param) {
        True -> #(avoid, param.name)
        False -> {
          let binder = effect_term.fresh(param.name, avoid)
          #(set.insert(avoid, binder), binder)
        }
      }
    })
  let renamed =
    list.zip(chosen, binders)
    |> list.map(fn(pair) { #({ pair.0 }.var, TVar(pair.1)) })
    |> dict.from_list
  list.fold_right(
    binders,
    effect_term.normalize(effect_term.subst(
      summary.cost,
      dict.merge(spelled, renamed),
    )),
    fn(acc, binder) { TAbs(binder, acc) },
  )
}

// Several operators as one that covers all of them: their spines descended in
// lockstep, each binder renamed to the first's, or to a fresh spelling where
// some member names the first's free, the leaves unioned. Operators of
// different arities read `[Unknown]`.
pub fn join_operators(terms: List(EffectTerm)) -> EffectTerm {
  case terms {
    [] -> effect_term.unknown()
    [single] -> single
    _ -> {
      let abstractions =
        list.filter_map(terms, fn(term) {
          case term {
            TAbs(param, body) -> Ok(#(param, body))
            _ -> Error(Nil)
          }
        })
      case abstractions, list.length(abstractions) == list.length(terms) {
        [#(first, _), ..], True -> {
          let binder = joined_binder(first, terms)
          TAbs(
            binder,
            join_operators(list.map(abstractions, renamed_body(_, binder))),
          )
        }
        [_, ..], False -> effect_term.unknown()
        [], _ -> effect_term.normalize(TUnion(terms))
      }
    }
  }
}

// The spelling `first`, or a fresh one where one of `terms` names it free.
fn joined_binder(first: String, terms: List(EffectTerm)) -> String {
  list.fold(terms, set.new(), fn(named, term) {
    set.union(named, effect_term.free_vars(term))
  })
  |> effect_term.fresh(first, _)
}

// An abstraction's body with its parameter renamed to `binder`.
fn renamed_body(
  abstraction: #(String, EffectTerm),
  binder: String,
) -> EffectTerm {
  let #(param, body) = abstraction
  case param == binder {
    True -> body
    False -> effect_term.subst(body, dict.from_list([#(param, TVar(binder))]))
  }
}
