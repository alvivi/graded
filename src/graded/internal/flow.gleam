// What every function value costs and returns: each function's and each
// closure's summary, computed once per target and lookup view and read by every
// caller; the fixpoint over recursion through calls and function values; the
// memo of summaries applied to argument values; and the work one top-level
// summary may spend. The walk of a value expression reads the checker through a
// `Walker`, the same way the latent language reads a `Host`.

import glance.{type Statement}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import graded/internal/effect_term
import graded/internal/latent.{type Form, type Summary}
import graded/internal/types.{
  type ArgumentValue, type CallArgument, type EffectTerm, type QualifiedName,
}

// What a summary is of.
pub type Subject {
  // A function of the module, by name.
  Named(name: String)
  // A closure or capture, by the offset it is written at and what the
  // enclosing parameters it may call stand for where it is read: each one's
  // name, binder and term.
  Written(site: Int, environment: List(#(String, Int, EffectTerm)))
}

// The lookup view a summary is read on: the run's own, or the baseline that
// leaves the newly loaded packages out.
pub type View {
  Active
  Baseline
}

pub type Key {
  Key(subject: Subject, target: String, view: View)
}

// A summary with the calls its body's walk collected, which explain it.
pub type Entry(call) {
  Entry(calls: List(call), summary: Summary)
}

// Why a summary widened to `[Unknown]`.
pub type Widening {
  // Its recursive component did not settle within the round bound.
  RoundsExhausted
  // Its computation spent the work its top-level summary is allowed.
  WorkExhausted
}

// How many rounds a recursive component iterates before every member widens.
pub const round_bound = 24

// How much work one top-level summary may spend: a call collected, a value
// substituted, joined, projected or activated, each counted by its size.
pub const work_bound = 400_000

// How deep an argument value is kept in an instantiation's key; deeper
// positions read `[Unknown]`, in the key and in what is computed from it.
pub const depth_bound = 12

pub opaque type Table(call) {
  Table(
    settled: Dict(Key, Entry(call)),
    // Entries computed this round while a component's head is unsettled: the
    // sequence number they were computed at, the lowest open depth they read,
    // and the entry.
    provisional: Dict(Key, #(Int, Int, Entry(call))),
    // What each member read the round before, which a member computed again
    // starts from.
    seeds: Dict(Key, Entry(call)),
    // Entries being computed: their depth and the value a reader reads.
    open: Dict(Key, #(Int, Entry(call))),
    depth: Int,
    // The lowest depth of an open entry read by the computation running now.
    low: Int,
    sequence: Int,
    // Whether a member computed this round differs from where it started.
    changed: Bool,
    // What the computation running now may still spend.
    allowance: Int,
    // The lowest open depth a member that ran out of allowance read.
    exhausted_low: Int,
    instances: Dict(#(Key, List(Form)), #(EffectTerm, Form)),
    counts: Counts,
  )
}

// What the table did, for the measurements.
pub type Counts {
  Counts(
    computed: Int,
    reused: Int,
    rounds: Int,
    instantiated: Int,
    instances_reused: Int,
    widened: List(#(Key, Widening)),
  )
}

const no_depth = 1_000_000_000

pub fn new_table() -> Table(call) {
  Table(
    settled: dict.new(),
    provisional: dict.new(),
    seeds: dict.new(),
    open: dict.new(),
    depth: 0,
    low: no_depth,
    sequence: 0,
    changed: False,
    allowance: work_bound,
    exhausted_low: no_depth,
    instances: dict.new(),
    counts: Counts(0, 0, 0, 0, 0, []),
  )
}

pub fn counts(table: Table(call)) -> Counts {
  table.counts
}

// Where the table lives in the caller's state.
pub type Access(call, state) {
  Access(get: fn(state) -> Table(call), put: fn(state, Table(call)) -> state)
}

// How a summary is computed, and what stands for it while it is not yet known
// and once it cannot be. A component whose members' entries hold whatever
// head reached them, `keeps_members`, settles every member with its head;
// any other settles its head alone, and a member is computed again as a head
// of its own when something outside asks for it. Inside such a component a
// member's settled entry, made under another head, does not answer:
// `settled_answers` is false for a reader in the callee's own component.
pub type Solver(call, state) {
  Solver(
    compute: fn(state) -> #(Entry(call), state),
    pending: Entry(call),
    widened: fn(Widening) -> Entry(call),
    keeps_members: Bool,
    settled_answers: Bool,
  )
}

// A summary read: its entry, and whether it is still being computed further
// up, which makes a call into it a call back.
pub type Read(call) {
  Read(entry: Entry(call), open: Bool)
}

// The summary `key` names. A settled one is read as it is. One being computed
// further up, or computed this round under an unsettled head, is read at its
// current value, and the reader is computed again with that head's component
// until the head settles. Anything else is computed now, on an allowance of
// its own.
pub fn summary(
  key: Key,
  state: state,
  access: Access(call, state),
  solver: Solver(call, state),
) -> #(Read(call), state) {
  let table = access.get(state)
  let settled = case solver.settled_answers {
    True -> dict.get(table.settled, key)
    False -> Error(Nil)
  }
  case settled, dict.get(table.open, key), dict.get(table.provisional, key) {
    Ok(entry), _, _ -> #(
      Read(entry, False),
      access.put(
        state,
        Table(
          ..table,
          counts: Counts(..table.counts, reused: table.counts.reused + 1),
        ),
      ),
    )
    Error(Nil), Ok(#(depth, entry)), _ -> #(
      Read(entry, True),
      access.put(state, Table(..table, low: int.min(table.low, depth))),
    )
    Error(Nil), Error(Nil), Ok(#(_, low, entry)) -> #(
      Read(entry, False),
      access.put(state, Table(..table, low: int.min(table.low, low))),
    )
    Error(Nil), Error(Nil), Error(Nil) -> {
      let #(entry, state) = solve(key, state, access, solver)
      #(Read(entry, False), state)
    }
  }
}

// What the computation in progress had of its own when it asked for another.
type Outer {
  Outer(low: Int, allowance: Int, exhausted_low: Int, changed: Bool)
}

fn solve(
  key: Key,
  state: state,
  access: Access(call, state),
  solver: Solver(call, state),
) -> #(Entry(call), state) {
  let table = access.get(state)
  let outer =
    Outer(
      low: table.low,
      allowance: table.allowance,
      exhausted_low: table.exhausted_low,
      changed: table.changed,
    )
  let depth = table.depth
  let start = table.sequence
  let seed = dict.get(table.seeds, key) |> result.unwrap(solver.pending)
  let table =
    Table(
      ..table,
      depth: depth + 1,
      sequence: start + 1,
      open: dict.insert(table.open, key, #(depth, seed)),
      low: no_depth,
      allowance: work_bound,
      exhausted_low: no_depth,
    )
  iterate(key, depth, start, 0, access.put(state, table), access, solver, outer)
}

fn iterate(
  key: Key,
  depth: Int,
  start: Int,
  rounds: Int,
  state: state,
  access: Access(call, state),
  solver: Solver(call, state),
  outer: Outer,
) -> #(Entry(call), state) {
  let table = access.get(state)
  let state = access.put(state, Table(..table, changed: False))
  let #(entry, state) = solver.compute(state)
  let table = access.get(state)
  let table =
    Table(
      ..table,
      counts: Counts(
        ..table.counts,
        computed: table.counts.computed + 1,
        rounds: table.counts.rounds + 1,
      ),
    )
  let exhausted = table.allowance <= 0 || table.exhausted_low <= depth
  let previous = case dict.get(table.open, key) {
    Ok(#(_, previous)) -> previous
    Error(Nil) -> solver.pending
  }
  let moved = entry != previous || { table.changed && table.low == depth }
  case table.low < depth, exhausted {
    // A member of a component whose head is further up: read at this value
    // until the head settles, and computed again with it.
    True, _ -> {
      let low = table.low
      let table =
        Table(
          ..closed(table, key, depth, outer),
          provisional: dict.insert(table.provisional, key, #(start, low, entry)),
          low: int.min(outer.low, low),
          changed: outer.changed || table.changed || entry != previous,
          exhausted_low: case exhausted {
            True -> int.min(outer.exhausted_low, low)
            False -> outer.exhausted_low
          },
        )
      #(entry, access.put(state, table))
    }
    False, True ->
      settle_widened(
        key,
        depth,
        start,
        WorkExhausted,
        table,
        state,
        access,
        solver,
        outer,
      )
    False, False ->
      case moved, rounds + 1 >= round_bound {
        False, _ -> #(
          entry,
          access.put(
            state,
            settle(key, entry, depth, start, table, solver, outer),
          ),
        )
        True, True ->
          settle_widened(
            key,
            depth,
            start,
            RoundsExhausted,
            table,
            state,
            access,
            solver,
            outer,
          )
        True, False -> {
          let members = members_since(table, start)
          let table =
            Table(
              ..table,
              open: dict.insert(table.open, key, #(depth, entry)),
              provisional: unsettled_members(table, start),
              seeds: list.fold(members, table.seeds, fn(acc, member) {
                dict.insert(acc, member.0, member.1)
              }),
              low: no_depth,
            )
          iterate(
            key,
            depth,
            start,
            rounds + 1,
            access.put(state, table),
            access,
            solver,
            outer,
          )
        }
      }
  }
}

// The table once `key` settles at `entry`: with every member of its component
// where they keep, and with the members' seeds gone.
fn settle(
  key: Key,
  entry: Entry(call),
  depth: Int,
  start: Int,
  table: Table(call),
  solver: Solver(call, state),
  outer: Outer,
) -> Table(call) {
  let members = members_since(table, start)
  let settled = case solver.keeps_members {
    True ->
      list.fold(members, table.settled, fn(acc, member) {
        dict.insert(acc, member.0, member.1)
      })
    False -> table.settled
  }
  let settled = case solver.settled_answers {
    True -> dict.insert(settled, key, entry)
    False -> settled
  }
  Table(
    ..closed(table, key, depth, outer),
    settled:,
    provisional: unsettled_members(table, start),
    seeds: dict.drop(table.seeds, list.map(members, fn(m) { m.0 })),
  )
}

// Every member of the component `key` heads widened, settled, and the reason
// recorded for each.
fn settle_widened(
  key: Key,
  depth: Int,
  start: Int,
  why: Widening,
  table: Table(call),
  state: state,
  access: Access(call, state),
  solver: Solver(call, state),
  outer: Outer,
) -> #(Entry(call), state) {
  let members = members_since(table, start)
  let widened = solver.widened(why)
  let settled =
    list.fold(
      members,
      dict.insert(table.settled, key, widened),
      fn(acc, member) {
        let #(name, entry) = member
        dict.insert(
          acc,
          name,
          Entry(
            calls: widened.calls,
            summary: latent.Summary(
              params: entry.summary.params,
              cost: effect_term.unknown(),
              result: latent.Unknown(None),
            ),
          ),
        )
      },
    )
  let table =
    Table(
      ..closed(table, key, depth, outer),
      settled:,
      provisional: unsettled_members(table, start),
      seeds: dict.drop(table.seeds, list.map(members, fn(m) { m.0 })),
      counts: Counts(..table.counts, widened: [
        #(key, why),
        ..list.map(members, fn(member) { #(member.0, why) })
        |> list.append(table.counts.widened)
      ]),
    )
  #(widened, access.put(state, table))
}

// The members computed since `start`, with their entries.
fn members_since(table: Table(call), start: Int) -> List(#(Key, Entry(call))) {
  dict.fold(table.provisional, [], fn(acc, member, value) {
    case value.0 > start {
      True -> [#(member, value.2), ..acc]
      False -> acc
    }
  })
}

// The table once the computation at `depth` is over: its entry no longer open,
// and the caller's own low depth, allowance and exhaustion back.
fn closed(
  table: Table(call),
  key: Key,
  depth: Int,
  outer: Outer,
) -> Table(call) {
  Table(
    ..table,
    open: dict.delete(table.open, key),
    depth: depth,
    low: outer.low,
    allowance: outer.allowance,
    exhausted_low: outer.exhausted_low,
    changed: outer.changed,
  )
}

// The provisional entries computed before `start`.
fn unsettled_members(
  table: Table(call),
  start: Int,
) -> Dict(Key, #(Int, Int, Entry(call))) {
  dict.filter(table.provisional, fn(_, value) { value.0 <= start })
}

// Spend `units` of the allowance of the summary being computed.
pub fn spend(state: state, units: Int, access: Access(call, state)) -> state {
  let table = access.get(state)
  access.put(state, Table(..table, allowance: table.allowance - units))
}

// Whether the summary being computed has spent its allowance.
pub fn exhausted(state: state, access: Access(call, state)) -> Bool {
  access.get(state).allowance <= 0
}

// A summary applied to argument values, read once per summary and arguments:
// the arguments are kept to the depth bound, and the application computed
// from what is kept, so the memoized answer holds for every argument the key
// stands for. The work is the requester's; an application that ran out of it
// is answered `[Unknown]` and not kept.
pub fn instance(
  key: Key,
  args: List(Form),
  state: state,
  access: Access(call, state),
  apply: fn(List(Form), state) -> #(EffectTerm, Form, state),
) -> #(EffectTerm, Form, state) {
  let kept = list.map(args, within(_, depth_bound))
  let table = access.get(state)
  case dict.get(table.instances, #(key, kept)) {
    Ok(#(cost, result)) -> #(
      cost,
      result,
      access.put(
        state,
        Table(
          ..table,
          counts: Counts(
            ..table.counts,
            instances_reused: table.counts.instances_reused + 1,
          ),
        ),
      ),
    )
    Error(Nil) -> {
      let state =
        spend(state, list.fold(kept, 1, fn(n, arg) { n + size(arg) }), access)
      case exhausted(state, access) {
        True -> #(effect_term.unknown(), latent.Unknown(None), state)
        False -> {
          let #(cost, result, state) = apply(kept, state)
          let table = kept_instance(access.get(state), key, kept, cost, result)
          #(cost, result, access.put(state, table))
        }
      }
    }
  }
}

// The table with an application kept, where its requester still had work
// left when it finished.
fn kept_instance(
  table: Table(call),
  key: Key,
  kept: List(Form),
  cost: EffectTerm,
  result: Form,
) -> Table(call) {
  use <- bool.guard(when: table.allowance <= 0, return: table)
  Table(
    ..table,
    instances: dict.insert(table.instances, #(key, kept), #(cost, result)),
    counts: Counts(..table.counts, instantiated: table.counts.instantiated + 1),
  )
}

// A value with every position past `depth` read as `[Unknown]`.
pub fn within(form: Form, depth: Int) -> Form {
  use <- bool.guard(when: depth <= 0, return: latent.Unknown(None))
  let inner = within(_, depth - 1)
  case form {
    latent.Alt(members) -> latent.Alt(list.map(members, inner))
    latent.Tuple(elements) -> latent.Tuple(list.map(elements, inner))
    latent.Data(constructor:, fields:) ->
      latent.Data(constructor, list.map(fields, inner))
    latent.Views(callable:, carried:, origin:) ->
      latent.Views(
        option.map(callable, inner),
        option.map(carried, inner),
        origin,
      )
    latent.Closure(site:, summary:) ->
      latent.Closure(
        site,
        latent.Summary(..summary, result: inner(summary.result)),
      )
    latent.Proj(of:, position:) -> latent.Proj(inner(of), position)
    latent.Applied(of:, args:) ->
      latent.Applied(inner(of), list.map(args, inner))
    latent.Free
    | latent.Never
    | latent.Pending
    | latent.Ref(..)
    | latent.Bounded(_)
    | latent.Unknown(_)
    | latent.Var(_) -> form
  }
}

// How many forms a value holds, for the work it costs to handle.
pub fn size(form: Form) -> Int {
  case form {
    latent.Alt(members)
    | latent.Tuple(members)
    | latent.Data(fields: members, ..) ->
      list.fold(members, 1, fn(n, member) { n + size(member) })
    latent.Views(callable:, carried:, ..) -> {
      let part = fn(form) { option.map(form, size) |> option.unwrap(0) }
      1 + part(callable) + part(carried)
    }
    latent.Closure(summary:, ..) -> 1 + size(summary.result)
    latent.Proj(of:, ..) -> 1 + size(of)
    latent.Applied(of:, args:) ->
      list.fold(args, 1 + size(of), fn(n, arg) { n + size(arg) })
    latent.Free
    | latent.Never
    | latent.Pending
    | latent.Ref(..)
    | latent.Bounded(_)
    | latent.Unknown(_)
    | latent.Var(_) -> 1
  }
}

// The walk of a value expression

// What the walk of a value reads from the checker.
pub type Walker(state) {
  Walker(
    // The target the walk reads on.
    target: String,
    // The module's own function a reference no binding covered names, where
    // there is one.
    local: fn(String) -> Option(QualifiedName),
    // The variable of the parameter in scope a lexical reference names.
    parameter: fn(String, types.LocalScope) -> Option(String),
    // A closure's value, from its body walked with its parameters symbolic.
    closure: fn(List(String), List(types.Captured), List(Statement), state) ->
      #(Form, state),
    // A capture's value: the closure calling its target with its fixed
    // arguments, which are evaluated at each application.
    capture: fn(ArgumentValue, state) -> #(Form, state),
    // A call's result: the callee applied to its arguments' values.
    call: fn(QualifiedName, List(CallArgument), state) -> #(Form, state),
    // A constructor used as a function.
    constructor: fn(state) -> #(Form, state),
  )
}

// The value an argument expression holds, for the function values in it: a
// reference by name, a parameter by its variable, a closure or capture by its
// summary, a choice as the join of its options, and a call by what its callee
// returns. Data is read by the older reader until the walk reaches it.
pub fn value_of(
  value: ArgumentValue,
  walker: Walker(state),
  state: state,
) -> #(Form, state) {
  case value {
    types.FunctionRef(name:) -> #(latent.Ref(name, walker.target), state)
    types.LocalRef(name:, scope: types.ModuleDefinition) ->
      case walker.local(name) {
        Some(name) -> #(latent.Ref(name, walker.target), state)
        None -> #(latent.Unknown(None), state)
      }
    types.LocalRef(name:, scope:) ->
      case walker.parameter(name, scope) {
        Some(variable) -> #(latent.Var(variable), state)
        None -> #(latent.Unknown(None), state)
      }
    types.Closure(params:, captures:, body:) ->
      walker.closure(params, captures, body, state)
    types.Capture(..) -> walker.capture(value, state)
    types.Choice(options:) ->
      list.fold(options, #(latent.Never, state), fn(acc, option) {
        let #(joined, state) = acc
        let #(form, state) = value_of(option, walker, state)
        #(latent.join(joined, form), state)
      })
    types.ReturnedOperator(callee:, args:) | types.CallResult(callee:, args:) ->
      walker.call(callee, args, state)
    types.ConstructorRef -> walker.constructor(state)
    types.ReceiverPath(..)
    | types.Constructed(..)
    | types.Updated(..)
    | types.Composite(..)
    | types.OtherExpression -> #(latent.Unknown(None), state)
  }
}
