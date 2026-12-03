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
import graded/internal/effect_term
import graded/internal/extract
import graded/internal/typedefs
import graded/internal/types.{
  type ArgumentValue, type BoundKind, type CallArgument, type EffectTerm,
  type LatentContract, type ParamBound, type QualifiedName, CallbackKind,
  NonCallbackKind, TAbs, TApp, TUnion, TVar, UnknownKind,
}

// The parameters of the closures being read through, each by its name and
// binder, to what it receives. A reference reads an entry only where it names
// that very binder.
pub type Scope =
  Dict(#(String, Int), Latent)

// What a lexical reference receives in `scope`, `Error(Nil)` for a reference
// to a binder no closure being read through has, or to a name no binding
// covered.
fn scope_entry(
  scope: Scope,
  name: String,
  reference: types.LocalScope,
) -> Result(Latent, Nil) {
  case reference {
    types.LexicalBinding(binder:) -> dict.get(scope, #(name, binder))
    types.ModuleDefinition -> Error(Nil)
  }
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
    // A function value as an operator over its parameters: `arity` of them
    // where known, else as many as its own signature says. `Error(Nil)` where
    // it cannot be lifted.
    lift: fn(ArgumentValue, Option(Int), memo) ->
      #(Result(EffectTerm, Nil), memo),
    // A function value as an operator over an operator parameter's callback
    // positions.
    lift_operator: fn(ArgumentValue, List(Int), memo) ->
      #(Result(EffectTerm, Nil), memo),
    // What the checker traces a value this module cannot read alone to.
    ground: fn(ArgumentValue) -> Grounding,
    // An inline closure's tail expression, classified in the closure's own
    // scope.
    closure_tail: fn(ArgumentValue) -> Option(types.Component),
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
  // A function type's one parameter, where it has one.
  HoleType
}

// Shapes already read, by the span's start and end and the part asked of.
pub type ShapeMemo =
  Dict(#(Int, Int, TypePart), typedefs.Shape)

// How deep a value is read before what is left carries `[Unknown]`.
const depth_bound = 24

// How many values one reading reads before what is left carries `[Unknown]`.
const read_budget = 10_000

// What one reading threads: the checker's memo; what each value written at a
// site read to, by the site's span, the depth it was read at and the scope it
// was read in; and how many more values it may read.
//
// A value named in several places is held at each of them, and the sites
// inside it are the same wherever it is reached, so each of those is read once
// per depth and scope however many paths reach it.
type Reading(memo) {
  Reading(memo: memo, sites: Dict(#(Int, Int, Int, Scope), Latent), budget: Int)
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

// What the value written at `span` carries. `scope` maps the parameters of the
// closures being read through to what they receive.
pub fn argument_latent(
  value: ArgumentValue,
  span: Span,
  scope: Scope,
  resolver: Resolver(memo),
  memo: memo,
) -> #(Latent, memo) {
  read_with(memo, site_latent(value, span, scope, resolver, _, 0))
}

// What the value written at `span` carries, from the reading's record of that
// site where it read it at this depth in this scope. A span no expression is
// written at names no site.
fn site_latent(
  value: ArgumentValue,
  span: Span,
  scope: Scope,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Latent, Reading(memo)) {
  let key = #(span.start, span.end, depth, scope)
  case span.start < 0, dict.get(reading.sites, key) {
    False, Ok(latent) -> #(latent, reading)
    True, _ -> value_latent(value, span, scope, resolver, reading, depth)
    False, Error(Nil) -> {
      let #(latent, reading) =
        value_latent(value, span, scope, resolver, reading, depth)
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
  scope: Scope,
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
      evidence(value, span, scope, resolver, spend(reading), depth)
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
fn joined_shape(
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
    HoleType, girard.Fn(arguments: [hole], ..) -> Some(hole)
    ReturnedType, _ | HoleType, _ -> None
  }
}

fn evidence(
  value: ArgumentValue,
  span: Span,
  scope: Scope,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Latent, Reading(memo)) {
  let read = fn(value, span, reading) {
    value_latent(value, span, scope, resolver, reading, depth + 1)
  }
  let read_site = fn(value, span, reading) {
    site_latent(value, span, scope, resolver, reading, depth + 1)
  }
  case value {
    types.FunctionRef(name:) ->
      case resolver.constant(name) {
        Some(latent) -> #(latent, reading)
        None -> function_latent(value, span, scope, resolver, reading, depth)
      }
    types.Closure(..) | types.Capture(..) ->
      function_latent(value, span, scope, resolver, reading, depth)
    types.LocalRef(name:, scope: reference) ->
      case scope_entry(scope, name, reference) {
        Ok(latent) -> #(latent, reading)
        Error(Nil) -> grounded(value, span, scope, resolver, reading, depth)
      }
    types.Choice(options:) -> read_all(options, span, read, reading)
    types.Composite(elements:) -> read_components(elements, read_site, reading)
    types.Constructed(components:, coverage: types.WholeValue, ..) ->
      read_components(components, read_site, reading)
    types.Constructed(coverage: types.PartialValue, ..) -> #(unknown(), reading)
    types.Updated(components:, ..) ->
      read_components(components, read_site, reading)
    types.CallResult(callee:, args:) | types.ReturnedOperator(callee:, args:) -> {
      let #(carried, reading) =
        carries_reading(callee, args, scope, resolver, reading)
      case carried, type_at(resolver, span) {
        Some(latent), _ -> #(latent, reading)
        None, Some(girard.Fn(..)) ->
          function_latent(value, span, scope, resolver, reading, depth)
        None, _ -> grounded(value, span, scope, resolver, reading, depth)
      }
    }
    types.ReceiverPath(..) ->
      grounded(value, span, scope, resolver, reading, depth)
    // A constructor is a function whose result holds what it is given; one
    // typed as a named type or a tuple is a value holding nothing, and an
    // unresolved type establishes neither.
    types.ConstructorRef ->
      case type_at(resolver, span) {
        Some(girard.Fn(..)) | None ->
          function_latent(value, span, scope, resolver, reading, depth)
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
  scope: Scope,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Latent, Reading(memo)) {
  let grounding = resolver.ground(value)
  case grounding {
    GroundedValue(value: traced) ->
      value_latent(traced, span, scope, resolver, reading, depth + 1)
    GroundedFunction ->
      function_latent(value, span, scope, resolver, reading, depth)
    GroundedLatent(latent:) -> #(latent, reading)
    Ungrounded -> #(unknown(), reading)
  }
}

// A function value reaching code that may call it, and call what it returns:
// its cost with every parameter it calls receiving `[Unknown]`, and what its
// result carries.
fn function_latent(
  value: ArgumentValue,
  span: Span,
  scope: Scope,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Latent, Reading(memo)) {
  let #(callback, reading) =
    callback_at(value, span, None, scope, resolver, reading, depth)
  #(escape(callback), reading)
}

// Callbacks

// What a callback argument costs when the callee runs it, its parameters
// receiving `positions` — `None` where the callee says nothing of them, which
// gives every parameter the callback calls `[Unknown]` — and what its result
// carries. A choice of callbacks is resolved option by option, each receiving
// the same parameters, and joined after. What cannot be lifted costs
// `[Unknown]`.
pub fn resolve_callback(
  value: ArgumentValue,
  span: Span,
  positions: Option(List(Latent)),
  scope: Scope,
  resolver: Resolver(memo),
  memo: memo,
) -> #(Callback, memo) {
  read_with(memo, callback_at(value, span, positions, scope, resolver, _, 0))
}

fn callback_at(
  value: ArgumentValue,
  span: Span,
  positions: Option(List(Latent)),
  scope: Scope,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Callback, Reading(memo)) {
  use <- bool.guard(when: exhausted(reading, depth), return: #(
    unknown_callback(),
    reading,
  ))
  let reading = spend(reading)
  case value {
    types.Choice(options:) ->
      list.fold(
        options,
        #(Callback(cost: effect_term.pure(), result: FunctionFree), reading),
        fn(acc, option) {
          let #(joined, reading) = acc
          let #(callback, reading) =
            callback_at(
              option,
              span,
              positions,
              scope,
              resolver,
              reading,
              depth + 1,
            )
          #(
            Callback(
              cost: effect_term.normalize(TUnion([joined.cost, callback.cost])),
              result: join_latent(joined.result, callback.result),
            ),
            reading,
          )
        },
      )
    types.LocalRef(name:, scope: reference) ->
      case scope_entry(scope, name, reference) {
        // A closure parameter called as a callback costs what it carries.
        Ok(latent) -> {
          let #(result, reading) =
            callback_result(
              value,
              span,
              positions,
              scope,
              resolver,
              reading,
              depth,
            )
          #(Callback(cost: to_term(latent), result:), reading)
        }
        Error(Nil) ->
          grounded_callback(
            value,
            span,
            positions,
            scope,
            resolver,
            reading,
            depth,
          )
      }
    types.ReceiverPath(..) ->
      grounded_callback(value, span, positions, scope, resolver, reading, depth)
    types.FunctionRef(..)
    | types.Closure(..)
    | types.Capture(..)
    | types.ReturnedOperator(..)
    | types.CallResult(..) ->
      lifted_callback(value, span, positions, scope, resolver, reading, depth)
    types.ConstructorRef -> {
      let #(result, reading) =
        constructor_result(span, positions, resolver, reading)
      #(Callback(cost: effect_term.pure(), result:), reading)
    }
    types.Composite(..)
    | types.Constructed(..)
    | types.Updated(..)
    | types.OtherExpression -> #(unknown_callback(), reading)
  }
}

// What a constructor's result carries: nothing where its type proves the
// record holds no function, else what each of its arguments carries, an
// argument nothing describes carrying `[Unknown]`.
fn constructor_result(
  span: Span,
  positions: Option(List(Latent)),
  resolver: Resolver(memo),
  reading: Reading(memo),
) -> #(Latent, Reading(memo)) {
  case type_at(resolver, span) {
    Some(girard.Fn(arguments:, ..)) ->
      case shape_at(span, ReturnedType, resolver, reading) {
        #(typedefs.NoArrows, reading) -> #(FunctionFree, reading)
        #(typedefs.HasArrows, reading) | #(typedefs.UnknownShape, reading) -> #(
          list.index_fold(arguments, FunctionFree, fn(acc, _, index) {
            join_latent(acc, position_latent(positions, index))
          }),
          reading,
        )
      }
    _ -> #(unknown(), reading)
  }
}

fn unknown_callback() -> Callback {
  Callback(cost: effect_term.unknown(), result: unknown())
}

fn grounded_callback(
  value: ArgumentValue,
  span: Span,
  positions: Option(List(Latent)),
  scope: Scope,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Callback, Reading(memo)) {
  let grounding = resolver.ground(value)
  case grounding {
    GroundedValue(value: traced) ->
      callback_at(traced, span, positions, scope, resolver, reading, depth + 1)
    GroundedFunction ->
      lifted_callback(value, span, positions, scope, resolver, reading, depth)
    // A parameter whose bound names its cost: what it costs is the bound.
    GroundedLatent(latent:) -> {
      let #(result, reading) =
        callback_result(value, span, positions, scope, resolver, reading, depth)
      #(Callback(cost: to_term(latent), result:), reading)
    }
    Ungrounded -> #(unknown_callback(), reading)
  }
}

fn lifted_callback(
  value: ArgumentValue,
  span: Span,
  positions: Option(List(Latent)),
  scope: Scope,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Callback, Reading(memo)) {
  let function_type = type_at(resolver, span)
  let arity = case function_type, value {
    Some(girard.Fn(arguments:, ..)), _ -> Some(list.length(arguments))
    _, types.Closure(params:, ..) -> Some(list.length(params))
    _, types.Capture(..) -> Some(1)
    _, _ -> None
  }
  let #(positions, reading) =
    capture_positions(value, span, positions, resolver, reading)
  let #(lifted, reading) = with_memo(reading, resolver.lift(value, arity, _))
  let cost = case lifted {
    Ok(operator) -> apply_positions(operator, positions)
    Error(Nil) -> effect_term.unknown()
  }
  let #(result, reading) =
    callback_result(value, span, positions, scope, resolver, reading, depth)
  #(Callback(cost:, result:), reading)
}

// What calling the callback returns carries: nothing where its return type is
// proven to hold no function; an inline closure's tail, read in its own scope;
// `[Unknown]` for anything else.
fn callback_result(
  value: ArgumentValue,
  span: Span,
  positions: Option(List(Latent)),
  scope: Scope,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Latent, Reading(memo)) {
  let #(returned, reading) = shape_at(span, ReturnedType, resolver, reading)
  case returned == typedefs.NoArrows, value {
    True, _ -> #(FunctionFree, reading)
    False, types.Closure(params:, body:, ..) -> {
      let tail = resolver.closure_tail(value)
      case tail {
        None -> #(unknown(), reading)
        Some(component) ->
          tail_latent(
            component,
            params,
            extract.closure_site(body),
            positions,
            scope,
            resolver,
            reading,
            depth,
          )
      }
    }
    False, types.Capture(target: types.FunctionRef(name:), span:, ..) -> {
      let #(carried, reading) =
        carries_reading(
          name,
          capture_arguments(value),
          dict.insert(
            scope,
            #(capture_hole, span.start),
            position_latent(positions, 0),
          ),
          resolver,
          reading,
        )
      #(option.unwrap(carried, unknown()), reading)
    }
    False, _ -> #(unknown(), reading)
  }
}

// What a capture's own parameter receives: nothing where its type is proven to
// hold no function, as a closure's parameter reads at its own typed uses.
fn capture_positions(
  value: ArgumentValue,
  span: Span,
  positions: Option(List(Latent)),
  resolver: Resolver(memo),
  reading: Reading(memo),
) -> #(Option(List(Latent)), Reading(memo)) {
  case value {
    types.Capture(..) ->
      case shape_at(span, HoleType, resolver, reading) {
        #(typedefs.NoArrows, reading) -> #(Some([FunctionFree]), reading)
        #(typedefs.HasArrows, reading) | #(typedefs.UnknownShape, reading) -> #(
          positions,
          reading,
        )
      }
    _ -> #(positions, reading)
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

// An inline closure's tail read in its own scope: each parameter, bound at
// `site`, receives what the callee passes it there.
fn tail_latent(
  tail: types.Component,
  params: List(String),
  site: Int,
  positions: Option(List(Latent)),
  scope: Scope,
  resolver: Resolver(memo),
  reading: Reading(memo),
  depth: Int,
) -> #(Latent, Reading(memo)) {
  let inner =
    list.index_fold(params, scope, fn(scope, param, index) {
      dict.insert(scope, #(param, site), position_latent(positions, index))
    })
  site_latent(tail.value, tail.span, inner, resolver, reading, depth + 1)
}

fn position_latent(positions: Option(List(Latent)), index: Int) -> Latent {
  case positions {
    None -> unknown()
    Some(latents) ->
      case list.drop(latents, index) {
        [latent, ..] -> latent
        [] -> unknown()
      }
  }
}

// An operator applied to what each of its parameters receives, in order; a
// parameter past the ones stated receives `[Unknown]`, and only the parameters
// the operator's body calls contribute anything.
fn apply_positions(
  operator: EffectTerm,
  positions: Option(List(Latent)),
) -> EffectTerm {
  let arguments = option.unwrap(positions, [])
  apply_loop(effect_term.normalize(operator), arguments)
}

fn apply_loop(operator: EffectTerm, arguments: List(Latent)) -> EffectTerm {
  case operator, arguments {
    TAbs(..), [latent, ..rest] ->
      apply_loop(effect_term.normalize(TApp(operator, to_term(latent))), rest)
    TAbs(..), [] ->
      apply_loop(
        effect_term.normalize(TApp(operator, effect_term.unknown())),
        [],
      )
    TUnion(members), _ ->
      case list.any(members, effect_term.is_abstraction) {
        True ->
          effect_term.normalize(
            TUnion(list.map(members, apply_loop(_, arguments))),
          )
        False -> operator
      }
    _, _ -> operator
  }
}

// Contracts

// What a call's result carries, where the winning line for its callee
// declares it.
pub fn call_carries(
  callee: QualifiedName,
  args: List(CallArgument),
  scope: Scope,
  resolver: Resolver(memo),
  memo: memo,
) -> #(Option(Latent), memo) {
  read_with(memo, carries_reading(callee, args, scope, resolver, _))
}

fn carries_reading(
  callee: QualifiedName,
  args: List(CallArgument),
  scope: Scope,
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
            contract_reading(callee, contract, args, scope, resolver, reading)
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
  scope: Scope,
  resolver: Resolver(memo),
  memo: memo,
) -> #(Dict(String, EffectTerm), memo) {
  read_with(memo, contract_reading(callee, contract, args, scope, resolver, _))
}

fn contract_reading(
  callee: QualifiedName,
  contract: CalleeContract,
  args: List(CallArgument),
  scope: Scope,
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
            site_latent(arg.value, arg.span, scope, resolver, reading, 0)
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
          scope,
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
  scope: Scope,
  resolver: Resolver(memo),
  reading: Reading(memo),
) -> #(Dict(String, EffectTerm), Reading(memo)) {
  let variables = effect_term.free_vars(parameter.bound.effects)
  case parameter.operator_positions {
    // An operator bound applied in the term keeps its application.
    Some(positions) -> {
      let #(lifted, reading) =
        with_memo(reading, resolver.lift_operator(arg.value, positions, _))
      let operator = case lifted {
        Ok(operator) -> operator
        Error(Nil) -> effect_term.unknown()
      }
      #(bind_all(bindings, parameter.bound, operator), reading)
    }
    None -> {
      let positions =
        list.find(relays, fn(relay) { set.contains(variables, relay.callback) })
        |> option.from_result
        |> option.map(relayed_positions(_, carried))
      let #(callback, reading) =
        callback_at(arg.value, arg.span, positions, scope, resolver, reading, 0)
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

fn bind_all(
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
  // A named function on one target, read from its summary or its line.
  Ref(name: QualifiedName, target: String)
  // Callables of different forms, kept apart until they are applied.
  Alt(members: List(Form))
  // A tuple's elements, by position.
  Tuple(elements: List(Form))
  // A constructor's fields, by position in the target's layout.
  Data(constructor: QualifiedName, fields: List(Form))
  // A call's result answered by a line: what applying it costs, and what it
  // carries, each where the line says, and the source that said it.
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
  // A position of a symbolic value.
  Proj(of: Form, position: Int)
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
    // Applying a named function on a target to argument values.
    apply_ref: fn(QualifiedName, String, List(Form), state) ->
      #(EffectTerm, Form, state),
    // What activating everything a named function holds can cost.
    deep_ref: fn(QualifiedName, String, state) -> #(EffectTerm, state),
    // A named function as an operator over the callback positions given.
    print_ref: fn(QualifiedName, String, List(Int), state) ->
      #(EffectTerm, state),
    // Calling a parameter with arguments: the cost, by its operator shape.
    apply_var: fn(String, List(Form), state) -> #(EffectTerm, state),
    // A parameter as an operator: the term its bound in scope names.
    var_term: fn(String) -> EffectTerm,
    // What activating a parameter's value can cost.
    deep_var: fn(String) -> EffectTerm,
  )
}

// How many members one position holds before a join widens it.
pub const join_bound = 32

// Two values together. A value nothing reaches, or a provisional bottom, adds
// nothing; positions of one shape join pointwise, closures in lockstep over
// their parameters; callables of different forms, and call results, are kept
// apart in an `Alt`, applied member by member.
pub fn join(left: Form, right: Form) -> Form {
  case left, right {
    Never, other | other, Never | Pending, other | other, Pending -> other
    Unknown(_), _ -> left
    _, Unknown(_) -> right
    Free, other | other, Free -> other
    Bounded(a), Bounded(b) -> Bounded(effect_term.normalize(TUnion([a, b])))
    Closure(site:, summary: a), Closure(summary: b, ..) ->
      case joined_summary(a, b) {
        Ok(summary) -> Closure(site:, summary:)
        Error(Nil) -> alternatives([left, right])
      }
    Tuple(a), Tuple(b) ->
      case list.strict_zip(a, b) {
        Ok(pairs) -> Tuple(list.map(pairs, fn(pair) { join(pair.0, pair.1) }))
        Error(Nil) -> Unknown(None)
      }
    Data(constructor: c, fields: a), Data(constructor: d, fields: b) if c == d ->
      case list.strict_zip(a, b) {
        Ok(pairs) -> Data(c, list.map(pairs, fn(pair) { join(pair.0, pair.1) }))
        Error(Nil) -> Unknown(None)
      }
    _, _ -> alternatives([left, right])
  }
}

// The join of every value in `forms`.
pub fn join_all(forms: List(Form)) -> Form {
  list.fold(forms, Never, join)
}

// Members flattened and deduplicated; one member is itself, and more than the
// join bound widen to `[Unknown]`, which covers every later use.
fn alternatives(forms: List(Form)) -> Form {
  let members =
    list.flat_map(forms, fn(form) {
      case form {
        Alt(members) -> members
        _ -> [form]
      }
    })
    |> list.unique
  case members {
    [single] -> single
    _ ->
      case list.length(members) > join_bound {
        True -> Unknown(None)
        False -> Alt(members)
      }
  }
}

// Two closures' summaries joined in lockstep: the second's parameters renamed
// to the first's, the costs unioned and the results joined.
fn joined_summary(a: Summary, b: Summary) -> Result(Summary, Nil) {
  use pairs <- result.map(list.strict_zip(a.params, b.params))
  let renamed =
    list.fold(pairs, empty_bindings(), fn(acc, pair) {
      let #(mine, theirs) = pair
      Bindings(
        forms: dict.insert(acc.forms, theirs.var, Var(mine.var)),
        terms: dict.insert(acc.terms, theirs.var, TVar(mine.var)),
      )
    })
  Summary(
    params: a.params,
    cost: effect_term.normalize(
      TUnion([a.cost, effect_term.subst(b.cost, renamed.terms)]),
    ),
    result: join(a.result, substitute(b.result, renamed)),
  )
}

// What a position of a value holds.
pub fn project(form: Form, position: Int) -> Form {
  case form {
    Tuple(elements) | Data(fields: elements, ..) ->
      case list.drop(elements, position) {
        [element, ..] -> element
        [] -> Unknown(None)
      }
    Alt(members) -> join_all(list.map(members, project(_, position)))
    Views(carried: Some(carried), ..) -> project(carried, position)
    Views(carried: None, ..) -> Unknown(None)
    Free | Never | Pending | Bounded(_) | Unknown(_) -> form
    Var(_) | Proj(..) | Applied(..) -> Proj(form, position)
    Closure(..) | Ref(..) -> Unknown(None)
  }
}

// What parameters stand for at one application: each one's value, and the
// term an argument contributes where a cost names it.
pub type Bindings {
  Bindings(forms: Dict(String, Form), terms: Dict(String, EffectTerm))
}

pub fn empty_bindings() -> Bindings {
  Bindings(forms: dict.new(), terms: dict.new())
}

// A value with each bound parameter replaced. A closure's own parameters
// shadow what they spell.
pub fn substitute(form: Form, bindings: Bindings) -> Form {
  case form {
    Var(name) -> dict.get(bindings.forms, name) |> result.unwrap(form)
    Proj(of:, position:) -> project(substitute(of, bindings), position)
    Applied(of:, args:) ->
      Applied(substitute(of, bindings), list.map(args, substitute(_, bindings)))
    Closure(site:, summary:) -> {
      let inner =
        list.fold(summary.params, bindings, fn(acc, param) {
          Bindings(
            forms: dict.delete(acc.forms, param.var),
            terms: dict.delete(acc.terms, param.var),
          )
        })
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
    Tuple(elements) -> Tuple(list.map(elements, substitute(_, bindings)))
    Data(constructor:, fields:) ->
      Data(constructor, list.map(fields, substitute(_, bindings)))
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
pub fn apply(
  form: Form,
  args: List(Form),
  host: Host(state),
  state: state,
) -> #(EffectTerm, Form, state) {
  case form {
    Closure(summary:, ..) -> {
      let #(bindings, state) = bind(summary.params, args, host, state)
      #(
        applied_cost(summary, bindings),
        substitute(summary.result, bindings),
        state,
      )
    }
    Ref(name:, target:) -> host.apply_ref(name, target, args, state)
    Alt(members) ->
      list.fold(members, #(effect_term.pure(), Never, state), fn(acc, member) {
        let #(cost, result, state) = acc
        let #(more, next, state) = apply(member, args, host, state)
        #(
          effect_term.normalize(TUnion([cost, more])),
          join(result, next),
          state,
        )
      })
    Views(callable: Some(callable), ..) -> apply(callable, args, host, state)
    Views(callable: None, carried: Some(carried), ..) ->
      apply(carried, args, host, state)
    Bounded(effect) -> {
      let #(escaped, state) = deep_all(args, host, state)
      #(effect_term.normalize(TUnion([effect, escaped])), form, state)
    }
    Views(callable: None, carried: None, ..)
    | Unknown(_)
    | Tuple(_)
    | Data(..)
    | Proj(..)
    | Applied(..) -> {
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

// What each parameter stands for at an application: the argument at its
// position, read at the parameter's own callback positions where a cost names
// it. A parameter with no argument stands for `[Unknown]`.
pub fn bind(
  params: List(Parameter),
  args: List(Form),
  host: Host(state),
  state: state,
) -> #(Bindings, state) {
  list.fold(params, #(empty_bindings(), state), fn(acc, param) {
    let #(bindings, state) = acc
    let #(form, term, state) = case list.drop(args, param.position) {
      [arg, ..] -> {
        let #(term, state) = print(arg, param.positions, host, state)
        #(arg, term, state)
      }
      [] -> #(Unknown(None), effect_term.unknown(), state)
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
pub fn applied_cost(summary: Summary, bindings: Bindings) -> EffectTerm {
  effect_term.normalize(effect_term.subst(summary.cost, bindings.terms))
}

// What activating everything reachable in a value can cost: a callable's cost
// with every parameter receiving `[Unknown]`, and what its result holds; every
// position of data; every member of an `Alt`. A call result reads its carried
// view, else one application of its callable view and whatever that returns.
pub fn deep(
  form: Form,
  host: Host(state),
  state: state,
) -> #(EffectTerm, state) {
  case form {
    Free | Never | Pending -> #(effect_term.pure(), state)
    Bounded(effect) -> #(effect, state)
    Unknown(_) | Proj(..) | Applied(..) -> #(effect_term.unknown(), state)
    Closure(summary:, ..) -> {
      let unknown_args = list.map(summary.params, fn(_) { Unknown(None) })
      let #(bindings, state) = bind(summary.params, unknown_args, host, state)
      let #(next, state) =
        deep(substitute(summary.result, bindings), host, state)
      #(
        effect_term.normalize(TUnion([applied_cost(summary, bindings), next])),
        state,
      )
    }
    Ref(name:, target:) -> host.deep_ref(name, target, state)
    Alt(members) | Tuple(members) | Data(fields: members, ..) ->
      deep_all(members, host, state)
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
// none `[]`.
pub fn print(
  form: Form,
  positions: List(Int),
  host: Host(state),
  state: state,
) -> #(EffectTerm, state) {
  case form {
    Closure(summary:, ..) -> #(abstraction(summary, positions), state)
    Ref(name:, target:) -> host.print_ref(name, target, positions, state)
    Alt(members) -> {
      let #(operators, state) =
        list.fold(members, #([], state), fn(acc, member) {
          let #(operators, state) = acc
          let #(operator, state) = print(member, positions, host, state)
          #([operator, ..operators], state)
        })
      #(join_operators(list.reverse(operators)), state)
    }
    Views(callable: Some(callable), ..) ->
      print(callable, positions, host, state)
    Views(callable: None, carried: Some(carried), ..) ->
      print(carried, positions, host, state)
    Bounded(effect) -> #(effect, state)
    Var(name) -> #(host.var_term(name), state)
    Free | Never | Pending -> #(effect_term.pure(), state)
    Views(callable: None, carried: None, ..)
    | Unknown(_)
    | Tuple(_)
    | Data(..)
    | Proj(..)
    | Applied(..) -> #(effect_term.unknown(), state)
  }
}

// A summary's cost abstracted over its parameters at `positions`, the first
// outermost. A parameter elsewhere reads what it reads unbound.
pub fn abstraction(summary: Summary, positions: List(Int)) -> EffectTerm {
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
  let body = effect_term.subst(summary.cost, spelled)
  let avoid =
    set.difference(
      effect_term.free_vars(body),
      set.from_list(list.map(chosen, fn(param) { param.var })),
    )
  let #(_, binders) =
    list.map_fold(chosen, avoid, fn(avoid, param) {
      let binder = effect_term.fresh(param.name, avoid)
      #(set.insert(avoid, binder), binder)
    })
  let renamed =
    list.zip(chosen, binders)
    |> list.map(fn(pair) { #({ pair.0 }.var, TVar(pair.1)) })
    |> dict.from_list
  list.fold_right(
    binders,
    effect_term.normalize(effect_term.subst(body, renamed)),
    fn(acc, binder) { TAbs(binder, acc) },
  )
}

// Several operators as one that covers all of them: their spines descended in
// lockstep, each binder renamed to the first's, the leaves unioned. Operators of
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
        [#(binder, _), ..], True ->
          TAbs(
            binder,
            join_operators(list.map(abstractions, renamed_body(_, binder))),
          )
        [_, ..], False -> effect_term.unknown()
        [], _ -> effect_term.normalize(TUnion(terms))
      }
    }
  }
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
