// The summary table over stand-in functions: each has labels of its own and
// calls others, and its summary is its labels with every callee's cost. A
// call into a function still being computed is a call back.

import gleam/int
import gleam/list
import gleam/option.{None}

import gleam/set
import gleam/string
import gleeunit/should
import graded/internal/effect_term
import graded/internal/flow
import graded/internal/latent
import graded/internal/types.{TLabels, TUnion}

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
// component keeps its members unless `keeps` is false.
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
      member: fn(_, head, own) {
        flow.Entry(
          head.calls,
          latent.Summary(
            own.summary.params,
            head.summary.cost,
            own.summary.result,
          ),
        )
      },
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
  // Outside the cycle, `b` is computed as a head of its own, over `a`'s
  // settled entry.
  let #(b, _) = read(module, "b", False, table)
  #(a.entry.calls, b.entry.calls)
  |> should.equal(#(["a", "b", "back:a"], ["b", "a", "back:a"]))
}

// A component of `grow`, which reads its own labels through `mirror` each round
// and names `next` of their count, and `mirror`, which reads `grow`; `outside`
// reads `grow` once it settles. What `grow`, `mirror` and `outside` cost, which
// summaries widened and why, and how many summaries the component computed,
// two a round.
fn grow(next: fn(Int) -> Int) {
  let mirror =
    plain_solver(fn(table) {
      let #(found, table) =
        flow.summary(key("grow"), table, access(), panic_solver())
      #(entry([], found.entry.summary.cost), table)
    })
  let solver =
    plain_solver(fn(table) {
      let #(found, table) = flow.summary(key("mirror"), table, access(), mirror)
      let count = case found.entry.summary.cost {
        TLabels(names) -> set.size(names)
        _ -> 0
      }
      let names =
        int.range(from: 0, to: next(count), with: [], run: fn(acc, n) {
          ["L" <> int.to_string(n), ..acc]
        })
      #(entry([], labels(names)), table)
    })
  let outside =
    plain_solver(fn(table) {
      let #(found, table) =
        flow.summary(key("grow"), table, access(), panic_solver())
      let cost = TUnion([labels(["O"]), found.entry.summary.cost])
      #(entry([], effect_term.normalize(cost)), table)
    })
  let #(grown, table) =
    flow.summary(key("grow"), flow.new_table(), access(), solver)
  let rounds = flow.counts(table).rounds
  let #(mirrored, table) = flow.summary(key("mirror"), table, access(), mirror)
  let #(read, table) = flow.summary(key("outside"), table, access(), outside)
  #(
    [
      grown.entry.summary.cost,
      mirrored.entry.summary.cost,
      read.entry.summary.cost,
    ],
    flow.counts(table).widened,
    rounds,
  )
}

pub fn a_component_past_the_round_bound_widens_with_its_readers_test() {
  let #(costs, widened, rounds) = grow(fn(count) { count + 1 })
  #(costs, widened)
  |> should.equal(
    #(
      [
        effect_term.unknown(),
        effect_term.unknown(),
        effect_term.normalize(TUnion([labels(["O"]), effect_term.unknown()])),
      ],
      [
        #(key("grow"), types.RoundsExhausted),
        #(key("mirror"), types.RoundsExhausted),
      ],
    ),
  )
  rounds |> should.equal(2 * flow.round_bound)
}

