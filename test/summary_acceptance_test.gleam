// A program read through function summaries, beside a foreign `app/ffi` whose
// `shout` prints and `write` writes a file. Each module follows a `== <module>`
// line and has a printing `loud` and a quiet `quiet`; after `== spec` its spec,
// after an optional `== toml` lines added to its `gleam.toml`, and after
// `== reads` one answer per line: `effect <function> <answer>`, `why
// <function> <row>` printed once, or `passes`/`fails <function>`, the verdict
// of the `check` lines the spec holds for a function `effect` reads.

import answer_census
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import graded
import graded/internal/effect_term
import graded/internal/latent
import graded/internal/types
import support

const ffi =
  "pub type Box { Box(go: fn() -> Nil) }
@external(erlang, \"m\", \"shout\") pub fn shout() -> Nil
@external(erlang, \"m\", \"write\") pub fn write() -> Nil
@external(erlang, \"m\", \"say\") pub fn say(s: String) -> Nil
@external(erlang, \"m\", \"run_any\") pub fn run_any(x: a) -> Nil
@external(erlang, \"m\", \"each\") pub fn each(list: List(a), f: fn(a) -> Nil) -> Nil
@external(erlang, \"m\", \"keep\") pub fn keep(xs: List(a), f: fn(a) -> Nil) -> Nil
@external(erlang, \"m\", \"ground\") pub fn ground(list: List(a), f: fn(a) -> Nil) -> Nil
@external(erlang, \"m\", \"make\") pub fn make(f: fn() -> Nil, g: fn() -> Nil) -> fn() -> Nil
@external(erlang, \"m\", \"bundle\") pub fn bundle(items: List(a), cb: fn(a) -> Nil) -> fn() -> Nil
@external(erlang, \"m\", \"bundle2\") pub fn bundle2(items: List(a), cb: fn(a) -> Nil) -> fn() -> Nil
"

const ffi_spec =
  "assume app/ffi.shout : [Stdout]
assume app/ffi.write : [File]
assume app/ffi.say : [Stdout]
assume app/ffi.run_any : []
assume app/ffi.each(list: [l], f: [f]) : [f] where runs : [], relay : f(l)
"

fn program(text: String) -> Nil {
  read_program(text) |> should.equal([])
}

// The reads of `text` that do not hold, each beside what was read instead.
fn read_program(text: String) -> List(String) {
  let sections =
    string.split(text, "\n== ")
    |> list.filter_map(fn(section) { string.split_once(section, "\n") })
  let section = fn(title) {
    list.key_find(sections, title) |> result.unwrap("")
  }
  let modules =
    list.filter(sections, fn(module) {
      module.0 != "spec" && module.0 != "reads" && module.0 != "toml"
    })
    |> list.map(fn(module) {
      #(
        "app/" <> module.0 <> ".gleam",
        "import app/ffi\nfn loud() -> Nil { ffi.shout() }\nfn quiet() -> Nil { Nil }\n"
          <> module.1,
      )
    })
  let root =
    support.write_fixture("build/summary_values", [
      #("gleam.toml", "name = \"app\"\n" <> section("toml")),
      #("app.graded", ffi_spec <> section("spec")),
      #("app/ffi.gleam", ffi),
      ..modules
    ])
  let assert Ok(commands) = graded.census_commands(root)
  let problems =
    string.split(section("reads"), "\n")
    |> list.filter(fn(line) { line != "" })
    |> list.filter_map(fn(line) {
      let assert [kind, function, ..rest] = string.split(line, " ")
      let text = string.join(rest, " ")
      let lines = fn(command) {
        command(root, "app/" <> function)
        |> result.unwrap("")
        |> string.split("\n")
        |> list.map(string.trim)
      }
      let verdict = fn(expected) {
        let read =
          list.any(lines(graded.run_effect), string.starts_with(
            _,
            "effects app/" <> function <> " ",
          ))
        case read, check_verdict(commands, "app/" <> function) {
          True, found if found == expected -> Ok(Nil)
          read, found -> Error(#(read, found))
        }
      }
      let outcome = case kind {
        "effect" -> {
          let found =
            lines(graded.run_effect)
            |> list.filter(string.starts_with(_, "effects "))
          case found == ["effects app/" <> function <> " : " <> text] {
            True -> Ok(Nil)
            False -> Error(string.inspect(found))
          }
        }
        "why" ->
          case list.count(lines(graded.run_why), fn(row) { row == text }) {
            1 -> Ok(Nil)
            count -> Error(int.to_string(count) <> " rows")
          }
        "passes" -> verdict(Passed) |> result.map_error(string.inspect)
        "fails" -> verdict(Failed) |> result.map_error(string.inspect)
        _ -> Error("no such read")
      }
      case outcome {
        Ok(Nil) -> Error(Nil)
        Error(found) -> Ok(line <> " => " <> found)
      }
    })
  support.cleanup(root)
  problems
}

// What the `check` lines over one function answer.
type Verdict {
  Passed
  Failed
  // The spec holds no `check` line for the function.
  Missing
  // No target the package is read on builds the function.
  Inapplicable
}

// The verdict of every `check` line over `function`, on every target: failed
// where one fails, inapplicable where none applies, passed otherwise.
fn check_verdict(commands: graded.CensusCommands, function: String) -> Verdict {
  let verdicts =
    list.filter(commands.checks, fn(check) { { check.1 }.function == function })
    |> list.flat_map(fn(check) { list.map(check.2, fn(entry) { entry.1 }) })
  case
    verdicts,
    list.contains(verdicts, graded.CensusFailed),
    list.all(verdicts, fn(verdict) { verdict == graded.CensusInapplicable })
  {
    [], _, _ -> Missing
    _, True, _ -> Failed
    _, False, True -> Inapplicable
    _, False, False -> Passed
  }
}

// A choice between a known callable and one an opaque producer returns keeps
// the known one's charge beside the unknown: two named arms, an inline
// closure, a let-bound closure, and the choice handed on by another producer,
// each with its clause.
pub fn a_choice_with_an_unknown_arm_keeps_its_known_arm_test() {
  program(
    "
== arms
@external(erlang, \"arms_ffi\", \"produce\") pub fn produce() -> fn() -> Nil
pub fn pick(flag: Bool) -> fn() -> Nil {
  case flag {
    True -> ffi.shout
    False -> produce()
  }
}
pub fn apply(flag: Bool) -> Nil { pick(flag)() }
pub fn escape(flag: Bool) -> Nil { ffi.run_any(pick(flag)) }
pub fn main() -> Nil { apply(True) }
pub fn forward(flag: Bool) -> fn() -> Nil { pick(flag) }
pub fn through(flag: Bool) -> Nil { forward(flag)() }
== inline
@external(erlang, \"inline_ffi\", \"produce\") pub fn produce() -> fn() -> Nil
pub fn pick(flag: Bool) -> fn() -> Nil {
  case flag {
    True -> fn() { ffi.shout() }
    False -> produce()
  }
}
pub fn apply(flag: Bool) -> Nil { pick(flag)() }
== bound
@external(erlang, \"bound_ffi\", \"produce\") pub fn produce() -> fn() -> Nil
pub fn pick(flag: Bool) -> fn() -> Nil {
  let printing = fn() { ffi.shout() }
  case flag {
    True -> printing
    False -> produce()
  }
}
pub fn apply(flag: Bool) -> Nil { pick(flag)() }
== spec
assume app/arms.produce : []
assume app/inline.produce : []
assume app/bound.produce : []
== reads
effect arms.pick [] where returns : [Stdout, Unknown]
effect arms.apply [Stdout, Unknown]
effect arms.escape [Stdout, Unknown]
effect arms.main [Stdout, Unknown]
why arms.apply calls a function returned by `pick` with unresolved effects [Stdout, Unknown]
effect arms.forward [] where returns : [Stdout, Unknown]
effect arms.through [Stdout, Unknown]
effect inline.pick [Stdout] where returns : [Stdout, Unknown]
effect inline.apply [Stdout, Unknown]
effect bound.pick [Stdout] where returns : [Stdout, Unknown]
effect bound.apply [Stdout, Unknown]
",
  )
}

// A choice of functions held in a record field and handed to a callee whose
// line runs it is read option by option and joined, as a let-bound choice and
// a choice passed directly are: the record nested in another, an option that
// is itself a let-bound choice, and an inline closure option read the same.
pub fn a_choice_held_in_a_field_is_read_option_by_option_test() {
  program(
    "
== held
pub type Holder { Holder(run: fn() -> Nil) }
pub type Outer { Outer(inner: Holder) }
@external(erlang, \"held_ffi\", \"each\") pub fn each(f: fn() -> Nil) -> Nil
pub fn field(flag: Bool) -> Nil {
  let h = Holder(run: case flag { True -> ffi.shout False -> ffi.write })
  each(h.run)
}
pub fn local(flag: Bool) -> Nil {
  let f = case flag { True -> ffi.shout False -> ffi.write }
  each(f)
}
pub fn direct(flag: Bool) -> Nil {
  each(case flag { True -> ffi.shout False -> ffi.write })
}
pub fn nested(flag: Bool) -> Nil {
  let o = Outer(Holder(run: case flag { True -> ffi.shout False -> ffi.write }))
  each(o.inner.run)
}
pub fn of_local(a: Bool, b: Bool) -> Nil {
  let first = case a { True -> ffi.shout False -> ffi.write }
  let h = Holder(run: case b { True -> first False -> ffi.shout })
  each(h.run)
}
pub fn closure(flag: Bool) -> Nil {
  let h = Holder(run: case flag { True -> fn() { ffi.shout() } False -> ffi.write })
  each(h.run)
}
== spec
assume app/held.each(f: [f]) : [f]
== reads
effect held.field [File, Stdout]
effect held.local [File, Stdout]
effect held.direct [File, Stdout]
effect held.nested [File, Stdout]
effect held.of_local [File, Stdout]
effect held.closure [File, Stdout]
",
  )
}

// A wrapper hands its record on to the function that calls a field three
// levels down: the path arrives from an ordinary callee and is kept, and the
// check passes. A function that calls itself one field further each time still
// has its path cut past three levels.
pub fn a_path_only_a_call_back_grows_is_cut_test() {
  program(
    "
== paths
pub type Leaf { Leaf(run: fn() -> Nil) }
pub type Middle { Middle(leaf: Leaf) }
pub type Outer { Outer(middle: Middle) }
pub type Chain { Chain(run: fn() -> Nil, next: Chain) }
fn bottom(x: Outer) -> Nil { x.middle.leaf.run() }
fn middle(x: Outer) -> Nil { bottom(x) }
pub fn main() -> Nil { middle(Outer(Middle(Leaf(ffi.shout)))) }
pub fn walk(c: Chain) -> Nil {
  c.run()
  walk(c.next)
}
== spec
check app/paths.main : [Stdout]
== reads
effect paths.main [Stdout]
passes paths.main
why paths.main calls field `run` on `x.middle.leaf` with effects [Stdout] (from your spec's `assume` line)
why paths.walk app/paths.walk has effects [Unknown, c.next.next.next.run, c.next.next.run, c.next.run, c.run]
",
  )
}

// A capture's fixed argument runs at each application; a returned thunk
// escapes to the runner it is handed to; an operator's callback runs what the
// operator hands it; a choice and an alias read as their options do. A relay
// binds its callback and adds no charge, and the same line without the relay
// leaves what its result carries unknown; a local function returning that
// result reads unknown where it escapes. An unbounded callback is charged
// under `runs : []`; `runs` and `relay` share a line; a ground bound answers
// for its callback; each result view is bound by its own statement. Each path
// to a declared function names one contributor, and an inline closure is read
// where it is built too; a field call charges what its arguments carry unless
// its value is a quiet named function.
pub fn function_values_read_through_their_summaries_test() {
  program(
    "
== capture
fn drop(_side: Nil, _value: Int) -> Nil { Nil }
pub fn make() -> fn(Int) -> Nil { drop(loud(), _) }
== escape
pub type Box { Box(make: fn() -> fn() -> Nil) }
@external(erlang, \"escape_ffi\", \"run\") fn run(box: Box) -> Nil
pub fn main() -> Nil { run(Box(fn() { fn() { ffi.shout() } })) }
== operator
fn apply_next(k: fn(fn() -> Nil) -> Nil) -> Nil { k(loud) }
fn apply_quiet(k: fn(fn() -> Nil) -> Nil) -> Nil { k(quiet) }
fn ignore_next(op: fn(fn(fn() -> Nil) -> Nil) -> Nil) -> Nil { op(fn(_next) { ffi.shout() }) }
fn call_next(op: fn(fn(fn() -> Nil) -> Nil) -> Nil) -> Nil { op(fn(next) { next() }) }
pub fn ignored() -> Nil { ignore_next(apply_next) }
pub fn active() -> Nil { call_next(apply_next) }
pub fn active_quiet() -> Nil { call_next(apply_quiet) }
== choice
fn invoke(f: fn() -> Nil) -> Nil { f() }
pub fn mixed(flag: Bool) -> Nil {
  let selected = case flag {
    True -> invoke
    False -> fn(_f: fn() -> Nil) { Nil }
  }
  selected(quiet)
}
== alias
pub fn main() -> Nil {
  let run = ffi.run_any
  run([fn() { ffi.shout() }])
}
== relay
fn run_box(box: ffi.Box) -> Nil { box.go() }
fn call_it(f: fn() -> Nil) -> Nil { f() }
pub fn build() -> fn() -> Nil { ffi.bundle([ffi.Box(loud)], run_box) }
pub fn built_escape() -> Nil { ffi.run_any(build()) }
pub fn simple() -> fn() -> Nil { ffi.bundle([loud], call_it) }
pub fn simple_escape() -> Nil { ffi.run_any(simple()) }
pub fn activated() -> Nil { ffi.run_any(ffi.bundle([loud], call_it)) }
pub fn activated_quiet() -> Nil { ffi.run_any(ffi.bundle([quiet], call_it)) }
pub fn unrelayed() -> Nil { ffi.run_any(ffi.bundle2([loud], call_it)) }
== unbounded
@external(erlang, \"policy_ffi\", \"run\") fn run(data _box: ffi.Box, callback cb: fn() -> Nil) -> Nil
pub fn main() -> Nil { run(ffi.Box(quiet), loud) }
== lines
fn call_it(g: fn() -> Nil) -> Nil { g() }
fn ignore(_g: fn() -> Nil) -> Nil { ffi.write() }
pub fn both() -> Nil { ffi.keep([ffi.shout], ignore) }
pub fn grounded() -> Nil { ffi.ground([ffi.write], call_it) }
pub fn relayed() -> Nil { ffi.each([ffi.write], call_it) }
pub fn views() -> Nil {
  let h = ffi.make(ffi.shout, ffi.write)
  h()
}
== paths
pub type Handler { Handler(run: fn(fn() -> Nil) -> Nil) }
fn loud_item(_item: Int) -> Nil { ffi.shout() }
pub fn direct() -> Nil { ffi.shout() }
pub fn aliased() -> Nil {
  let shout = ffi.shout
  shout()
}
pub fn captured() -> Nil { ffi.each([\"x\"], ffi.say(_)) }
pub fn alternative(flag: Bool) -> Nil {
  let f = case flag {
    True -> ffi.shout
    False -> ffi.write
  }
  f()
}
pub fn field(handler: Handler) -> Nil { handler.run(ffi.shout) }
pub fn applied() -> Nil { ffi.each([1], loud_item) }
pub fn overlapped() -> Nil { ffi.each([1], fn(_item) { ffi.shout() }) }
== runner
pub type Runner { Runner(run: fn(fn() -> Nil) -> Nil) }
fn skip(_callback: fn() -> Nil) -> Nil { Nil }
pub fn go() -> Nil {
  let runner = Runner(fn(_callback: fn() -> Nil) { Nil })
  runner.run(ffi.shout)
}
pub fn control() -> Nil {
  let runner = Runner(skip)
  runner.run(ffi.shout)
}
== spec
assume app/escape.run : []
check app/capture.make : [Stdout] where returns : []
check app/choice.mixed : []
assume app/ffi.bundle(items: [item], cb: [c]) : [] where runs : [], relay : c(item), carries : [c]
assume app/ffi.bundle2(items: [item], cb: [c]) : [] where runs : [], carries : [c]
check app/relay.build : []
assume app/unbounded.run(data: [b]) : [] where runs : []
assume app/ffi.keep(xs: [x], f: [f]) : [f] where runs : [x], relay : f(x)
assume app/ffi.ground(list: [l], f: []) : [] where runs : []
assume app/ffi.make(f: [a], g: [b]) : [a]
assume app/ffi.make(g: [y]) where returns : [y]
assume app/paths.Handler.run : []
check app/runner.go : []
check app/runner.control : []
== reads
effect capture.make [Stdout] where returns : [Stdout]
fails capture.make
effect escape.main [Stdout]
why escape.main passes a record to `app/escape.run`, which may run it, with effects [Stdout]
effect operator.ignored [Stdout]
effect operator.active [Stdout]
why operator.active calls parameter `op` with effects [Stdout]
effect operator.active_quiet []
passes choice.mixed
why alias.main calls app/ffi.run_any with effects [] (from your spec's `assume` line)
why alias.main passes a list or tuple to `app/ffi.run_any`, which may run it, with effects [Stdout]
passes relay.build
effect relay.built_escape [Unknown]
effect relay.simple_escape [Unknown]
effect relay.activated [Stdout]
effect relay.activated_quiet []
effect relay.unrelayed [Unknown]
effect unbounded.main [Stdout]
why unbounded.main calls app/unbounded.run with effects [] (from your spec's `assume` line)
why unbounded.main passes `loud` to `app/unbounded.run`, which may run it, with effects [Stdout]
effect lines.both [File, Stdout]
why lines.both passes a list or tuple to `app/ffi.keep`, which may run it, with effects [Stdout]
effect lines.grounded []
effect lines.relayed [File]
effect lines.views [File, Stdout]
why lines.views calls app/ffi.make with effects [Stdout] (from your spec's `assume` line)
why lines.views calls a function returned by `app/ffi.make` with effects [File] (from your spec's `assume` line)
why paths.direct calls app/ffi.shout with effects [Stdout] (from your spec's `assume` line)
why paths.aliased calls app/ffi.shout with effects [Stdout] (from your spec's `assume` line)
why paths.captured calls app/ffi.each with effects [Stdout] (from your spec's `assume` line)
why paths.alternative calls app/ffi.shout with effects [Stdout] (from your spec's `assume` line)
why paths.alternative calls app/ffi.write with effects [File] (from your spec's `assume` line)
why paths.field calls field `run` on `handler` with effects [] (from a field `assume` in your spec)
why paths.field passes `app/ffi.shout` to `handler.run`, which may run it, with effects [Stdout]
why paths.applied calls app/ffi.each with effects [Stdout] (from your spec's `assume` line)
why paths.overlapped calls app/ffi.each with effects [Stdout] (from your spec's `assume` line)
why paths.overlapped calls app/ffi.shout with effects [Stdout] (from your spec's `assume` line)
effect runner.go [Stdout]
why runner.go calls field `run` on `runner` with effects []
why runner.go passes `app/ffi.shout` to `runner.run`, which may run it, with effects [Stdout]
fails runner.go
passes runner.control
",
  )
}

// A returned function applied to a flag and a callback binds the callback by
// its position: the producer's written return type says it, else the type of
// the applied expression; a quiet callback is the control. An operator with
// one binder per parameter binds them in order, the flag's carrying nothing
// (`mismatched`); one whose binders match neither the callback positions nor
// the parameters leaves the application unresolved (`uneven`).
pub fn a_returned_functions_callback_binds_by_position_test() {
  program(
    "
== producer
pub fn make() -> fn(Bool, fn() -> Nil) -> Nil { fn(_flag, cb) { cb() } }
pub fn first() -> fn(fn() -> Nil, Bool) -> Nil { fn(cb, _flag) { cb() } }
pub fn inferred() { fn(_flag: Bool, cb: fn() -> Nil) { cb() } }
@external(erlang, \"p\", \"hidden\") pub fn hidden() -> fn(Bool, fn() -> Nil) -> Nil
@external(erlang, \"p\", \"uneven\") pub fn uneven() -> fn(Bool, fn() -> Nil) -> Nil
== gap
import app/producer
pub fn main() -> Nil { producer.make()(True, loud) }
pub fn control() -> Nil { producer.make()(True, quiet) }
pub fn first() -> Nil { producer.first()(loud, True) }
pub fn inferred() -> Nil { producer.inferred()(True, loud) }
pub fn bound() -> Nil {
  let h = producer.inferred()
  h(True, loud)
}
pub fn choose(flag: Bool) -> Nil {
  case flag {
    True -> producer.inferred()
    False -> producer.inferred()
  }(flag, loud)
}
pub fn mismatched() -> Nil { producer.hidden()(True, loud) }
pub fn uneven() -> Nil { producer.uneven()(True, loud) }
== spec
assume app/producer.hidden : [] where returns : fn(a, b) -> [a, b]
assume app/producer.uneven : [] where returns : fn(a, b, c) -> [a, b, c]
check app/gap.main : []
check app/gap.control : []
== reads
effect producer.make [] where returns : fn(cb) -> [cb]
effect gap.main [Stdout]
fails gap.main
effect gap.control []
passes gap.control
effect gap.first [Stdout]
effect gap.inferred [Stdout]
effect gap.bound [Stdout]
effect gap.choose [Stdout]
effect gap.mismatched [Stdout]
effect gap.uneven [Unknown]
",
  )
}

// A let-bound closure called by name adds what its arguments bring through
// the parameters its body runs: a printing input and a quiet one handed to a
// higher-order callee, and each wrapped in a closure that runs that callee.
// What its body does by itself stays the contributor of the site that writes
// it, beside the call's own: the parameter it hands on reads `[Unknown]`
// there, and the printing call it makes is that site's.
pub fn a_let_bound_closure_call_charges_its_inputs_test() {
  program(
    "
== invoke
fn run(cb: fn() -> Nil) -> Nil { cb() }
pub fn active() -> Nil {
  let h = fn(g: fn() -> Nil) { run(g) }
  h(loud)
}
pub fn control() -> Nil {
  let h = fn(g: fn() -> Nil) { run(g) }
  h(quiet)
}
pub fn nested() -> Nil {
  let h = fn(g: fn() -> Nil) { g() }
  h(fn() { run(loud) })
}
pub fn nested_control() -> Nil {
  let h = fn(g: fn() -> Nil) { g() }
  h(fn() { run(quiet) })
}
pub fn overlap() -> Nil {
  let h = fn(g: fn() -> Nil) {
    loud()
    g()
  }
  h(quiet)
}
== reads
effect invoke.active [Stdout, Unknown]
why invoke.active calls parameter `cb` with unresolved effects [Unknown]
why invoke.active calls a let-bound function value with effects [Stdout]
effect invoke.control [Unknown]
why invoke.control calls parameter `cb` with unresolved effects [Unknown]
why invoke.control calls a let-bound function value with effects []
effect invoke.nested [Stdout]
why invoke.nested calls parameter `cb` with effects [Stdout]
why invoke.nested calls a let-bound function value with effects [Stdout]
effect invoke.nested_control []
why invoke.nested_control calls parameter `cb` with effects []
why invoke.nested_control calls a let-bound function value with effects []
effect invoke.overlap [Stdout]
why invoke.overlap calls app/ffi.shout with effects [Stdout] (from your spec's `assume` line)
why invoke.overlap calls a let-bound function value with effects []
",
  )
}

// One access, `m.f` where a parameter `m` shadows the module `m`, read on both
// targets of one analysis: girard reads the module once per target, since a
// function is gated to each. Erlang proves the field in both functions;
// JavaScript declines `go`, which calls an Erlang-only helper, so the same
// access span is unresolved there, and `go` is charged `[Unknown]` with that
// reason instead of the field's `[Stdout]` the Erlang reading alone gives.
// `plain`, read alike on both, keeps the field's charge.
pub fn a_shadowed_access_read_otherwise_on_a_target_is_unknown_test() {
  let root =
    support.write_fixture("build/summary_targets", [
      #(
        "gleam.toml",
        "name = \"app\"\n\n[tools.graded]\ntargets = [\"erlang\", \"javascript\"]\n",
      ),
      #("app.graded", "assume app/shadow.Box.f : [Stdout]\n"),
      #("m.gleam", "pub fn f() -> Nil {\n  Nil\n}\n"),
      #(
        "app/shadow.gleam",
        "import m

pub type Box {
  Box(f: fn() -> Nil)
}

@target(erlang)
fn helper() -> Nil {
  Nil
}

@target(javascript)
fn js_helper() -> Nil {
  Nil
}

pub fn go(m: Box) -> Nil {
  helper()
  m.f()
}

pub fn plain(m: Box) -> Nil {
  m.f()
}
",
      ),
    ])
  let rows = fn(function) {
    let assert Ok(why) = graded.run_why(root, "app/shadow." <> function)
    string.split(why, "\n") |> list.map(string.trim) |> list.take(2)
  }
  #(rows("go"), rows("plain"))
  |> should.equal(
    #(
      [
        "app/shadow.go has effects that could not be determined: [Unknown]",
        "calls field `f` on `m`, which also names the module `m`, and for which the type inference did not establish the module-or-field reading (read otherwise on javascript), with unresolved effects [Unknown]",
      ],
      [
        "app/shadow.plain has effects [Stdout]",
        "calls field `f` on `m` with effects [Stdout] (from a field `assume` in your spec)",
      ],
    ),
  )
  support.cleanup(root)
}

// A closure, inline or returned, is read on the targets of the definition
// it is written in, as that definition is: `make` and `inline`, built on
// Erlang alone, prove the field there, as `direct` does, and JavaScript, which
// leaves them out of its build, is no evidence against it. An external's
// Gleam body is read where it runs: `fallback`'s body calls a helper built on
// JavaScript alone, which is the only target the body runs on; `compiling`,
// a program the compiler builds on both targets, calls a helper built on both
// beside the same shadowed access.
pub fn a_closure_is_read_on_its_definitions_targets_test() {
  let root =
    support.write_fixture("build/summary_gated_closure", [
      #(
        "gleam.toml",
        "name = \"app\"\n\n[tools.graded]\ntargets = [\"erlang\", \"javascript\"]\n",
      ),
      #(
        "app.graded",
        "assume app/shadow.Box.f : [Stdout]
assume app/shadow.fallback : []
assume app/shadow.compiling : []
check app/shadow.make : [] where returns : [Stdout]
check app/shadow.inline : [Stdout]
check app/shadow.direct : [Stdout]
check app/shadow.fallback : [Stdout]
check app/shadow.compiling : [Stdout]
",
      ),
      #("m.gleam", "pub fn f() -> Nil {\n  Nil\n}\n"),
      #(
        "app/shadow.gleam",
        "import m

pub type Box {
  Box(f: fn() -> Nil)
}

@target(erlang)
pub fn make(m: Box) -> fn() -> Nil {
  fn() { m.f() }
}

@target(erlang)
pub fn inline(m: Box) -> Nil {
  fn() { m.f() }()
}

@target(erlang)
pub fn direct(m: Box) -> Nil {
  m.f()
}

@target(javascript)
fn js_helper() -> Nil {
  Nil
}

@external(erlang, \"shadow_ffi\", \"fallback\")
pub fn fallback(m: Box) -> Nil {
  js_helper()
  m.f()
}

fn helper() -> Nil {
  Nil
}

@external(erlang, \"shadow_ffi\", \"compiling\")
pub fn compiling(m: Box) -> Nil {
  helper()
  m.f()
}
",
      ),
    ])
  let assert Ok(lines) = graded.inferred_lines(root)
  ["make", "inline", "direct"]
  |> list.map(fn(function) {
    list.find(lines, fn(line) {
      string.starts_with(line, "effects app/shadow." <> function <> " ")
    })
  })
  |> should.equal([
    Ok("effects app/shadow.make : [] where returns : [Stdout]"),
    Ok("effects app/shadow.inline : [Stdout]"),
    Ok("effects app/shadow.direct : [Stdout]"),
  ])
  ["fallback", "compiling"]
  |> list.map(fn(function) {
    let assert Ok(why) = graded.run_why(root, "app/shadow." <> function)
    string.split(why, "\n") |> list.take(1)
  })
  |> should.equal([
    ["app/shadow.fallback has effects [Stdout]"],
    ["app/shadow.compiling has effects [Stdout]"],
  ])
  let assert Ok(reports) = graded.run(root)
  list.flat_map(reports, fn(report) { report.violations })
  |> should.equal([])
  support.cleanup(root)
}

// A local producer's result is read as an application like any other. A
// function nested in as many closures as an application keeps, less one,
// handed through the producer to a runner, reads exactly, and one level deeper
// reads `[Unknown]` beside it. The application is charged too: 240 such calls
// in one summary spend its allowance, and it widens for that, where 100 do
// not.
pub fn a_local_producers_result_is_cut_and_charged_test() {
  let nest = fn(depth) {
    string.repeat("fn() { ", depth - 1)
    <> "fn() { leaf() }"
    <> string.repeat(" }", depth - 1)
  }
  let typed = fn(depth) { string.repeat("fn() -> ", depth) <> "Nil" }
  let wrap = fn(depth) {
    let n = int.to_string(depth)
    "fn wrap_"
    <> n
    <> "(f: "
    <> typed(depth)
    <> ") -> "
    <> typed(depth)
    <> " { f }\n"
  }
  let escape = fn(depth) {
    "run_any(wrap_" <> int.to_string(depth) <> "(" <> nest(depth) <> "))\n"
  }
  let below = latent.application_depth_bound - 1
  let above = latent.application_depth_bound
  let many = fn(count) {
    "fn many_"
    <> int.to_string(count)
    <> "() -> Nil {\n"
    <> string.concat(list.repeat("  " <> escape(below), count))
    <> "}\n"
  }
  let root =
    support.write_fixture("build/summary_cut", [
      #("gleam.toml", "name = \"app\"\n"),
      #(
        "app.graded",
        "assume app/cut.leaf : [L]\nassume app/cut.run_any : []\n",
      ),
      #(
        "app/cut.gleam",
        "@external(erlang, \"m\", \"leaf\") pub fn leaf() -> Nil\n"
          <> "@external(erlang, \"m\", \"run_any\") pub fn run_any(x: a) -> Nil\n"
          <> wrap(below)
          <> wrap(above)
          <> "pub fn below() -> Nil { "
          <> escape(below)
          <> "}\npub fn above() -> Nil { "
          <> escape(above)
          <> "}\n"
          <> many(240)
          <> many(100)
          <> "pub fn charged() -> Nil { many_240() }\n"
          <> "pub fn spared() -> Nil { many_100() }\n",
      ),
    ])
  let assert Ok(lines) = graded.inferred_lines(root)
  ["below", "above", "charged", "spared"]
  |> list.map(fn(function) {
    list.find(lines, string.starts_with(
      _,
      "effects app/cut." <> function <> " ",
    ))
  })
  |> should.equal([
    Ok("effects app/cut.below : [L]"),
    Ok("effects app/cut.above : [L, Unknown]"),
    Ok("effects app/cut.charged : [Unknown]"),
    Ok("effects app/cut.spared : [L]"),
  ])
  let assert Ok(why) = graded.run_why(root, "app/cut.charged")
  string.contains(
    why,
    "calls app/cut.many_240, whose summary spent the work it is allowed",
  )
  |> should.be_true
  support.cleanup(root)
}

// A returned closure whose summary spends its work reads `[Unknown]` where it
// is applied, and its reason says so in `why` and in the census: the
// closure selects a function of 500 call sites in 100 branches. The same
// closure in 10 branches settles and reads `[Stdout]`.
pub fn a_widened_closure_keeps_its_reason_where_it_is_applied_test() {
  let arms = fn(count) {
    list.repeat(Nil, count)
    |> list.index_map(fn(_, n) {
      "      " <> int.to_string(n) <> " -> wide()\n"
    })
    |> string.concat
  }
  let maker = fn(name, count) {
    "pub fn "
    <> name
    <> "() -> fn(Int) -> Nil {\n  fn(n) {\n    case n {\n"
    <> arms(count)
    <> "      _ -> Nil\n    }\n  }\n}\n"
  }
  let sites =
    list.repeat(Nil, 500)
    |> list.index_map(fn(_, n) { "  ffi.consume(" <> int.to_string(n) <> ")\n" })
    |> string.concat
  let root =
    support.write_fixture("build/summary_widened_closure", [
      #("gleam.toml", "name = \"app\"\n"),
      #(
        "app.graded",
        "assume app/ffi.loud : [Stdout]\nassume app/ffi.consume : []\n",
      ),
      #(
        "app/ffi.gleam",
        "@external(erlang, \"m\", \"loud\") pub fn loud() -> Nil\n"
          <> "@external(erlang, \"m\", \"consume\") pub fn consume(n: Int) -> Nil\n",
      ),
      #(
        "app.gleam",
        "import app/ffi\n\nfn wide() -> Nil {\n  ffi.loud()\n"
          <> sites
          <> "}\n\n"
          <> maker("make", 100)
          <> maker("narrow", 10)
          <> "pub fn main() -> Nil { make()(1) }\n"
          <> "pub fn control() -> Nil { narrow()(1) }\n",
      ),
    ])
  let assert Ok(lines) = graded.inferred_lines(root)
  ["main", "control"]
  |> list.map(fn(function) {
    list.find(lines, string.starts_with(_, "effects app." <> function <> " "))
  })
  |> should.equal([
    Ok("effects app.main : [Unknown]"),
    Ok("effects app.control : [Stdout]"),
  ])
  let assert Ok(why) = graded.run_why(root, "app.main")
  string.contains(
    why,
    "calls a function returned by `make`, whose summary spent the work it is allowed,",
  )
  |> should.be_true
  let assert Ok(census) = graded.census_root(root)
  list.key_find(census.unknown_sources, "app.main")
  |> result.map(list.map(_, fn(source) { answer_census.reason(source.reason) }))
  |> should.equal(Ok(["widened-summary:work"]))
  support.cleanup(root)
}

// A returned function's callback positions are read on the producer's own
// targets. `make`'s written `fn(A, B) -> Nil` puts the callback second on
// Erlang, whose aliases make `B` the function, and first on JavaScript, which
// imports both names: the written reading cannot decide them there, and the
// type inferred for the call places the callback. `main` passes the printer
// where each target's callback sits, so `check app.main : []` fails on
// JavaScript alone as on Erlang alone, by default, and on both targets.
pub fn returned_positions_are_read_on_the_producers_targets_test() {
  let verdict = fn(config) {
    let root =
      support.write_fixture("build/summary_import_targets", [
        #("gleam.toml", "name = \"app\"\nversion = \"1.0.0\"\n" <> config),
        #(
          "app.graded",
          "assume app/producer.make : [] where returns : fn(cb) -> [cb]\ncheck app.main : []\n",
        ),
        #(
          "src/app.gleam",
          "import app/producer

fn loud() -> Nil {
  echo \"hit\"
  Nil
}

@target(erlang)
pub fn main() -> Nil { producer.make()(True, loud) }

@target(javascript)
pub fn main() -> Nil { producer.make()(loud, True) }
",
        ),
        #(
          "src/app/producer.gleam",
          "@target(javascript)
import app/js_types.{type A, type B}

@target(erlang)
pub type A = Bool

@target(erlang)
pub type B = fn() -> Nil

@external(erlang, \"pos_ffi\", \"make\")
@external(javascript, \"./pos_ffi.mjs\", \"make\")
pub fn make() -> fn(A, B) -> Nil
",
        ),
        #(
          "src/app/js_types.gleam",
          "pub type A = fn() -> Nil\npub type B = Bool\n",
        ),
      ])
    let assert Ok(reports) = graded.run(root)
    support.cleanup(root)
    list.flat_map(reports, fn(report) { report.violations })
    |> list.map(fn(violation) {
      string.split(violation, ": ") |> list.drop(1) |> string.join(": ")
    })
  }
  let flagged =
    "main calls a function returned by `app/producer.make` with effects [Stderr] (from your spec's `assume` line) but declared []"
  verdict("target = \"javascript\"\n") |> should.equal([flagged])
  [
    verdict(""),
    verdict("target = \"erlang\"\n"),
    verdict("[tools.graded]\ntargets = [\"erlang\", \"javascript\"]\n"),
  ]
  |> should.equal([
    [flagged],
    [flagged],
    [flagged <> " (on erlang, javascript)"],
  ])
}

// Where nothing places a returned operator's binders, an application with as
// many arguments as binders binds them in order: `dep.pick` writes no return
// type and the inference reads nothing of the functions `echo ... as` is
// written in, so `echo_fallback` charges the printer it applies and
// `echo_control` the quiet one. A complete inferred type repairs a written one
// naming an alias the written reading cannot follow: `justin.make`'s
// `jt.Callback`, with `justin` declared by path.
pub fn positions_fall_back_in_order_and_are_repaired_test() {
  let parent = "build/summary_positions"
  let _ =
    support.write_fixture(parent, [
      #("dep/gleam.toml", "name = \"dep\"\nversion = \"1.0.0\"\n"),
      #(
        "dep/src/dep.gleam",
        "pub fn pick() {\n  fn(f: fn() -> Nil) { f() }\n}\n",
      ),
      #("justin/gleam.toml", "name = \"justin\"\nversion = \"1.0.0\"\n"),
      #(
        "justin/src/justin.gleam",
        "import justin/types as jt

pub fn make() -> fn(fn() -> Nil, jt.Callback) -> Nil {
  fn(_first, second) { second() }
}
",
      ),
      #("justin/src/justin/types.gleam", "pub type Callback = fn() -> Nil\n"),
      #(
        "app/gleam.toml",
        "name = \"app\"\nversion = \"1.0.0\"\n\n[dependencies]\ndep = { path = \"../dep\" }\njustin = { path = \"../justin\" }\n",
      ),
      #(
        "app/manifest.toml",
        "packages = [\n"
          <> "  { name = \"dep\", version = \"1.0.0\", build_tools = [\"gleam\"], requirements = [], source = \"local\", path = \"../dep\" },\n"
          <> "  { name = \"justin\", version = \"1.0.0\", build_tools = [\"gleam\"], requirements = [], source = \"local\", path = \"../justin\" },\n"
          <> "]\n",
      ),
      #(
        "app/app.graded",
        "assume app/leaf.loud : [Stdout]
assume app/leaf.quiet : []
assume app.say : [Stdout]
assume justin.make : [] where returns : fn(f, g) -> [g]
check app.echo_fallback : [Stderr, Stdout]
check app.echo_control : [Stderr]
check app.make : [] where returns : fn(f, g) -> [g]
check app.go : [Stdout]
",
      ),
      #(
        "app/src/app/leaf.gleam",
        "@external(erlang, \"leaf_ffi\", \"loud\")
pub fn loud() -> Nil
@external(erlang, \"leaf_ffi\", \"quiet\")
pub fn quiet() -> Nil
",
      ),
      #(
        "app/src/app.gleam",
        "import app/leaf
import dep
import justin

@external(erlang, \"app_ffi\", \"say\")
pub fn say() -> Nil
fn quiet() -> Nil { Nil }
fn id(x: a) -> a { x }

pub fn echo_fallback(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  dep.pick()(leaf.loud)
}

pub fn echo_control(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  dep.pick()(leaf.quiet)
}

pub fn make() -> fn(fn() -> Nil, fn() -> Nil) -> Nil { justin.make() }
pub fn go() -> Nil { make()(quiet, say) }
",
      ),
    ])
  let root = parent <> "/app"
  let assert Ok(lines) = graded.inferred_lines(root)
  let assert Ok(reports) = graded.run(root)
  support.cleanup(parent)
  ["echo_fallback", "echo_control", "make", "go"]
  |> list.map(fn(function) {
    list.find(lines, string.starts_with(_, "effects app." <> function <> " "))
  })
  |> should.equal([
    Ok("effects app.echo_fallback : [Stderr, Stdout]"),
    Ok("effects app.echo_control : [Stderr]"),
    Ok("effects app.make : [] where returns : fn(f, g) -> [g]"),
    Ok("effects app.go : [Stdout]"),
  ])
  list.flat_map(reports, fn(report) { report.violations })
  |> should.equal([])
}

// A value piped into a function a call returns: through a capture it is the
// argument at the capture's place, so piping the printer charges it where the
// returned function runs its callback and piping the quiet function charges
// nothing. Piped into a call, the compiler places it first where the returned
// function takes one argument more than the call writes (`first`, `ground`,
// `binder`), and otherwise applies the call's result to it (`later`). Where the
// returned function's type gives its arity, the call is read the compiler's
// way, as it is where the callee is a block naming a module function or an
// inline closure, whose own parameters give the arity even where girard skips
// the caller (`block`, `inline`). Where nothing gives it (`untyped`, whose
// producer writes no return type and whose caller girard skips), the call is
// charged as written and the application of its result is unresolved.
pub fn a_value_piped_into_a_returned_function_is_its_argument_test() {
  program(
    "
== producer
pub fn make() -> fn(Bool, fn() -> Nil) -> Nil { fn(_flag, cb) { cb() } }
pub fn first() -> fn(fn() -> Nil, Bool) -> Nil { fn(cb, _flag) { cb() } }
pub fn later() -> fn(fn() -> Nil) -> fn(Bool) -> Nil {
  fn(cb) {
    cb()
    flagged
  }
}
fn flagged(_flag: Bool) -> Nil { Nil }
pub fn ground() -> fn(Bool, Bool) -> Nil {
  fn(_left, _right) { loud() }
}
pub fn untyped() { fn(cb: fn() -> Nil, _flag: Bool) { cb() } }
== pipes
import app/producer
fn id(x: a) -> a { x }
pub fn capture() -> Nil { loud |> producer.make()(True, _) }
pub fn capture_quiet() -> Nil { quiet |> producer.make()(True, _) }
pub fn first() -> Nil { loud |> producer.first()(True) }
pub fn first_quiet() -> Nil { quiet |> producer.first()(True) }
pub fn later() -> Nil { True |> producer.later()(loud) }
pub fn later_quiet() -> Nil { True |> producer.later()(quiet) }
pub fn ground() -> Nil { True |> producer.ground()(False) }
pub fn binder() -> Nil { True |> producer.make()(loud) }
pub fn untyped(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  loud |> producer.untyped()(True)
}
pub fn print_two(_left: Bool, _right: Bool) -> Nil { loud() }
pub fn block(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  True |> { print_two }(False)
}
pub fn inline(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  True |> { fn(_a: Bool, _b: Bool) { loud() } }(False)
}
pub fn typed() -> Nil { True |> { print_two }(False) }
== spec
check app/pipes.capture : []
check app/pipes.capture_quiet : []
check app/pipes.first : [Stdout]
check app/pipes.later : []
check app/pipes.ground : [Stdout]
check app/pipes.binder : [Stdout]
check app/pipes.block : [Stderr, Stdout]
check app/pipes.inline : [Stderr, Stdout]
check app/pipes.typed : [Stdout]
== reads
effect pipes.capture [Stdout]
fails pipes.capture
effect pipes.capture_quiet []
passes pipes.capture_quiet
effect pipes.first [Stdout]
passes pipes.first
effect pipes.first_quiet []
effect pipes.later [Stdout, Unknown]
fails pipes.later
effect pipes.later_quiet [Unknown]
effect pipes.ground [Stdout]
passes pipes.ground
effect pipes.binder [Stdout]
passes pipes.binder
effect pipes.untyped [Stderr, Unknown]
effect pipes.block [Stderr, Stdout]
passes pipes.block
effect pipes.inline [Stderr, Stdout]
passes pipes.inline
effect pipes.typed [Stdout]
passes pipes.typed
",
  )
}

// A value piped into a call whose callee is a block, where girard skips the
// caller. A block naming an imported function, through its module's alias
// (`from_module`) or a renamed import (`from_renamed`), gives that function's
// parameter count, as one naming a module function does (`local`): with one
// more than the call writes, the piped value comes first and the call charges
// what the function prints. A block naming a `let`-bound closure of one
// parameter gives that count, so the call runs as written and what it returns
// is applied to the piped value unresolved (`shadow`, `shadow_loud`). Where
// nothing gives the arity (`picked`, whose producer writes no return type),
// that application is unresolved too.
pub fn a_block_naming_an_imported_function_gives_its_arity_test() {
  program(
    "
== producer
pub fn from_import(_a: Bool, _b: Bool) -> Nil { loud() }
pub fn pick() { fn(g: fn(Bool) -> Nil) { g } }
@external(erlang, \"m\", \"make_loud\") pub fn make_loud() -> fn(Bool) -> Nil
== blocks
import app/producer as p
import app/producer.{from_import as renamed}
fn id(x: a) -> a { x }
fn f(_a: Bool, _b: Bool) -> Nil { loud() }
fn taker(_flag: Bool) -> Nil { loud() }
pub fn local(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  True |> { f }(False)
}
pub fn from_module(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  True |> { p.from_import }(False)
}
pub fn from_renamed(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  True |> { renamed }(False)
}
pub fn from_capture(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  True |> { f(_, False) }
}
pub fn shadow(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  let f = fn(_b: Bool) {
    loud()
    fn(_flag: Bool) { Nil }
  }
  True |> { f }(False)
}
pub fn shadow_loud(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  let f = fn(_b: Bool) { p.make_loud() }
  True |> { f }(False)
}
pub fn picked(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  True |> p.pick()(taker)
}
== spec
assume app/producer.make_loud : [] where returns : [Stdout]
check app/blocks.local : [Stderr, Stdout]
check app/blocks.from_module : [Stderr, Stdout]
check app/blocks.from_renamed : [Stderr, Stdout]
check app/blocks.from_capture : [Stderr, Stdout]
check app/blocks.shadow : [Stderr, Stdout]
check app/blocks.shadow_loud : [Stderr]
check app/blocks.picked : [Stderr]
== reads
effect blocks.local [Stderr, Stdout]
passes blocks.local
effect blocks.from_module [Stderr, Stdout]
passes blocks.from_module
effect blocks.from_renamed [Stderr, Stdout]
passes blocks.from_renamed
effect blocks.from_capture [Stderr, Stdout]
passes blocks.from_capture
effect blocks.shadow [Stderr, Stdout, Unknown]
fails blocks.shadow
effect blocks.shadow_loud [Stderr, Unknown]
fails blocks.shadow_loud
effect blocks.picked [Stderr, Unknown]
fails blocks.picked
",
  )
}

// The reads a program states are held to the verdict each `check` line over
// the function actually reached: a check that fails does not read as passing,
// nor one that passes as failing, a function with no `check` line is neither,
// and a read of a kind the reader does not know is refused. `pair`, defined
// once per target, has the package read once per target: `elsewhere`, built
// on JavaScript alone, passes there, and Erlang, which builds no definition of
// it, does not count against it.
pub fn the_reads_hold_each_check_to_its_verdict_test() {
  read_program(
    "
== toml
[tools.graded]
targets = [\"erlang\", \"javascript\"]
== gate
pub fn loud_fn() -> Nil { loud() }
pub fn quiet_fn() -> Nil { quiet() }
pub fn unchecked() -> Nil { quiet() }
@target(erlang)
pub fn pair() -> Nil { Nil }
@target(javascript)
pub fn pair() -> Nil { Nil }
@target(javascript)
pub fn elsewhere() -> Nil { quiet() }
== spec
check app/gate.loud_fn : []
check app/gate.quiet_fn : []
check app/gate.elsewhere : []
== reads
fails gate.loud_fn
passes gate.quiet_fn
passes gate.elsewhere
passes gate.loud_fn
fails gate.quiet_fn
passes gate.unchecked
pass gate.quiet_fn
",
  )
  |> should.equal([
    "passes gate.loud_fn => #(True, Failed)",
    "fails gate.quiet_fn => #(True, Passed)",
    "passes gate.unchecked => #(True, Missing)",
    "pass gate.quiet_fn => no such read",
  ])
}

// The verdict of the `check` lines over one function, across the targets the
// package is read on: missing with no line, failed where any target fails it,
// inapplicable where no target builds it, passed where every target building
// it passes it.
pub fn a_checks_verdict_is_read_across_its_targets_test() {
  let commands = fn(verdicts) {
    graded.CensusCommands(
      checks: [
        #(
          0,
          types.EffectAnnotation(
            types.Check,
            "app/gate.f",
            [],
            effect_term.pure(),
            None,
          ),
          list.map(verdicts, fn(verdict) { #(Some("erlang"), verdict) }),
        ),
      ],
      explanations: [],
    )
  }
  [
    check_verdict(commands([]), "app/gate.g"),
    check_verdict(
      commands([graded.CensusPassed, graded.CensusFailed]),
      "app/gate.f",
    ),
    check_verdict(
      commands([graded.CensusInapplicable, graded.CensusInapplicable]),
      "app/gate.f",
    ),
    check_verdict(
      commands([graded.CensusInapplicable, graded.CensusPassed]),
      "app/gate.f",
    ),
  ]
  |> should.equal([Missing, Failed, Inapplicable, Passed])
}

// A choice among quiet foreign producers and a native `bad` whose returned
// function runs its second argument, read where girard types nothing (the
// echo pipeline): `bad`'s operator places nothing, so applied to a flag and
// the printer it binds in order only at its own arity. Among 32 quiet
// producers, where the choice collapses, the placed members do not lend it a
// second position: `go_32` charges the printer as `go_31` and `go_30` do.
pub fn an_unplaced_member_keeps_its_arity_through_a_collapse_test() {
  let picks =
    list.map([30, 31, 32], fn(count) {
      let n = int.to_string(count)
      "pub fn pick_"
      <> n
      <> "(n: Int) -> fn(Bool, fn() -> Nil) -> Nil {\n  let _ = n |> echo as \"message\" |> id\n  case n {\n"
      <> string.concat(
        list.repeat(Nil, count)
        |> list.index_map(fn(_, k) {
          let k = int.to_string(k + 1)
          "    " <> k <> " -> producer.make_" <> k <> "()\n"
        }),
      )
      <> "    _ -> producer.bad()\n  }\n}\n\npub fn go_"
      <> n
      <> "() -> Nil { pick_"
      <> n
      <> "(0)(True, leaf.loud) }\n\n"
    })
  let makes =
    list.repeat(Nil, 32)
    |> list.index_map(fn(_, k) { int.to_string(k + 1) })
  let root =
    support.write_fixture("build/summary_unplaced_fan", [
      #("gleam.toml", "name = \"app\"\n"),
      #(
        "app.graded",
        "assume app/leaf.loud : [Stdout]\n"
          <> string.concat(
          list.map(makes, fn(k) {
            "assume app/producer.make_"
            <> k
            <> " : [] where returns : fn(f"
            <> k
            <> ") -> []\n"
          }),
        )
          <> "check app.go_30 : [Stderr]\ncheck app.go_31 : [Stderr]\ncheck app.go_32 : [Stderr]\n",
      ),
      #(
        "app/leaf.gleam",
        "@external(erlang, \"fan_ffi\", \"loud\")\npub fn loud() -> Nil\n",
      ),
      #(
        "app/producer.gleam",
        "pub fn bad() {\n  fn(_flag: Bool, f: fn() -> Nil) { f() }\n}\n\n"
          <> string.concat(
          list.map(makes, fn(k) {
            "@external(erlang, \"fan_ffi\", \"quiet\")\npub fn make_"
            <> k
            <> "() -> fn(Bool, fn() -> Nil) -> Nil\n\n"
          }),
        ),
      ),
      #(
        "app.gleam",
        "import app/leaf\nimport app/producer\n\nfn id(x: a) -> a { x }\n\n"
          <> string.concat(picks),
      ),
    ])
  let assert Ok(lines) = graded.inferred_lines(root)
  let assert Ok(commands) = graded.census_commands(root)
  support.cleanup(root)
  ["go_30", "go_31", "go_32"]
  |> list.map(fn(function) {
    #(
      list.find(lines, string.starts_with(_, "effects app." <> function <> " ")),
      check_verdict(commands, "app." <> function),
    )
  })
  |> should.equal([
    #(Ok("effects app.go_30 : [Stderr, Stdout, Unknown]"), Failed),
    #(Ok("effects app.go_31 : [Stderr, Stdout, Unknown]"), Failed),
    #(Ok("effects app.go_32 : [Stderr, Stdout, Unknown]"), Failed),
  ])
}

// A choice among a native `bad`, whose returned function runs its first
// callback, and quiet producers of the same two-callback type, applied to the
// printer and a quiet function. Among 32 quiet producers the choice
// collapses, and the last one writes two discards (`fn(_, _) { Nil }`) or a
// clause naming one binder twice (`fn(f32, f32) -> []`): neither takes `bad`'s
// first slot, so `go_32` charges the printer as `go_31` and `go_30` do, and
// `pick_32`'s clause names its first callback.
pub fn a_collapse_keeps_each_callback_slot_test() {
  let picks =
    list.map([30, 31, 32], fn(count) {
      let n = int.to_string(count)
      "pub fn pick_"
      <> n
      <> "(n: Int) -> fn(fn() -> Nil, fn() -> Nil) -> Nil {\n  let _ = n |> echo as \"message\" |> id\n  case n {\n    0 -> producer.bad()\n"
      <> string.concat(
        list.repeat(Nil, count - 1)
        |> list.index_map(fn(_, k) {
          let k = int.to_string(k + 1)
          "    " <> k <> " -> producer.make_" <> k <> "()\n"
        }),
      )
      <> "    _ -> producer.make_"
      <> n
      <> "()\n  }\n}\n\npub fn go_"
      <> n
      <> "() -> Nil { pick_"
      <> n
      <> "(0)(leaf.loud, quiet) }\n\n"
    })
  let quiet_producer = fn(k) {
    "@external(erlang, \"fan_ffi\", \"quiet\")\npub fn make_"
    <> k
    <> "() -> fn(fn() -> Nil, fn() -> Nil) -> Nil\n\n"
  }
  let clause = fn(k, first, second) {
    "assume app/producer.make_"
    <> k
    <> " : [] where returns : fn("
    <> first
    <> ", "
    <> second
    <> ") -> []\n"
  }
  let reads = fn(last_producer, last_clause) {
    let quiet =
      list.repeat(Nil, 31) |> list.index_map(fn(_, k) { int.to_string(k + 1) })
    let root =
      support.write_fixture("build/summary_binder_collapse", [
        #("gleam.toml", "name = \"app\"\n"),
        #(
          "app.graded",
          "assume app/leaf.loud : [Stdout]\n"
            <> string.concat(
            list.map(quiet, fn(k) { clause(k, "f" <> k, "g" <> k) }),
          )
            <> last_clause
            <> "check app.go_30 : [Stderr]\ncheck app.go_31 : [Stderr]\ncheck app.go_32 : [Stderr]\n",
        ),
        #(
          "app/leaf.gleam",
          "@external(erlang, \"fan_ffi\", \"loud\")\npub fn loud() -> Nil\n",
        ),
        #(
          "app/producer.gleam",
          "pub fn bad() -> fn(fn() -> Nil, fn() -> Nil) -> Nil {\n  fn(f: fn() -> Nil, _other: fn() -> Nil) { f() }\n}\n\n"
            <> string.concat(list.map(quiet, quiet_producer))
            <> last_producer,
        ),
        #(
          "app.gleam",
          "import app/leaf\nimport app/producer\n\nfn id(x: a) -> a { x }\n\nfn quiet() -> Nil { Nil }\n\n"
            <> string.concat(picks),
        ),
      ])
    let assert Ok(lines) = graded.inferred_lines(root)
    let assert Ok(commands) = graded.census_commands(root)
    support.cleanup(root)
    let line = fn(function) {
      list.find(lines, string.starts_with(_, "effects app." <> function <> " "))
    }
    #(
      ["go_30", "go_31", "go_32"]
        |> list.map(fn(function) {
          #(line(function), check_verdict(commands, "app." <> function))
        }),
      line("pick_32"),
    )
  }
  let charged = [
    #(Ok("effects app.go_30 : [Stderr, Stdout]"), Failed),
    #(Ok("effects app.go_31 : [Stderr, Stdout]"), Failed),
    #(Ok("effects app.go_32 : [Stderr, Stdout]"), Failed),
  ]
  reads(
    "pub fn make_32() -> fn(fn() -> Nil, fn() -> Nil) -> Nil { fn(_, _) { Nil } }\n",
    "",
  )
  |> should.equal(#(
    charged,
    Ok("effects app.pick_32 : [Stderr] where returns : fn(f31, g31) -> [f31]"),
  ))
  reads(quiet_producer("32"), clause("32", "f32", "f32"))
  |> should.equal(#(
    charged,
    Ok("effects app.pick_32 : [Stderr] where returns : fn(f32, f320) -> [f32]"),
  ))
}

// A choice among a foreign `bad`, whose returned function runs its first
// callback (`fn(_first, _second) -> [_first]`), 31 quiet producers whose
// clauses discard both binders, and a last one whose clause writes one
// discard twice (`fn(_same, _same) -> []`), read where girard types nothing
// (the echo pipeline), and applied to the printer and a quiet function in its
// own module and in another. The choice collapses, and `pick`'s clause spells
// the callback `bad` runs apart from the discard, so `main` charges the
// printer as `go` does: fresh, over the spec `infer` regenerates, and with
// `infer --check` accepting that spec.
pub fn a_published_clause_spells_a_named_discard_apart_test() {
  let quiet =
    list.repeat(Nil, 31) |> list.index_map(fn(_, k) { int.to_string(k + 1) })
  let root =
    support.write_fixture("build/summary_discard_collision", [
      #("gleam.toml", "name = \"app\"\n"),
      #(
        "app.graded",
        "assume app/leaf.loud : [Stdout]\n"
          <> string.concat(
          list.map(quiet, fn(k) {
            "assume app/producer.make_"
            <> k
            <> " : [] where returns : fn(_f"
            <> k
            <> ", _g"
            <> k
            <> ") -> []\n"
          }),
        )
          <> "assume app/producer.make_32 : [] where returns : fn(_same, _same) -> []\nassume app/producer.bad : [] where returns : fn(_first, _second) -> [_first]\ncheck app/picker.go : [Stderr]\ncheck app.main : [Stderr]\n",
      ),
      #(
        "app/leaf.gleam",
        "@external(erlang, \"fan_ffi\", \"loud\")\npub fn loud() -> Nil\n",
      ),
      #(
        "app/producer.gleam",
        "@external(erlang, \"fan_ffi\", \"run_first\")\npub fn bad() -> fn(fn() -> Nil, fn() -> Nil) -> Nil\n\n"
          <> string.concat(
          list.map(list.append(quiet, ["32"]), fn(k) {
            "@external(erlang, \"fan_ffi\", \"quiet\")\npub fn make_"
            <> k
            <> "() -> fn(fn() -> Nil, fn() -> Nil) -> Nil\n\n"
          }),
        ),
      ),
      #(
        "app/picker.gleam",
        "import app/leaf\nimport app/producer\n\nfn id(x: a) -> a { x }\n\nfn quiet() -> Nil { Nil }\n\npub fn pick(n: Int) -> fn(fn() -> Nil, fn() -> Nil) -> Nil {\n  let _ = n |> echo as \"message\" |> id\n  case n {\n    0 -> producer.bad()\n"
          <> string.concat(
          list.map(quiet, fn(k) {
            "    " <> k <> " -> producer.make_" <> k <> "()\n"
          }),
        )
          <> "    _ -> producer.make_32()\n  }\n}\n\npub fn go() -> Nil { pick(0)(leaf.loud, quiet) }\n",
      ),
      #(
        "app.gleam",
        "import app/leaf\nimport app/picker\n\nfn quiet() -> Nil { Nil }\n\npub fn main() -> Nil { picker.pick(0)(leaf.loud, quiet) }\n",
      ),
    ])
  let read = fn() {
    let assert Ok(lines) = graded.inferred_lines(root)
    let assert Ok(commands) = graded.census_commands(root)
    let line = fn(function) {
      list.find(lines, string.starts_with(_, "effects " <> function <> " "))
    }
    #(
      line("app/picker.pick"),
      #(line("app/picker.go"), check_verdict(commands, "app/picker.go")),
      #(line("app.main"), check_verdict(commands, "app.main")),
    )
  }
  let fresh = read()
  let assert Ok(Nil) = graded.run_infer(root)
  let regenerated = read()
  let current = graded.run_infer_check(root)
  support.cleanup(root)
  let expected = #(
    Ok(
      "effects app/picker.pick : [Stderr] where returns : fn(_same0, _same) -> [_same0]",
    ),
    #(Ok("effects app/picker.go : [Stderr, Stdout]"), Failed),
    #(Ok("effects app.main : [Stderr, Stdout]"), Failed),
  )
  #(fresh, regenerated, current)
  |> should.equal(#(expected, expected, Ok(Nil)))
}

// A let-bound closure whose summary spends its work reads `[Unknown]` where it
// is called, and `why` names the work: the closure selects a function of 500
// call sites in 100 branches, then runs its callback, called with the
// printer. The same closure in 10 branches settles, and its call charges the
// printer it runs.
pub fn a_widened_let_bound_closure_keeps_its_answer_and_reason_test() {
  let arms = fn(count) {
    list.repeat(Nil, count)
    |> list.index_map(fn(_, n) {
      "      " <> int.to_string(n) <> " -> wide()\n"
    })
    |> string.concat
  }
  let caller = fn(name, count) {
    "pub fn "
    <> name
    <> "(n: Int) -> Nil {\n  let f = fn(cb: fn() -> Nil) {\n    case n {\n"
    <> arms(count)
    <> "      _ -> Nil\n    }\n    cb()\n  }\n  f(ffi.loud)\n}\n\n"
  }
  let sites =
    list.repeat(Nil, 500)
    |> list.index_map(fn(_, n) { "  ffi.consume(" <> int.to_string(n) <> ")\n" })
    |> string.concat
  let root =
    support.write_fixture("build/summary_widened_let", [
      #("gleam.toml", "name = \"app\"\n"),
      #(
        "app.graded",
        "assume app/ffi.loud : [Stdout]\nassume app/ffi.consume : []\ncheck app.go : []\n",
      ),
      #(
        "app/ffi.gleam",
        "@external(erlang, \"m\", \"loud\") pub fn loud() -> Nil\n"
          <> "@external(erlang, \"m\", \"consume\") pub fn consume(n: Int) -> Nil\n",
      ),
      #(
        "app.gleam",
        "import app/ffi\n\nfn wide() -> Nil {\n"
          <> sites
          <> "}\n\n"
          <> caller("go", 100)
          <> caller("control", 10),
      ),
    ])
  let assert Ok(lines) = graded.inferred_lines(root)
  let assert Ok(why) = graded.run_why(root, "app.go")
  let assert Ok(commands) = graded.census_commands(root)
  support.cleanup(root)
  ["go", "control"]
  |> list.map(fn(function) {
    list.find(lines, string.starts_with(_, "effects app." <> function <> " "))
  })
  |> should.equal([
    Ok("effects app.go : [Unknown]"),
    Ok("effects app.control : [Stdout]"),
  ])
  check_verdict(commands, "app.go") |> should.equal(Failed)
  string.contains(
    why,
    "calls a let-bound function value, whose summary spent the work it is allowed,",
  )
  |> should.be_true
}

// A written return type proves a returned function's callback position where
// girard types nothing (the echo pipelines): `make` returns `Shape(Bool)`,
// a generic alias whose argument places its callback second, and the
// same-module foreign `pick` returns a function taking its callback first.
// Each is applied to the printer at that position, which the clause charges;
// `typed`, read where girard types the call, charges the same.
pub fn a_written_position_survives_a_generic_alias_and_a_local_name_test() {
  program(
    "
== producer
pub type Shape(a) = fn(a, fn() -> Nil) -> Nil
@external(erlang, \"m\", \"make\") pub fn make() -> Shape(Bool)
== use
import app/producer
fn id(x: a) -> a { x }
pub fn main() -> Nil {
  let _ = 1 |> echo as \"msg\" |> id
  producer.make()(True, loud)
}
pub fn typed() -> Nil { producer.make()(True, loud) }
@external(erlang, \"m\", \"pick\") fn pick() -> fn(fn() -> Nil, Bool) -> Nil
pub fn local_external(n: Int) -> Nil {
  let _ = n |> echo as \"x\" |> id
  pick()(loud, True)
}
== spec
assume app/producer.make : [] where returns : fn(f) -> [f]
assume app/use.pick : [] where returns : fn(f) -> [f]
check app/use.main : [Stderr, Stdout]
check app/use.local_external : [Stderr, Stdout]
== reads
effect use.main [Stderr, Stdout]
passes use.main
effect use.typed [Stdout]
effect use.local_external [Stderr, Stdout]
passes use.local_external
",
  )
}
