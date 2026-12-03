// What every function value costs and returns: each function's and each
// closure's summary, computed once per target and lookup view and read by every
// caller; the fixpoint over recursion through calls and function values; the
// memo of summaries applied to argument values; and the work one top-level
// summary may spend. The walk of a value expression reads the checker through a
// `Walker`, the same way the latent language reads a `Host`.

import glance.{type Span, type Statement}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import graded/internal/effect_term
import graded/internal/latent.{type Form, type Summary}
import graded/internal/types.{
  type ArgumentValue, type CallArgument, type EffectTerm, type QualifiedName,
  type Widening, RoundsExhausted, TermsExhausted, WorkExhausted,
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

// How many rounds a recursive component iterates before every member widens.
pub const round_bound = 64

// How many term nodes a recursive component's head may grow to, at least,
// before every member widens: the larger of this and 16 times the size its
// first round computed.
const term_bound = 1024

// How much work one top-level summary may spend: a call collected, a value
// substituted, joined or activated, each counted by its size.
pub const work_bound = 50_000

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
    counts: Counts,
  )
}

// What the table did, for the measurements.
pub type Counts {
  Counts(rounds: Int, widened: List(#(Key, Widening)))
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
    counts: Counts(0, []),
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
// and once it cannot be. A component whose members share one answer,
// `keeps_members`, settles every member with its head, each to the view
// `member` takes of every member's calls beside its own entry;
// any other settles its head alone, and a member is computed again as a head
// of its own when something outside asks for it.
pub type Solver(call, state) {
  Solver(
    compute: fn(state) -> #(Entry(call), state),
    pending: Entry(call),
    widened: fn(Widening) -> Entry(call),
    keeps_members: Bool,
    member: fn(Key, Entry(call), Entry(call)) -> Entry(call),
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
  case
    dict.get(table.settled, key),
    dict.get(table.open, key),
    dict.get(table.provisional, key)
  {
    Ok(entry), _, _ -> #(Read(entry, False), state)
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
  let state = access.put(state, table)
  iterate(key, depth, start, 0, 0, state, access, solver, outer)
}

fn iterate(
  key: Key,
  depth: Int,
  start: Int,
  rounds: Int,
  cap: Int,
  state: state,
  access: Access(call, state),
  solver: Solver(call, state),
  outer: Outer,
) -> #(Entry(call), state) {
  let table = access.get(state)
  let state = access.put(state, Table(..table, changed: False))
  let #(entry, state) = solver.compute(state)
  let size = effect_term.size(entry.summary.cost)
  let cap = case rounds {
    0 -> int.max(term_bound, 16 * size)
    _ -> cap
  }
  let table = access.get(state)
  let table =
    Table(
      ..table,
      counts: Counts(..table.counts, rounds: table.counts.rounds + 1),
    )
  let exhausted = table.allowance <= 0 || table.exhausted_low <= depth
  let previous = case dict.get(table.open, key) {
    Ok(#(_, previous)) -> previous
    Error(Nil) -> solver.pending
  }
  let same = same_entry(entry, previous)
  let moved = !same || { table.changed && table.low == depth }
  let widening = case
    exhausted,
    moved && rounds + 1 >= round_bound,
    moved && size > cap
  {
    True, _, _ -> Ok(WorkExhausted)
    False, True, _ -> Ok(RoundsExhausted)
    False, False, True -> Ok(TermsExhausted)
    False, False, False -> Error(Nil)
  }
  case table.low < depth, widening {
    // A member of a component whose head is further up: read at this value
    // until the head settles, and computed again with it.
    True, _ -> {
      let low = table.low
      let table =
        Table(
          ..closed(table, key, depth, outer),
          provisional: dict.insert(table.provisional, key, #(start, low, entry)),
          low: int.min(outer.low, low),
          changed: outer.changed || table.changed || !same,
          exhausted_low: case exhausted {
            True -> int.min(outer.exhausted_low, low)
            False -> outer.exhausted_low
          },
        )
      #(entry, access.put(state, table))
    }
    False, Ok(why) ->
      settle_widened(
        key,
        depth,
        start,
        why,
        table,
        state,
        access,
        solver,
        outer,
      )
    False, Error(Nil) ->
      case moved {
        False -> {
          let #(entry, table) =
            settle(key, entry, depth, start, table, solver, outer)
          #(entry, access.put(state, table))
        }
        True -> {
          let members = members_since(table, start)
          let table =
            Table(
              ..table,
              open: dict.insert(table.open, key, #(depth, entry)),
              provisional: unsettled_members(table, start),
              seeds: list.fold(members, table.seeds, fn(acc, member) {
                dict.insert(acc, member.0, member.2)
              }),
              low: no_depth,
            )
          iterate(
            key,
            depth,
            start,
            rounds + 1,
            cap,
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
) -> #(Entry(call), Table(call)) {
  let members =
    members_since(table, start)
    |> list.map(fn(member) { #(member.0, member.1, converged(member.2)) })
  let entry = converged(entry)
  let #(entry, settled) = case solver.keeps_members {
    True -> {
      let whole =
        Entry(
          list.sort(members, fn(left, right) { int.compare(left.1, right.1) })
            |> list.flat_map(fn(member) { { member.2 }.calls })
            |> list.append(entry.calls, _)
            |> list.unique,
          entry.summary,
        )
      #(
        solver.member(key, whole, entry),
        list.fold(members, table.settled, fn(acc, member) {
          dict.insert(acc, member.0, solver.member(member.0, whole, member.2))
        }),
      )
    }
    False -> #(entry, table.settled)
  }
  #(
    entry,
    Table(
      ..closed(table, key, depth, outer),
      settled: dict.insert(settled, key, entry),
      provisional: unsettled_members(table, start),
      seeds: dict.drop(table.seeds, list.map(members, fn(m) { m.0 })),
    ),
  )
}

// Whether two rounds reached the same entry: the same summary, and the same
// calls in whatever order they were collected.
fn same_entry(left: Entry(call), right: Entry(call)) -> Bool {
  left.summary.params == right.summary.params
  && left.summary.cost == right.summary.cost
  && latent.agree(left.summary.result, right.summary.result)
  && set.from_list(left.calls) == set.from_list(right.calls)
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
        let #(name, _, entry) = member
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

// An entry with no provisional bottom left in what it returns.
fn converged(entry: Entry(call)) -> Entry(call) {
  Entry(
    ..entry,
    summary: latent.Summary(
      ..entry.summary,
      result: latent.converged(entry.summary.result),
    ),
  )
}

// The members computed since `start`, with their entries.
fn members_since(
  table: Table(call),
  start: Int,
) -> List(#(Key, Int, Entry(call))) {
  dict.fold(table.provisional, [], fn(acc, member, value) {
    case value.0 > start {
      True -> [#(member, value.0, value.2), ..acc]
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

// Spend `units` of the allowance of the summary being computed. Outside any
// summary's computation nothing is spent.
pub fn spend(state: state, units: Int, access: Access(call, state)) -> state {
  let table = access.get(state)
  use <- bool.guard(when: table.depth == 0, return: state)
  access.put(state, Table(..table, allowance: table.allowance - units))
}

// Whether the summary being computed has spent its allowance: it widens once
// its round ends, so nothing it reads after has to be complete.
pub fn exhausted(state: state, access: Access(call, state)) -> Bool {
  let table = access.get(state)
  table.depth > 0 && table.allowance <= 0
}

// Whether the summary `key` names is settled.
pub fn settled(state: state, key: Key, access: Access(call, state)) -> Bool {
  dict.has_key(access.get(state).settled, key)
}

// The walk of a value expression

// What the walk of a value reads from the checker.
pub type Walker(state) {
  Walker(
    // The target the walk reads on.
    target: String,
    // Whether the type of the expression written at a span is proven to hold
    // no function on every target that compiles it.
    free: fn(Span, state) -> #(Bool, state),
    // Whether what calling the function written at a span returns is.
    free_result: fn(Span, state) -> #(Bool, state),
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
    // A join past the join bound collapsed.
    collapse: fn(Form, state) -> #(Form, state),
    // A call's result: the callee applied to its arguments' values.
    call: fn(QualifiedName, List(CallArgument), Span, state) -> #(Form, state),
    // Data, as the reader of data values reads it.
    data: fn(ArgumentValue, Span, state) -> #(Form, state),
  )
}

// The value an expression written at `span` holds, for the function values in
// it: nothing where its type is proven to hold none; a reference by name, a
// parameter by its variable, a closure or capture by its summary, a choice as
// the join of its options, a call by what its callee returns; anything else
// as the reader of data values reads it.
pub fn value_of(
  value: ArgumentValue,
  span: Span,
  walker: Walker(state),
  state: state,
) -> #(Form, state) {
  let #(free, state) = walker.free(span, state)
  use <- bool.guard(when: free, return: #(latent.Free, state))
  case value {
    types.FunctionRef(name:) -> {
      let #(free_result, state) = walker.free_result(span, state)
      #(latent.Ref(name, walker.target, free_result), state)
    }
    types.LocalRef(name:, scope: types.ModuleDefinition) ->
      case walker.local(name) {
        Some(name) -> {
          let #(free_result, state) = walker.free_result(span, state)
          #(latent.Ref(name, walker.target, free_result), state)
        }
        None -> #(latent.Unknown(None), state)
      }
    types.LocalRef(name:, scope:) ->
      case walker.parameter(name, scope) {
        Some(variable) -> #(latent.Var(variable), state)
        None -> walker.data(value, span, state)
      }
    types.Closure(params:, captures:, body:) ->
      walker.closure(params, captures, body, state)
    types.Capture(..) -> walker.capture(value, state)
    types.Choice(options:) -> {
      let #(state, forms) =
        list.map_fold(options, state, fn(state, option) {
          let #(form, state) = value_of(option, span, walker, state)
          #(state, form)
        })
      walker.collapse(latent.join_all(forms), state)
    }
    types.ReturnedOperator(callee:, args:) | types.CallResult(callee:, args:) ->
      walker.call(callee, args, span, state)
    types.ConstructorRef -> #(
      latent.Closure(
        -1,
        latent.Summary([], effect_term.pure(), latent.Unknown(None)),
      ),
      state,
    )
    types.ReceiverPath(..)
    | types.Constructed(..)
    | types.Updated(..)
    | types.Composite(..)
    | types.OtherExpression -> walker.data(value, span, state)
  }
}
