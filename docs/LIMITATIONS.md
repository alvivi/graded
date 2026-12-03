# Limitations

graded is **sound, not complete**. It traces function values statically — through
named references, aliases, pipe chains, `case`/`if` branches, record fields, and
higher-order parameters — using [glance](https://hexdocs.pm/glance/) syntax plus
[girard](https://hexdocs.pm/girard) type information. When a function value flows
through something it *can't* trace, graded falls back to the `[Unknown]` effect
rather than guess. `[Unknown]` fails any concrete effect budget, so graded never
silently *understates* a function's effects relative to the declarations it reads,
provided every spec it reads is current (section 14) — but the patterns below need
a hand-written annotation (or a wider budget) to resolve precisely.

Each section shows how the limitation manifests, then how to work around it.

An `[Unknown]` that fits none of them usually means the type layer never read the
function — a type error in the definition costs it its types, and graded falls
back to the syntax-level path. [`graded coverage`](./COVERAGE.md) is what says so.

## 1. A record field reached through an untraceable receiver

graded resolves a function-typed field's effect from where the record is
*constructed*. When the record instead arrives through a parameter (or is threaded
through other data), there's no visible construction site. For a direct parameter
receiver, graded represents this as a polymorphic field bound such as
`v.to_error: [v.to_error]`; if nothing binds that field at check time, it
conservatively collapses to `[Unknown]`.

```gleam
// src/app.gleam
pub type Validator {
  Validator(to_error: fn(String) -> Nil)
}

pub fn caller(v: Validator) -> Nil {
  v.to_error("bad input")   // `v.to_error` field bound, or [Unknown] if unbound
}
```

```
// app.graded
check app.caller : [Stdout]
```

`graded check` flags `caller` even if every `Validator` in your code wires
`to_error` to `io.println` — graded can't see those construction sites from here,
and no bound told it what `v.to_error` costs.

**How to avoid it** — declare the field's effect once, at the type level:

```
assume app.Validator.to_error : [Stdout]
```

Field calls then resolve on *any* receiver of that type, however it was obtained.

Or, when the assertion belongs at a single function boundary, declare it as a **field
bound** on that function's `check` line:

```
check app.caller(v.to_error: [Stdout]) : [Stdout]
```

The `param.field` bound resolves the call inside `caller` only, leaving the type
untouched elsewhere. It matches any unproven field call with that textual receiver
path *inside `caller`* — a parameter or a local alike — but it **cannot** describe a
value that `caller` merely *passes* to another function: to resolve `annotate(opts)`
where `opts.resolver` matters, the bound has to be written on `annotate` itself, not
on `caller`.

### Builder-set fields resolve to the builder-set value, not the default

A field call on a bare **parameter** receiver stays polymorphic — graded never
resolves it from a *package-wide* construction site, since a caller can build the
record differently:

```gleam
pub opaque type Options {
  Options(resolver: fn() -> Nil)
}

pub fn default_options() -> Options {
  Options(resolver: disk_resolver)   // disk_resolver : [FileSystem]
}

pub fn with_resolver(o: Options, resolver: fn() -> Nil) -> Options {
  Options(..o, resolver:)            // record update
}

pub fn annotate(options: Options) -> Nil {
  options.resolver()                 // polymorphic: `options.resolver`, not [FileSystem]
}
```

`annotate` infers `annotate(options.resolver: [options.resolver]) : [options.resolver]`
— it does **not** specialize to `default_options`'s `[FileSystem]`.

When a caller builds the options through a `with_*` builder and hands the result to
`annotate`, graded resolves the field to the *builder-set* value's effect,
last-write-wins:

```gleam
pub fn run() -> Nil {
  let opts = default_options() |> with_resolver(logging_resolver)  // [Stdout]
  annotate(opts)   // [Stdout] — the builder-set resolver, never a bare [FileSystem]
}
```

This holds **across a package boundary** too: graded derives a dependency's
builder signature from the dependency's own source under `build/packages` (or a
path dependency's `src/`) — the same source it reads for parameter positions, and
the source the consumer compiled against — so a consumer of an installed
dependency composes the same overlay. A dependency whose source graded can't parse
stays `[Unknown]` for the builder's field — sound, since forwarding then has no
parameter positions to work with either.

A field the overlay does *not* replace is read from the base. It resolves when the
base is traceable — a producer whose return is the construction itself
(`default_options() |> with_reporter(r)` keeps `resolver` at what
`default_options` wired) — on a direct read, forwarded through another function,
and through chained overlays. Over an **untraceable** base (a producer whose
return graded can't trace, such as one whose tail is a call) the inherited field
stays `[Unknown]`; only the fields the overlay itself sets resolve there.

A builder-set value that is itself a *call result* or *closure*
(`with_resolver(o, make_resolver())`) resolves the same per-value way a function
reference does, both on a direct read (`opts.resolver()`) and forwarded through
another function (`annotate(opts)`). The one edge is a **higher-order** resolver
whose effect genuinely depends on a callback argument (`fn(cb) { cb() }`): a
direct read applies it to the real argument, but a forwarded one has no field-call
arguments at the binding site, so it stays `[Unknown]` — sound, not precise.

A field wired from a **closure's own parameter**
(`fn(handler) { Options(..base, resolver: handler) }`) stays `[Unknown]` on both a
direct read and a forwarded one. The value is fixed only where the closure is
applied, so the field is neither a same-named module function nor an enclosing
parameter — reading it as either would understate the effect.

Forwarding that parameter through helper calls preserves the same field bound.
The receiver argument forwards whenever its provenance is syntactically rooted in
one of the caller's parameters: passing a parameter directly, a receiver path
rooted at one (`config.validator`, `config.options.inner`), an inline constructor
or factory call whose field is wired from such a value
(`inner(make_validator(to_error))` forwards `to_error`), or a **let-bound alias**
of any of those.

```gleam
fn inner(v: Validator) -> Nil {
  v.to_error("bad input")
}

pub fn caller(v: Validator) -> Nil {
  inner(v)                  // forwards `v.to_error`
}

pub fn from_config(config: Config) -> Nil {
  inner(config.validator)   // forwards `config.validator.to_error`
}

pub fn from_factory(to_error: fn(String) -> Nil) -> Nil {
  inner(make_validator(to_error))   // forwards `to_error` through the factory
}

pub fn from_alias(config: Config) -> Nil {
  let v = config.validator
  inner(v)                  // alias preserves the path: `config.validator.to_error`
}
```

The factory/constructor shape forwards **positional** (`make_validator(to_error)`,
`Validator(to_error)`), **labeled** (`make_validator(to_error: to_error)`,
`Validator(to_error: to_error)`), and **shorthand labeled** wiring
(`make_validator(to_error:)`, `Validator(to_error:)`). A let-bound alias of a
parameter, a receiver path, or a constructor/factory result forwards exactly as
the un-aliased form does — `let v = config.validator; inner(v)`,
`let v = make_validator(to_error); inner(v)`. Construction nests one extra level:
`inner(make_outer(make_inner(to_error)))` traces both hops' field wiring.

A **computed receiver** also forwards when it is a call to a helper whose
return-value provenance graded can trace: a parameter it returns whole, a receiver
path rooted at a parameter, a constructor rebuilt from parameter-rooted fields
(dropping any literal defaults), a `case`/`if` whose branches are all
parameter-rooted (forwarded through every branch and unioned), or a parameter
returned through a tail-recursive self-call (resolved by fixpoint). A labeled call
is reordered into parameter order first. graded substitutes the call's arguments
into that provenance and re-keys the field effect through the result.

```gleam
fn get_validator(config: Config) -> Validator {
  config.validator          // returns a parameter-rooted path
}

pub fn from_getter(config: Config) -> Nil {
  inner(get_validator(config))   // forwards `config.validator.to_error`
}
```

This forwarding stays narrow and sound: it applies only when the receiver's
provenance is traceable to a caller parameter — whole, through a receiver path,
through constructor/factory wiring, through a join of parameter-rooted branches,
or through a converging self-recursion. Receivers built by an **untraceable
producer** (`inner(default_validator())`), a helper whose return is itself a
**non-self call** (`inner(get(make(x)))` — no helper-call composition), a
**`case`/`if` with any untraceable branch**, a **record rebuilt through the
recursion** or one that **doesn't converge**, **mutual recursion**, or an
**external** with no visible body stay conservative, as does a computed receiver
**aliased** to a `let` bound from a computed call (`let w = get_validator(x);
inner(w)`) or a receiver **reassigned** to an opaque binding before the call. All
fall back to `[Unknown]` unless covered by a field `assume` or a field bound.
Construction nested two or more levels beyond the single extra hop is likewise
conservative.

> Note: when a record *is* built by a factory and then **let-bound** before the
> field is read (`let v = make(io.println); v.to_error(..)`), graded resolves the
> field through the factory for both positional and labeled wiring.

Return-value provenance lives only in the in-process knowledge base; it is not
serialized to `.graded` spec files or the catalog. A computed-receiver call
forwards into a dependency only when graded infers that dependency's source in
the same run — a **path dependency with no committed spec**. Into a spec-backed
dependency, a catalogued dependency, or any dependency whose provenance would
have to survive a spec round-trip, a computed receiver stays `[Unknown]`.

## 2. A function pulled out of a data structure

graded follows named bindings and simple aliases, but not function values
extracted by arbitrary computation — indexing a list, reading a dict, etc.

```gleam
import gleam/list

pub fn run(handlers: List(fn(String) -> Nil)) -> Nil {
  let assert Ok(handle) = list.first(handlers)
  handle("event")   // [Unknown] — `handle` came out of a list
}
```

**How to avoid it** — pass the function directly instead of through a collection,
so it has a name graded can resolve:

```gleam
pub fn run(handle: fn(String) -> Nil) -> Nil {
  handle("event")   // resolves to `handle`'s effect
}
```

If the data-structure shape is essential, declare the budget explicitly
(`check app.run : [_]` to allow anything, or the precise set you expect).

## 3. A function returned from a `use` expression

Returned-function inference reads a function whose body **ends in a plain
expression**. A body that ends in a `use` block has no bare tail expression to
read, so callers that apply the returned function see `[Unknown]`.

```gleam
import gleam/io

fn with_logger(run: fn(fn(String) -> Nil) -> a) -> a {
  run(io.println)
}

pub fn get_logger() -> fn(String) -> Nil {
  use log <- with_logger()
  log                      // body tail is a `use`, not a bare expression
}

pub fn caller() -> Nil {
  let h = get_logger()
  h("hello")               // [Unknown] — `get_logger`'s return isn't traced
}
```

**How to avoid it** — return the function without `use`:

```gleam
pub fn get_logger() -> fn(String) -> Nil {
  io.println
}
```

or declare the producer's effect with an `assume` line if it
lives behind a record field.

## 4. A higher-order argument to an immediately-applied returned closure

When a function returned by a producer is applied straight away
(`producer()(arg)`), graded reads what the returned function does with `arg`.
A returned *closure*, though, carries no callback shapes for its own
parameters: those are stated only by the producer's return type, which graded
does not read them from. If `arg` is itself higher-order — a closure that takes
and applies its own function parameter — what it does through that parameter
reads `[Unknown]`. A plain value, a first-order closure argument, and any
argument to a returned *named* function resolve precisely.

```gleam
import gleam/io

fn make() -> fn(fn(fn() -> Nil) -> Nil) -> Nil {
  fn(action) { action(fn() { io.println("hi") }) }
}

pub fn caller() -> Nil {
  make()(fn(cb) { cb() })   // [Stdout, Unknown] — what `cb` runs isn't traced
}
```

**How to avoid it** — hand back a *named* function instead of a closure, or
call it directly. graded has the named function's signature, so it lifts the
higher-order argument over exactly the right parameters:

```gleam
fn apply_action(action: fn(fn() -> Nil) -> Nil) -> Nil {
  action(fn() { io.println("hi") })
}

fn make() -> fn(fn(fn() -> Nil) -> Nil) -> Nil {
  apply_action
}

pub fn caller() -> Nil {
  make()(fn(cb) { cb() })   // [Stdout] — `apply_action`'s signature is known
}
```

or declare the budget explicitly (`check app.caller : [_]`, or the precise set).

## 5. A function returned inside a tuple or `Result`

graded traces a returned function when it *is* the return value. One returned
**inside** a structure — a tuple element, an `Ok`, anything the caller has to
destructure — has no position of its own to be filed under, so two things go
wrong, from two independent causes.

**An inline closure charges the function that builds it.** A producer that only
*constructs* a closure is charged its latent effect, because there is nowhere
else to put it:

```gleam
import app/ffi     // ffi.emit : [Stdout]

pub fn connect(url: String) -> Result(fn(String) -> Nil, Nil) {
  case url {
    "" -> Error(Nil)
    _ -> Ok(fn(msg) { ffi.emit(msg) })   // built here, called by whoever unwraps it
  }
}

pub fn is_reachable(url: String) -> Bool {
  case connect(url) {
    Ok(_send) -> True                    // never calls `_send`
    Error(_) -> False
  }
}
```

`connect` infers `[Stdout]` though it emits nothing, and `is_reachable` inherits
it. That is an over-approximation, so nothing is understated — but it is the one
limitation here that makes `check` report a violation naming a call the body does
not make:

```
is_reachable calls app/ffi.emit with effects [Stdout] (from your spec's `assume` line) but declared []
```

**A structural position is `[Unknown]` once it is unpacked.** Nothing records
which half a caller destructured out:

```gleam
pub fn make_pair() -> #(fn() -> Nil, fn() -> Nil) {
  #(shout, quiet)      // shout : [Stdout], quiet : []
}

pub fn use_right() -> Nil {
  let #(_l, r) = make_pair()
  r()                  // [Unknown] — the tuple position has no path
}
```

`use_left` and `use_right` infer the same set, though only one of them calls the
impure half.

**How to avoid it** — return a record with named function fields, filled with
named functions rather than inline closures. The field gives the call a path
graded resolves from the construction site, and a reference passed as a value
costs the builder nothing:

```gleam
pub type Pair {
  Pair(left: fn() -> Nil, right: fn() -> Nil)
}

pub fn make_pair() -> Pair {
  Pair(left: shout, right: quiet)   // [] — references, not closures
}

pub fn use_right() -> Nil {
  let pair = make_pair()
  pair.right()                      // [] — resolves to `quiet`
}
```

Each half of that fix stands alone: named functions in a tuple keep the producer
pure but leave the unpacked call `[Unknown]`; inline closures in a record resolve
the field but still charge the builder. If the shape is essential, widen the
budget (`check app/pair.use_right : [_]`), which gives up the invariant for that
function.

## 6. External (FFI) and un-annotated precompiled code

graded can't see across an `@external` boundary, so FFI functions are `[Unknown]`
— even when the declaration carries a pure-looking Gleam fallback body, since the
foreign implementation may do anything. (A fallback body an `@external` reaches on
a target it declares no implementation for is ordinary Gleam that runs, so a
`check` line on the function covers it as well as the declaration.) The same applies to dependencies that ship
no `.graded` spec and aren't in the bundled catalog, and to dynamically dispatched
calls.

```gleam
@external(erlang, "my_ffi", "write_log")
pub fn write_log(msg: String) -> Nil

pub fn caller() -> Nil {
  write_log("hi")          // [Unknown] — native code is opaque
}
```

**How to avoid it** — declare the effect explicitly:

```
assume app.write_log : [Stdout]
```

A written per-function `assume` — yours, or the one a dependency's author
ships — answers for the targets its `@external` covers. Where the external's
Gleam fallback body runs on another target your package is read on, callers
pay the line's term unioned with what that body does, as a build for each
target alone charges it. A boundless line leaves the external's callbacks
conservatively charged — callers pay each function-typed argument's actual
effects on top of the declared term, however the name is reached (called,
passed to a helper, wired into a record field); a line with its own bound list
answers for the callbacks too. That rule is the same for every declaring form,
a catalog entry and a module-level `assume` included — it is about what a
*boundless* line leaves unsaid, not about which kind of line said it. The
catalog and a module-level `assume` take the same union of the declaration and
the running body, and the external's own `check` line weighs it too.

For common third-party packages, the [bundled catalog](./REFERENCE.md#effect-catalog)
already supplies these declarations, so you only need `assume` lines for your
own FFI and for packages the catalog doesn't cover. A dependency cannot declare
them on your behalf for a package *it* depends on: its spec answers for its own
modules alone, so a line it writes about anyone else's code is ignored, and
you write that line in your own spec.

An `assume` line covers the *call*. The record an FFI producer builds
and the fields either it or an update builder of it wires stay `[Unknown]` at
every use — declared or not, fallback body or not — because nothing states what
the foreign implementation returns:

```gleam
@external(erlang, "my_ffi", "build_client")
pub fn build_client() -> Client
```

**How to avoid it** — wrap the producer in ordinary Gleam, so the value graded
resolves is one it can see built, or annotate the *field* the returned function
lands in with a field `assume`.

The closure a producer hands back is the one such channel with a declaring form:
`assume my_ffi.make_client where returns : [Net]`, and for a foreign decorator
`assume my_ffi.wrap(cb: [cb]) : [] where returns : [cb]` — the clause's
variables scoped by the line's own bound list. A written clause is trusted
even where a Gleam fallback body runs beside the declaration, exactly as the
effects half of the same line is; it is refused where the declaration is out
of reach of this build, and a clause variable the bound list does not name is
dropped. The call names whichever refusal applied; the rules are in
[Assumptions](./REFERENCE.md#assumptions-foreign-code-and-field-effects).

### Which targets an `@external` is built for

Whether a declaration is foreign code at all depends on the targets the function
is compiled for: one whose every `@external` names a target the function is never
built for has no foreign implementation, so its Gleam body is the whole story and
graded treats it as ordinary Gleam. graded reads both narrowings — a `@target`
attribute on the function, and `gleam.toml`'s top-level `target` for the package.

It cannot read the *build's* target. `gleam build --target javascript` against a
package whose `gleam.toml` says `target = "erlang"` compiles declarations graded
has ruled out, so a body it treats as the implementation is dead text there, and
a declaration it ignored is what runs. Both readings then describe a build that
did not happen.

**How to avoid it** — keep `gleam.toml`'s `target` in step with how the package
is actually built, or leave the field out. A package that declares no `target` is
read as compiled for both, which charges a declaration and its running fallback
body alike rather than deciding either away.

## 7. A call through a name that shadows an imported module

A parameter or local named after an imported module (`fn handle(request:
Request)` beside `import wisp/request`) makes `request.path(..)` two possible
calls: the module's function, or a `path` field on the record. Gleam reads the
module wherever the receiver's type grants no record accessor for the label, and
the field wherever it does — so which one it is depends on a type, not on the
text.

graded takes that reading from the type inference's own resolution of the
access, which is the compiler's rule already applied. The call is the module's
where the resolution names exactly the module the receiver's name shadows and
the accessed label, and the field's where it names that label on a receiver with
a nominal type.

Where the resolution establishes neither, the call charges `[Unknown]` rather
than guessing, and `graded check` and `graded why` name the reason:

| reason | what happened |
|---|---|
| definition dropped for the other build target | The definition is gated to a target the inference has no run for; every `@target` function gets one, so this is expected nowhere. A gated *constant* with no gated function beside it is the one definition that stays left out, and it holds no call. |
| function skipped | The inference declined the enclosing function (its error bucket is named). A function it cannot type is one no reading of this site exists for. |
| no reference recorded at this span | The function was typed, but nothing was recorded at the access. |
| receiver type not fixed at the access | The receiver's type was settled only after the access, so the member was never named. |
| not a call target | The access resolved to a module constant, a constructor or a local binding — none of which the knowledge base has an entry for. |
| receiver type is not nominal | A field on a type with no nominal identity, which nothing can be keyed by. |
| resolved to `X`, which is not this site's target | A target was proved, but under another module, another function or another label than the site names. Expected at no site; one is worth reporting. |
| read otherwise on `<target>` | The inference read the module once per target, and the named target's reading of a definition both build resolves the access differently, or declines the definition, where another target's reading proves it. The access is decided only where every target that builds the definition reads it alike. |

```gleam
import gleam/io

pub type Logger {
  Loud(println: fn(String) -> Nil)
  Quiet(n: Int)
}

pub fn declined(io: Logger) -> Nil {
  io.println("hi")               // [Unknown]: function skipped: TypeMismatch
  let _n: Int = "not an int"     // the error that makes the inference decline
  Nil                            // the whole function, and every call in it
}
```

`function skipped` is the structural one: a function the inference declines
takes every shadowed call in it with it, whatever the call itself looks like.

`graded coverage` lists every site charged this way, with its reason and its
`file:line:column`, so the whole package's worth can be read at once.

**How to avoid it** — rename the binding, which removes the ambiguity outright
and is what the compiler's own reading depends on not needing. Failing that, a
field `check` bound naming the field asserts that this *is* the field call and
what it costs:

```
check m.declined(io.println: [Stdout]) : [Stdout]
```

Nothing weaker discharges it: the wiring a `type` line or a construction site
would supply is the very reading in doubt.

A path dependency is typed the same way — from the consuming project's installed
packages, plus the path dependencies the dependency declares for itself — so a
shadowed receiver inside one reads exactly as it would in the project. The Gleam
fallback body of an `@external` a dependency declares is typed too, a package
installed from hex included: its modules sit under the consumer's own
`build/packages`, which is the tree the resolver reads.

One thing a `@target` pair does not get separately: a package that depends on
yours reads one `effects` line for it. Your own package is analysed once per
target, so its modules read each variant as itself, but the published line's
parameters are those of the variant written first, with names and labels filled
in from the others, and every variant's effects are stated over them. An effect
a variant charges through a parameter that list lacks — the extra one of a
variant taking more — reads `[Unknown]` for every caller reading the line.

```gleam
// src/app/pairs.gleam
@target(erlang)
pub fn run(first a: fn() -> Nil) -> Nil {
  a()
}

@target(javascript)
pub fn run(first a: fn() -> Nil, second b: fn() -> Nil) -> Nil {
  b()
}
```

```
effects app/pairs.run(a: [a]) : [Unknown, a]
```

A call `pairs.run(first: loud)` from Erlang-only code in a package that depends
on `app` reads `[Stdout, Unknown]`; the same call in `app` itself reads
`[Stdout]`.

A dependency's line over a name it defines once per target is written in the
variant its own target configuration selects: one named target, that target's
variant; defaulted targets, the variant a defaulted run reads; both targets, the
variant written first, as above. A consumer translates the line into the
variant its own target builds, matching each parameter by label, else by
position: each bound moves with the variables its payload introduces, wherever
the line uses them, and with what the callbacks they stand for return
(`e.returns`), and a variable naming a parameter moves with that parameter. A
catalog line over such a name, and the consumer's own `assume` line, are
written in the same variant and translated the same way, on every target the
consumer reads. The consumer's own line is weighed against the rules in the
variant each target builds: where its variants differ so that it breaks them
in one, that target refuses it with a warning naming the target, and the
others read it. The dependency's own line describes only the variants its
package was read on, so a consumer on a target the dependency's configuration
does not name does not read it: the call answers as a callee nothing declares,
`[Unknown]`, with the functions passed to it charged where it may run them, and
`graded effect` on the function answers `[Unknown]` for that target and names
it. That holds even where the other variant does exactly what the line says.

```gleam
// dep, whose gleam.toml names targets = ["javascript"]
@target(erlang)
pub fn run(first a: fn() -> Nil, second b: fn() -> Nil) -> Nil {
  a()
}

@target(javascript)
pub fn run(second a: fn() -> Nil, first b: fn() -> Nil) -> Nil {
  a()
}
```

```
effects dep.run(a: [a]) : [a]
```

`dep.run(first: loud, second: quiet)` reads `[]` in a JavaScript consumer, and
`[Stdout, Unknown]` in an Erlang one, where the Erlang variant runs `first`.
Naming both targets in `dep`'s `gleam.toml` and regenerating its spec gives the
Erlang consumer `[Stdout]`.

## 8. A `check` graded could not prove

The sections above are about *resolution* falling back to `[Unknown]`. A `check`
has a second failure mode: it asserts something graded could not decide either
way. Such a line is reported as **unproved** — beside the violations, so
`graded check` exits non-zero, and worded as graded's own limit rather than as a
defect in your code.

**A construction site whose wired value cannot be traced.** A field `check` weighs
the values the package wires into a field. A site wiring something graded cannot
follow to a function — a destructured local, a value pulled out of a data
structure, a computed expression — has nothing to weigh.

```gleam
pub fn build(chosen: List(fn() -> Nil)) -> Handler {
  let assert [first, ..] = chosen
  Handler(run: first)          // could not prove check m.Handler.run
}
```

**A factory no visible call reaches.** A factory wires the field from its own
parameter, so what it wires is whatever its callers pass. A factory this package
never calls — a public one built for consumers, say — has no site to weigh, and
none outside the package is one graded can see. A call reaches a factory's copy
only on that copy's own target. An ungated factory whose layout differs per
target has a copy on each, and so does a factory written twice under `@target`,
whatever its type: where only JavaScript code calls it, its Erlang copy is
unproved.

**How to avoid both** — wire the field at a site graded can trace, or declare the
field with an `assume` line, which is the trusted form for a field graded cannot
follow.

**A `where returns` clause whose operator cannot be derived.** The clause is
verified against the operator the function's body hands back, over the callback
positions of the function it returns: read from the written return type, else
from the type girard inferred on every target that builds the function. A
function whose return type is neither written nor inferred as a function, or
whose returned value does not resolve to one graded can follow, leaves the
assertion undecided.

```gleam
pub fn pick(x) {                // returns a type variable: no function type
  x
}
```

**A foreign producer's clause.** Only its foreign implementation decides what an
`@external` returns, so an `assume … where returns` declaration is what answers
for one; with none, the clause is unproved. Where a Gleam fallback body runs
beside the declaration there is no union of *operators* the way the effects
channel unions effect sets, so the clause has to contain the declaration and the
fallback's own returned operator separately — either half missing leaves it
unproved.

**How to avoid these** — give the producer a function return type, or declare
what a foreign producer returns with `assume <name> where returns : <operator>`.

## 9. A callback typed through another module's alias

A function passed where a callback is called with callbacks of its own is lifted
over its callback parameters, one binder per position, so each argument reaches
the parameter at its own position — a discarded parameter included. graded reads
a parameter as a callback from its annotation, following the aliases its own
module declares. An alias imported from another module is not followed, so a
parameter typed with one gets no binder, and the call reads `[Unknown]`.

```gleam
// callbacks.gleam
pub type Callback =
  fn() -> Nil

// lib.gleam
import callbacks

pub fn run_with(action: fn(fn() -> Nil) -> Nil) -> Nil {
  action(fn() { Nil })
}

pub fn drops(_cb: callbacks.Callback) -> Nil {
  Nil
}

pub fn caller() -> Nil {
  run_with(drops)          // [Unknown] — `callbacks.Callback` is not followed
}
```

**How to avoid it** — spell the parameter's type out (`_cb: fn() -> Nil`), or
alias it in the module that declares the function.

## 10. Path dependencies and the local packages they bring

**A path dependency's call into a dependency's running fallback body.** graded
summarizes your path dependencies before it walks the Gleam fallback bodies of
your dependencies' `@external`s, so a path dependency calling an external whose
body runs on your target reads `[Unknown]`, where your own call to the same
external is charged what the body does.

```gleam
// ../b/src/b.gleam — built for JavaScript, so the Erlang external's body runs
@external(erlang, "b_ffi", "ext")
pub fn ext() -> Nil {
  say()
}

// ../a/src/a.gleam
pub fn fa() -> Nil {
  b.ext()                  // [Unknown]; the same call in your own module is charged `say`'s effect
}
```

**A local package your `gleam.toml` does not declare by path.** Such a package —
one another path dependency declares, or one an installed package requires
that a path declaration provides — is loaded, and weighed against what graded
answered before it was. Its field `assume` lines are not applied: a field call
on its types reads exactly what it read before the package was loaded.

**An `@external` such a package declares.** Once graded has read the package's
source, an `@external` in it is foreign code. An `effects` line or a committed
`where returns` clause in your spec naming it no longer answers — graded cannot
see the foreign implementation those lines were inferred over — so a name that
read `[File]` may now read `[Unknown]`. Only a declaration answers: an
`assume` line in your spec, in that package's own spec, or in the catalog. A
`where returns` clause on an `assume` line stands while the declaration it
belongs to is built for your target; on a target where only the Gleam fallback
body is built, it is refused too.

**How to avoid them** — declare what the call costs with an `assume` line over
the function, or over its module.

---

Every fallback above is the conservative `[Unknown]`, never a silent `[]`: graded
would rather flag a call it can't prove than let an effect slip through unchecked.
When you hit one, the fix is always one of two escape hatches — an `assume` line
(over a field, a function, or a whole module) or a wider declared budget.

## 11. An inline closure charges the function that writes it

An inline closure's body is charged to the function that writes it, wherever
the closure is passed — to a callee that calls it, one that stores it, or one
that never runs it. That is an over-approximation, so nothing is understated,
but a function that only *describes* work pays for the work:

```gleam
import gleam/io

fn store(f: fn() -> Nil) -> fn() -> Nil {
  f
}

pub fn build() -> fn() -> Nil {
  store(fn() { io.println("x") })   // [Stdout], though nothing prints here
}
```

In a Lustre application this reaches `init` and `update`: an
`effect.from(fn(dispatch) { … })` they return is charged to them, and the
catalog's `effect.from` line charges a named callback's cost the same way, so
`init` reads what its effects will do when Lustre performs them.

**How to avoid it** — pass a **named function** instead of a closure. A
reference handed to a callee whose answer does not run it costs the builder
nothing — `store(loud)` reads `[]` — and nothing is trusted.

`effect.from` is a callee whose line does charge its callback, so in a Lustre
application the named callback needs a **per-function `assume`** in your own
spec beside it:

```
assume lustre/effect.from(effect: [effect]) : []
  where runs : [],
        carries : [effect([])]
```

```gleam
fn announce(_dispatch: fn(Msg) -> Nil) -> Nil {
  io.println("x")
}

pub fn init(_flags: Nil) -> #(Model, Effect(Msg)) {
  #(model(), effect.from(announce))   // [] under the line above; [Stdout] without it
}
```

The line trusts that whatever performs the effect is charged for it: here, a
`main` that starts the application, which reads `[Unknown]` until graded
follows effects through `lustre.application` (section 12). An inline closure
stays charged to `init` under it.

## 12. A function value graded cannot read, where it may run

A value reaching code that may run it is charged what it carries (see
[Function values in data](./REFERENCE.md#function-values-in-data)). Where graded
cannot read that, the charge is `[Unknown]`, where before this version it was
nothing at all:

```gleam
import app/ffi
import gleam/dynamic/decode
import gleam/json
import gleam/list

// `loud` prints; `quiet` does nothing

// a list from a foreign producer, relayed to a closure that calls each element
pub fn run_each() -> Nil {
  list.each(ffi.handlers(), fn(f) { f() })      // [Unknown]
}

// a value of a type variable, handed to a foreign runner
pub fn forward(x: a) -> Nil {
  ffi.run_any(x)                                // [Unknown]
}

// a decoder parameter, run by `json.parse`
pub fn parse(s: String, d: decode.Decoder(a)) {
  json.parse(s, d)                              // [Unknown]
}

// a fold step that calls its accumulator: `fold`'s line maps no value into it
fn step(acc: fn() -> Nil, _x: Int) -> fn() -> Nil {
  acc()
  loud
}

pub fn total() -> Nil {
  let _ = list.fold([1, 2], quiet, step)        // [Unknown]
  Nil
}
```

The same holds for:

- the result of a call no line describes, handed to code that runs it
  (`run(get())` with `get` foreign), including a value of an external type or
  `Dynamic` from a foreign producer;
- a value from a function the type inference did not read (see
  [`graded coverage`](./COVERAGE.md));
- a named decoder continuation (`decode.field("a", decode.int, next_fn)`):
  what `next_fn`'s result carries is unknown, so `decode.run` over it reads
  `[Stdout, Unknown]` where an inline continuation reads `[Stdout]`;
- a Lustre `main` that starts an application (`lustre.start(app(), "#app",
  Nil)`): `lustre.application` does not describe what its result carries, so
  `main` reads `[Process, Dom, Unknown]`;
- a field of a parameter relayed by the standard library
  (`list.each(["x"], cfg.on_item)` with `cfg` a parameter). Built in the same
  function, the field reads what it was built with.
- a function value in a record that a function of another module returns,
  where that value is a closure, a private function of that module, or what
  that function was handed: read outside the module that built the record,
  it is `[Unknown]`;
- a value large or deep enough that reading it reaches 10,000 values or 24
  levels, or a `case` choosing among more than 1,000 distinct functions: what
  is left is `[Unknown]`.

**How to avoid it** — say what the value carries where graded cannot see it. A
foreign producer's `assume` line takes a `carries` clause
(`assume app/ffi.handlers : [] where carries : [Stdout]`), and a runner
that only stores what it is handed takes `runs : []`. For a parameter, a
higher-order function, or `lustre.application`, there is no clause yet that
graded reads; widen the budget (`check app.parse : [_]`) for the functions
that need it.

## 13. A callback handed a value of a type variable

A function that calls its own callback parameter with a value of a type
variable reads `[Unknown]`, and so do its callers. The callback may run what it
is handed, and graded cannot read what a value of a type variable carries.
Before this version the call was charged what the callback does, and nothing
for the value:

```gleam
import gleam/dict
import gleam/io

pub fn apply(f: fn(a) -> b, x: a) -> b {
  f(x)                                          // [Unknown, f]
}

pub fn apply_int(f: fn(Int) -> Int, x: Int) -> Int {
  f(x)                                          // [f]: an Int holds no function
}

// built for Erlang
pub fn sum(d: dict.Dict(String, Int)) -> Int {
  dict.fold(d, 0, fn(acc, _k, v) { acc + v })   // [Unknown]
}

pub fn print_keys(d: dict.Dict(String, Int)) -> Nil {
  dict.fold(d, Nil, fn(_acc, k, _v) { io.println(k) })   // [Stdout, Unknown]
}
```

`gleam/dict.fold` is the common case. On Erlang graded walks the Gleam body
that runs there, which calls `fun` with the accumulator, the key and the value,
all of type variables, so every call to `dict.fold` built for Erlang reads
`[Unknown]` beside what its callback does. On JavaScript it reads what its
callback does: `sum` reads `[]`. These read `[Unknown]` until a later release
infers what those values carry.

**How to avoid it** — give the value a concrete type where it can have one
(`apply_int`). For `dict.fold`, fold the list `dict.values` or `dict.to_list`
returns:

```gleam
import gleam/dict
import gleam/list

pub fn sum(d: dict.Dict(String, Int)) -> Int {
  list.fold(dict.values(d), 0, fn(acc, v) { acc + v })   // []
}
```

Otherwise widen the budget (`check app.sum : [_]`) for the functions that need
it.

## 14. A spec generated by an older graded

graded reads every generated line in a spec — an `effects` line, an inferred
`where returns` operator — as computed by the graded reading it. A dependency
whose spec an older graded generated, or that was not regenerated after its
code changed, can under-charge you:

```gleam
// old_dep's spec, written by an older graded: effects old_dep.tick : []
pub fn tick() -> Nil {
  list.each([loud], fn(f) { f() })   // prints
}

// your module
pub fn go() -> Nil {
  old_dep.tick()                     // [] until old_dep's spec is regenerated
}
```

That is outside graded's guarantee, whose precondition is that every spec it
reads is current. `graded infer --check` on the dependency reports its spec
stale; on your own package it checks only your spec, and may pass.

**How to avoid it** — after upgrading graded, regenerate dependency specs (or
obtain current ones) callees first, then run `graded infer` on your project.