// Doubling from one label, the head passes the term bound in its 11th round;
// from 100, it may grow to 16 times its first round, passed in its 6th. Its
// reader widens with it, and the reader outside does not.
pub fn a_component_past_the_term_bound_widens_with_its_readers_test() {
  let widened = #(
    [
      effect_term.unknown(),
      effect_term.unknown(),
      effect_term.normalize(TUnion([labels(["O"]), effect_term.unknown()])),
    ],
    [
      #(key("grow"), types.TermsExhausted),
      #(key("mirror"), types.TermsExhausted),
    ],
  )
  [1, 100]
  |> list.map(fn(first) {
    let #(costs, reasons, rounds) =
      grow(fn(count) { int.max(first, 2 * count) })
    #(#(costs, reasons), rounds)
  })
  |> should.equal([#(widened, 2 * 11), #(widened, 2 * 6)])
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

// A summary is charged for each application it makes, at one unit plus
// its arguments' size, every round it computes. A requester computing two
// rounds, each spending half its allowance less that debit before applying
// `b`, runs out exactly and widens; one unit less and it settles, and the same
// requester reading `b`'s cost as a constant instead of applying it settles
// too. `b`, computed on an allowance of its own, never widens.
pub fn an_application_debits_its_requester_test() {
  let b =
    plain_solver(fn(table) {
      let table = flow.spend(table, 10, access())
      #(entry(["b"], labels(["B"])), table)
    })
  let host =
    latent.Host(..table_host(), apply_ref: fn(form, _args, table) {
      let assert latent.Ref(name:, ..) = form
      let #(read, table) = flow.summary(key(name.function), table, access(), b)
      #(read.entry.summary.cost, read.entry.summary.result, table)
    })
  let arg = latent.Bounded(labels(["X"]))
  let debit = 1 + latent.size(arg)
  let requester = fn(drain, applies) {
    plain_solver(fn(table) {
      let table = flow.spend(table, drain, access())
      let #(cost, table) = case applies {
        True -> {
          let #(cost, _, table) =
            latent.apply(
              latent.Ref(types.QualifiedName("app", "b"), "erlang", False),
              [arg],
              host,
              table,
            )
          #(cost, table)
        }
        False -> #(labels(["B"]), table)
      }
      #(entry([], cost), table)
    })
  }
  let edge = flow.work_bound / 2 - debit
  let solvers = [
    #("edge", requester(edge, True)),
    #("spare", requester(edge - 1, True)),
    #("constant", requester(edge, False)),
    #("b", b),
  ]
  let run = fn(order) {
    let #(table, costs) =
      list.map_fold(order, flow.new_table(), fn(table, name) {
        let assert Ok(solver) = list.key_find(solvers, name)
        let #(read, table) = flow.summary(key(name), table, access(), solver)
        #(table, #(name, read.entry.summary.cost))
      })
    #(
      list.sort(costs, fn(left, right) { string.compare(left.0, right.0) }),
      flow.counts(table).widened,
    )
  }
  let expected = #(
    [
      #("b", labels(["B"])),
      #("constant", labels(["B"])),
      #("edge", effect_term.unknown()),
      #("spare", labels(["B"])),
    ],
    [#(key("edge"), types.WorkExhausted)],
  )
  #(
    run(["edge", "spare", "constant", "b"]),
    run(["b", "constant", "spare", "edge"]),
  )
  |> should.equal(#(expected, expected))
}

// A function that returns a closure returning what the function returns
// itself: the provisional bottom it reads of itself settles, nested, as a
// value nothing reaches, and a later read finds it settled that way.
pub fn a_surviving_provisional_bottom_settles_as_never_test() {
  let solver =
    flow.Solver(
      compute: fn(table) {
        let #(found, table) =
          flow.summary(key("loop"), table, access(), panic_solver())
        let inner = case found.entry.summary.result {
          latent.Closure(summary:, ..) -> summary.result
          other -> other
        }
        #(returning(returns(inner)), table)
      },
      pending: returning(latent.Pending),
      widened: fn(_) { returning(latent.Unknown(None)) },
      keeps_members: True,
      member: fn(_, _, own) { own },
    )
  let #(found, table) =
    flow.summary(key("loop"), flow.new_table(), access(), solver)
  found.entry.summary.result
  |> should.equal(returns(latent.Never))
  flow.summary(key("loop"), table, access(), panic_solver()).0
  |> should.equal(flow.Read(found.entry, False))
}

