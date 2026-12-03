// The summary table over stand-in functions: each has labels of its own and
// calls others, and its summary is its labels with every callee's cost. A
// call into a function still being computed is a call back.

import glance
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/set
import gleeunit/should
import graded
import graded/internal/checker
import graded/internal/effect_term
import graded/internal/flow
import graded/internal/latent
import graded/internal/signatures
import graded/internal/typeinfo
import graded/internal/types.{TLabels, TUnion}
import support

type Table =
  flow.Table(String)

fn access() -> flow.Access(String, Table) {
  flow.Access(get: fn(table) { table }, put: fn(_, table) { table })
}

fn key(name: String) -> flow.Key {
  flow.Key(flow.Named(name), "erlang", flow.Active)
}

fn entry(calls: List(String), cost) -> flow.Entry(String) {
  flow.Entry(calls:, summary: latent.Summary([], cost, latent.Free))
}

fn labels(names: List(String)) -> types.EffectTerm {
  TLabels(set.from_list(names))
}

// Each function by name: its labels, its callees and the work it spends. A
// component keeps its members unless `keeps` is false, where only a reader
// named `outside` reads a member's settled entry.
fn read(
  module: List(#(String, #(List(String), List(String), Int))),
  name: String,
  keeps: Bool,
  table: Table,
) -> #(flow.Read(String), Table) {
  let assert Ok(#(own, callees, work)) = list.key_find(module, name)
  let compute = fn(table) {
    let table = flow.spend(table, work, access())
    use acc, callee <- list.fold(callees, #(entry([name], labels(own)), table))
    let #(so_far, table) = acc
    let #(callee_read, table) = read(module, callee, keeps, table)
    let calls = case callee_read.open {
      True -> ["back:" <> callee]
      False -> callee_read.entry.calls
    }
    let cost = TUnion([so_far.summary.cost, callee_read.entry.summary.cost])
    #(
      entry(
        list.unique(list.append(so_far.calls, calls)),
        effect_term.normalize(cost),
      ),
      table,
    )
  }
  flow.summary(
    key(name),
    table,
    access(),
    flow.Solver(
      compute:,
      pending: entry([], effect_term.pure()),
      widened: fn(_) { entry(["widened"], effect_term.unknown()) },
      keeps_members: keeps,
      settled_answers: keeps || name == "outside",
    ),
  )
}

// The costs of `names`, demanded in that order on one table.
fn costs(module, names: List(String)) -> List(types.EffectTerm) {
  list.map_fold(names, flow.new_table(), fn(table, name) {
    let #(found, table) = read(module, name, True, table)
    #(table, found.entry.summary.cost)
  }).1
}

pub fn a_cycle_settles_to_its_union_in_either_order_test() {
  let module = [
    #("a", #(["A"], ["b"], 1)),
    #("b", #(["B"], ["a"], 1)),
    #("outside", #([], ["a"], 1)),
  ]
  let both = labels(["A", "B"])
  costs(module, ["a", "b", "outside"]) |> should.equal([both, both, both])
  costs(module, ["b", "a", "outside"]) |> should.equal([both, both, both])
  // `c` reads `b` while `b` is computed under `a`, before `B` reaches it.
  let module = [
    #("a", #([], ["c", "b"], 1)),
    #("b", #([], ["a", "d"], 1)),
    #("c", #([], ["b"], 1)),
    #("d", #(["B"], [], 1)),
  ]
  costs(module, ["a", "c"]) |> should.equal([labels(["B"]), labels(["B"])])
}

pub fn a_call_back_is_one_entry_and_a_member_is_expanded_test() {
  let module = [#("a", #(["A"], ["b"], 1)), #("b", #(["B"], ["a"], 1))]
  let #(a, table) = read(module, "a", False, flow.new_table())
  // Outside the cycle, `b` is computed as a head of its own.
  let #(b, _) = read(module, "b", False, table)
  #(a.entry.calls, b.entry.calls)
  |> should.equal(#(["a", "b", "back:a"], ["b", "a", "back:b"]))
}

pub fn a_component_past_the_round_bound_widens_with_its_readers_test() {
  // Every round names one more label: `grow` reads itself and adds the next.
  let solver =
    flow.Solver(
      compute: fn(table) {
        let #(found, table) =
          flow.summary(key("grow"), table, access(), panic_solver())
        let open = found.entry.summary.cost
        let count = case open {
          TLabels(names) -> set.size(names)
          _ -> 0
        }
        let next = labels(["L" <> int.to_string(count)])
        #(entry([], effect_term.normalize(TUnion([open, next]))), table)
      },
      pending: entry([], effect_term.pure()),
      widened: fn(_) { entry(["widened"], effect_term.unknown()) },
      keeps_members: True,
      settled_answers: True,
    )
  let #(found, table) =
    flow.summary(key("grow"), flow.new_table(), access(), solver)
  #(
    found.entry.summary.cost,
    flow.counts(table).widened,
    flow.counts(table).rounds,
  )
  |> should.equal(#(
    effect_term.unknown(),
    [#(key("grow"), flow.RoundsExhausted)],
    flow.round_bound,
  ))
}

pub fn spending_past_the_allowance_widens_only_the_requester_test() {
  let module = [
    #("shared", #(["S"], [], 1)),
    #("heavy", #(["H"], ["shared"], flow.work_bound)),
    #("light", #(["L"], ["shared"], 1)),
  ]
  let expected = [effect_term.unknown(), labels(["L", "S"]), labels(["S"])]
  costs(module, ["heavy", "light", "shared"]) |> should.equal(expected)
  costs(module, ["shared", "light", "heavy"])
  |> should.equal(list.reverse(expected))
}

pub fn an_instance_spent_on_a_drained_allowance_is_not_kept_test() {
  let apply = fn(_args, table) { #(labels(["B"]), latent.Free, table) }
  let args = [latent.Ref(types.QualifiedName("app", "loud"), "erlang")]
  // A requester with nothing left reads `[Unknown]` and keeps nothing.
  let drained = flow.spend(flow.new_table(), flow.work_bound, access())
  let #(cost, _, drained) =
    flow.instance(key("b"), args, drained, access(), apply)
  #(cost, flow.counts(drained).instantiated)
  |> should.equal(#(effect_term.unknown(), 0))
  // A fresh requester computes the same instance exactly, and keeps it.
  let #(cost, _, table) =
    flow.instance(key("b"), args, flow.new_table(), access(), apply)
  let #(again, _, table) = flow.instance(key("b"), args, table, access(), apply)
  #(cost, again, flow.counts(table).instances_reused)
  |> should.equal(#(labels(["B"]), labels(["B"]), 1))
}

pub fn values_past_the_depth_bound_read_unknown_test() {
  let nest = fn(depth) {
    list.fold(list.repeat(Nil, depth), latent.Free, fn(inner, _) {
      latent.Tuple([inner])
    })
  }
  let kept = nest(flow.depth_bound - 1)
  flow.within(kept, flow.depth_bound) |> should.equal(kept)
  flow.within(nest(flow.depth_bound), flow.depth_bound)
  |> should.not_equal(nest(flow.depth_bound))
  flow.within(latent.Tuple([latent.Free]), 1)
  |> should.equal(latent.Tuple([latent.Unknown(None)]))
}

fn panic_solver() -> flow.Solver(String, Table) {
  flow.Solver(
    compute: fn(_) { panic as "the open entry answers" },
    pending: entry([], effect_term.pure()),
    widened: fn(_) { entry([], effect_term.unknown()) },
    keeps_members: True,
    settled_answers: True,
  )
}

// Summaries beside today's returned operators, over the producer shapes a
// module writes: each public producer's callable view must agree.
const producers =
  "
import gleam/io

fn loud() -> Nil { io.println(\"x\") }

pub fn reference() -> fn() -> Nil { loud }

pub fn closure() -> fn() -> Nil { fn() { loud() } }

pub fn decorator(action: fn(fn() -> Nil) -> Nil) -> fn(fn() -> Nil) -> Nil {
  fn(cb) { action(cb) }
}

pub fn identity(base: fn() -> Nil) -> fn() -> Nil { base }

pub fn chosen(flag: Bool) -> fn() -> Nil {
  case flag {
    True -> loud
    False -> fn() { Nil }
  }
}

pub fn recursive(n: Int) -> fn() -> Nil {
  case n {
    0 -> loud
    _ -> recursive(n - 1)
  }
}

pub fn captured() -> fn(Int) -> Nil { apply(loud, _) }

fn apply(f: fn() -> Nil, _n: Int) -> Nil { f() }

pub fn nested() -> fn() -> Nil { closure() }

pub fn count() -> Int { 1 }
"

pub fn summaries_agree_with_todays_returned_operators_test() {
  let assert Ok(module) = glance.module(producers)
  let reading =
    graded.build_type_index(
      dict.from_list([#("app", #("app.gleam", module))]),
      dict.new(),
      types.all_targets(),
    )
    |> typeinfo.reading_for_module("app")
  let views =
    checker.callable_views(
      module,
      "app",
      support.knowledge_base(),
      signatures.from_glance_module("app", module),
      reading,
      types.all_targets(),
    )
  list.filter(views, fn(view) { view.1 != view.2 }) |> should.equal([])
  list.filter(views, fn(view) { result.is_error(view.1) })
  |> list.map(fn(view) { view.0 })
  |> should.equal(["count"])
}