// `a` and `b` return each other's result inside one more closure every round, so
// their component never settles and widens; `outside` reads `a` once it has,
// and holds the widened answer, no provisional bottom, without widening.
pub fn a_reader_outside_a_widening_component_reads_no_provisional_bottom_test() {
  let #(outside, table) = pair_reader("outside", flow.new_table())
  outside.entry.summary.result
  |> should.equal(returns(latent.Unknown(None)))
  let widened = flow.counts(table).widened
  #(
    list.length(widened),
    list.contains(widened, #(key("a"), types.RoundsExhausted)),
    list.contains(widened, #(key("b"), types.RoundsExhausted)),
  )
  |> should.equal(#(2, True, True))
}

// `name` returning a closure that returns what the function it reads returns:
// `a` reads `b`, `b` reads `a`, and `outside` reads `a`.
fn pair_reader(name: String, table: Table) -> #(flow.Read(String), Table) {
  let reads = case name {
    "a" -> "b"
    _ -> "a"
  }
  flow.summary(
    key(name),
    table,
    access(),
    flow.Solver(
      compute: fn(table) {
        let #(found, table) = pair_reader(reads, table)
        #(returning(returns(found.entry.summary.result)), table)
      },
      pending: returning(latent.Pending),
      widened: fn(_) { returning(latent.Unknown(None)) },
      keeps_members: True,
      member: fn(_, _, own) { own },
    ),
  )
}

// A summary whose body collects no call but applies a closure returning more
// nested closures than the allowance holds: the application's own work
// exhausts the allowance, and the summary widens for that reason.
pub fn an_application_spending_the_allowance_widens_its_requester_test() {
  let big =
    returns(
      list.fold(list.repeat(Nil, flow.work_bound), latent.Free, fn(inner, _) {
        returns(inner)
      }),
    )
  let solver =
    plain_solver(fn(table) {
      let #(_, first, table) = latent.apply(big, [], table_host(), table)
      let #(cost, second, table) = latent.apply(big, [], table_host(), table)
      #(
        flow.Entry(
          [],
          latent.Summary([], cost, latent.Alt([returns(first), second])),
        ),
        table,
      )
    })
  let #(found, table) =
    flow.summary(key("applies"), flow.new_table(), access(), solver)
  #(found.entry.calls, flow.counts(table).widened)
  |> should.equal(#(["widened"], [#(key("applies"), types.WorkExhausted)]))
}

// A closure taking nothing, costing nothing, and returning `result`.
fn returns(result: latent.Form) -> latent.Form {
  latent.Closure(1, latent.Summary([], effect_term.pure(), result))
}

// A host that charges the table and reads nothing else.
fn table_host() -> latent.Host(Table) {
  latent.Host(
    apply_ref: fn(_, _, _) { panic as "no named function" },
    deep_ref: fn(_, _) { panic as "no named function" },
    summary_ref: fn(_, _, _) { panic as "no named function" },
    summary_var: fn(_) { panic as "no parameter" },
    print_ref: fn(_, _, _, _) { panic as "no named function" },
    apply_var: fn(_, _, _) { panic as "no parameter" },
    var_term: fn(_) { panic as "no parameter" },
    deep_var: fn(_) { panic as "no parameter" },
    spend: fn(table, units) { flow.spend(table, units, access()) },
    exhausted: flow.exhausted(_, access()),
  )
}

fn panic_solver() -> flow.Solver(String, Table) {
  plain_solver(fn(_) { panic as "the open entry answers" })
}

// An entry costing nothing and returning `result`.
fn returning(result: latent.Form) -> flow.Entry(String) {
  flow.Entry([], latent.Summary([], effect_term.pure(), result))
}

// A solver over `compute` whose members keep their own entries.
fn plain_solver(
  compute: fn(Table) -> #(flow.Entry(String), Table),
) -> flow.Solver(String, Table) {
  flow.Solver(
    compute:,
    pending: entry([], effect_term.pure()),
    widened: fn(_) { entry(["widened"], effect_term.unknown()) },
    keeps_members: True,
    member: fn(_, _, own) { own },
  )
}
