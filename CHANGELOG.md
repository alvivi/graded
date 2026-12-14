# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- A function that returns a function gets its `where returns` clause from
  what its body hands back whether or not its return type is written: the
  returned function's callback positions come from the written type, else
  from the type girard inferred on every target that builds the function.
  `check proj.named : [] where returns : [Stdout]` over
  `pub fn named() { ffi.print }` was unproved for want of a return type
  annotation and now holds, a false clause is a violation, and a caller
  applying the result, `named()()`, is charged `[Stdout]` where it read
  `[Unknown]`. A clause over a function whose return type is neither written
  nor inferred as a function, or whose result graded cannot follow, stays
  unproved.
- A function value is read through what its function's body does wherever
  it is called or handed to code that may run it: a closure or capture
  applied, a module function handed to a parameter that runs it, an operator
  parameter's included, a choice of functions and closures applied option by
  option, and a returned function applied straight away to a higher-order
  argument. `ffi.run_twice(outer)` over `fn outer() { loud }` read
  `[Unknown]` and now reads `[Stdout]`; `call_next(apply_next)`, where
  `apply_next(k)` hands `k` the module's printing `loud`, reads `[Stdout]`
  where it read `[Unknown]`; and a decoder continuation named by function,
  whose result holds no function, no longer adds `[Unknown]`. Recursion
  through function values settles where the cycle's summaries do: two
  functions handing each other to a runner through captures read `[Stdout]`
  where they read `[Stdout, Unknown]`.

### Fixed

- `lustre.send`, `lustre.start`, `lustre.start_server_component`,
  `lustre.register` and `lustre/effect.perform` read `Unknown` beside every
  label their arguments carry, on every lustre 5 release: each can run code
  the call was never handed, such as callbacks a page or a server component
  installed earlier. `send` charges the runtime as well as the message, so a
  send to a runtime known to carry `Stdout` (a producer declared
  `where carries : [Stdout]`) read `[Process]` on lustre 5.0.0 to 5.7.1
  and now reads `[Process, Stdout, Unknown]`, and the two start functions
  charge the startup value as well as the app, so an `init` that calls a
  printing startup value reads `Stdout` where it started. A `check` that
  passed over one of these calls now fails unless its budget admits
  `Unknown` and names every label the arguments carry.
- An app on lustre 5.8.0 reads what it reads on 5.7.1: the bundled catalog's
  review of lustre covers 5.8.0, where it stopped at 5.7.1 and a newer
  release read every line as written. A pure `view` built from `html.div`
  read `[Unknown]` and reads `[]` again, so the README's
  `check app.view : []` passes. The builders 5.8.0 adds, 176 attribute
  builders, `event.on_double_click` and `server_component.provides`, hold
  only what they are given.
- On modem 2.1.1 to 2.1.3 and lustre_http 1.1.0 and 1.1.1, the current
  releases, performing `modem.push("/next", None, None)` reads
  `[Dom, Unknown]` where it read `[Unknown]`, and `lustre_http.get` charges
  what its expectation carries where the request is performed, not where it
  is built: the bundled catalog's reviews cover those releases, where they
  stopped at modem 2.1.0 and lustre_http 1.0.0.
- A function a call returns, applied to arguments, binds each callback to
  the argument at its own position in the returned function's type, written
  or inferred. `producer.make()(True, loud)` over
  `pub fn make() -> fn(Bool, fn() -> Nil) -> Nil` read `[]`, and
  `check app.main : []` passed; it now reads `[Stdout]`, and the check
  fails. A value piped into such a call through a capture binds at the
  capture's place: `loud |> producer.make()(True, _)` read `[]` and now reads
  `[Stdout]`. Piped into a call whose callee is itself an expression, a value
  follows the compiler wherever the arity of the function the callee
  evaluates to is known. That arity is read from the function's inferred
  type, the written return type of the function producing it, the
  parameters of an inline or `let`-bound closure, or the signature of the
  function a block names, defined in the module or imported, through its
  module's alias or a renamed import. With one parameter more than the call
  writes, the piped value comes first, so `loud |> producer.first()(True)`
  over `pub fn first() -> fn(fn() -> Nil, Bool) -> Nil` read `[]` and now
  reads `[Stdout]`; with any other count, the call is charged as written
  and the application of what it returns to the piped value is unresolved.
  Where nothing gives the arity, or the targets' inferred types disagree on
  it, that application is unresolved too. Every reading of the call follows
  the same rule, so `loud |> { box }(quiet)`, where `box` wires its first
  argument into a record's field, violates a `check` on that field's budget
  as `box(loud, quiet)` does. An operator with one binder for each
  parameter of the returned function binds them in order, whatever the type
  says about which parameters are callbacks:
  `where returns : fn(flag, f) -> [f]` over a producer returning
  `fn(Bool, fn() -> Nil) -> Nil` charges the callback passed second. Where
  the types do not otherwise match the returned operator, the application
  reads `[Unknown]`, and the functions passed to it are not charged:
  `where returns : fn(a, b, c) -> [a]` over the same producer reads
  `producer.make()(True, loud)` as `[Unknown]`. Where the written and the
  inferred types disagree, where neither decides the positions, or where
  neither gives any, an application with as many arguments as the operator
  has binders binds them in order, and one with any other count reads
  `[Unknown]` beside what the arguments it may run cost, also where the
  operator is one of several functions a value may hold.
- A call through a name that shadows an imported module, in a function built
  on two targets the type inference reads one at a time, is decided only
  where both readings resolve the access alike. Where one target's reading
  declines the function, or resolves the access otherwise, the call reads
  `[Unknown]` and `why` names that target (`read otherwise on javascript`);
  it read the first target's resolution alone.
- A positional construction of a type defined once per target with `@target`
  reads the fields of the definition built on the targets of the body that
  writes it, in a package naming no target too: `check app.main : []` over a
  JavaScript-only `main` building `Box(quiet, loud)` and calling `box.run()`
  passed where the JavaScript definition puts `loud` in `run`, and now fails.
  Imported constructors, a call to a factory or update function, and a field
  call on a value of the module's own type read their fields the same way.
- A field `check` reads a function body again on each target alone, among
  the targets where that Gleam body runs rather than a foreign
  implementation, when a checked site in it reads differently on some target:
  the constructor a name binds, its layout or field signature, or a factory's
  wiring. `check app/a.Box.run : []` passed over an ungated function building
  `Box(quiet, loud)` where the JavaScript definition puts `loud` in `run`, and
  now fails. Any other body is read once, on its own targets, an ungated one
  read on several targets through the Erlang definitions and imports. A call
  to a factory or update function reads the constructor it builds on the
  caller's target, and reaches the factory's copy only on that copy's own
  target: where the factory's layout differs per target, or the factory is
  written twice under `@target`, and only JavaScript code calls it, the check
  passed and now reads "could not prove" for its Erlang copy.

## [0.24.0] - 2026-11-27

### Added

- `assume` lines take three clauses that say what a function does with the
  function values its arguments hold: `runs : [v, …]` lists the arguments it
  may run, `relay : f(…)` says which of them a callback is handed, and
  `carries : [term]` says what its result holds. A bound on a parameter that is
  not a callback names what that argument carries:
  `assume myapp/ffi.run_all(fs: [fs]) : [] where runs : [fs]`. A spec that uses
  them needs this version of graded or later; an older graded ignores them.

### Changed

- Many answers change, each listed below beside what it read before, so a
  `check` that passed on 0.23.0 can fail on this version, and one that failed
  can pass.
- graded runs faster on large projects: `graded infer` over graded's own source
  takes about 2.5 s where it took 3.5 s.
- A package whose `targets` names both takes about 15% longer to analyse
  where it defines a name once per target with `@target`, or reads a
  dependency that defines a public function once per target, or a type once
  per target that can hold a function value on one of them.
- After upgrading, regenerate your dependencies' specs (or obtain current ones),
  callees first, then run `graded infer` on your project. A spec an older
  graded generated is read as current and can under-charge its callers, and
  `graded infer --check` checks only the package it runs on.
- A function value handed to code that may run it is charged there. In a list,
  tuple, record, result or map passed to a foreign function, to a function no
  line describes, or to a field call, it is charged what it does:
  `run_all([loud])` and `run(Wrapper(loud))` read `[Stdout]` where they read
  `[]`.
- A callback's call to its own parameter is charged what the function calling
  the callback hands it: `list.each([loud], fn(f) { f() })` and
  `list.each([io.println], fn(f) { f("x") })` read `[Stdout]` where they read
  `[]`.
- A function capture passed as a callback is charged as the function it
  captures: `list.each([1, 2], shout("x", _))` reads `[Stdout]` where it read
  `[]`.
- A value whose function values graded cannot read is charged `[Unknown]`
  where it may run, where it was charged nothing: a list from a foreign
  producer or a value of a type variable, for instance, and the other shapes
  in [LIMITATIONS.md](docs/LIMITATIONS.md#12-a-function-value-graded-cannot-read-where-it-may-run).
  Their callers read `[Unknown]` too, and a Lustre `main` that starts an
  application reads `[Process, Dom, Unknown]`.
- A function that calls its own callback parameter with a value of a type
  variable reads `[Unknown]`, and so do its callers: `apply(f, x)` with `x: a`
  reads `[Unknown, f]` where it read `[f]`. On Erlang every `dict.fold` call
  reads `[Unknown]` beside what its callback does;
  [LIMITATIONS.md](docs/LIMITATIONS.md#13-a-callback-handed-a-value-of-a-type-variable)
  shows a fold that reads exactly.
- An `assume` line without a `runs` clause charges every argument that is not
  a callback what it carries, and charges a callback it gives no bound as one
  the function may call. A module-level `assume` does the same for every
  function in its module. Add `runs : []` to a line whose function runs none of
  its arguments.
- The bundled catalog states what each name a review of the package covered
  does with the function values it is handed. The review of gleam_stdlib
  covers 1.0.0 to 1.2.0, where `list.each` and the other relays stay exact and
  `string.inspect(x)` stays `[]`. `effect.from` charges a
  named callback as it charges an inline one, so a Lustre `init` whose effect
  prints reads `[Stdout]` where it read `[Unknown]` or `[Stdout, Unknown]`. A
  name no review covered, or an installed version newer than the review, is
  read like a line you wrote, as
  [REFERENCE.md](docs/REFERENCE.md#the-catalogs-contracts) describes.
- A field value relayed by the standard library is charged:
  `list.each(["x"], cfg.on_item)` reads `[Stdout]` when `cfg` is built in the
  same function with `on_item: io.println`, where it read `[]`.
- `decode.run` over a decoder whose named continuation prints reads
  `[Stdout, Unknown]` where it read `[Stdout]`: what the continuation's result
  holds is unknown.
- A bound on a parameter that is not a callback, used in the line's effect
  term, is an error: `assume myapp/ffi.keep(value: [v]) : [v]` reports that
  `v` names what `value` carries. List it in `runs` instead:
  `assume myapp/ffi.keep(value: [v]) : [] where runs : [v]`.
- A dependency's spec line that breaks the rules for these clauses is refused
  as a whole and its function charged `[_]`, with one warning per spec.

- A local package graded now reads for the first time can change answers that
  involve it. A catalog line or module-level `assume` with no bounds over one
  of its functions now charges the callback you pass: a printing callback reads
  `[Stdout]` where it read `[]`. An `@external` it declares is foreign code: a
  running Gleam fallback body is charged beside its declaration, an `effects`
  line or committed `where returns` clause in your spec naming it no longer
  answers (`[File]` can read `[Unknown]`), and a `where returns` clause on an
  `assume` line is refused on a target where only the fallback body is built.
- A path dependency's call to a function with no bounds in the catalog or a
  module-level `assume`, in any package graded read the source of, now charges
  the callback it passes, as the project's own call does.
- A path dependency calling another now reads that package's own answer,
  `[Unknown]` included. When its name sorted after the package it calls, it
  read the catalog's answer, or `[Unknown]` where the catalog had none.
- `graded check` no longer reports an `assume` line's module as missing while
  `gleam.toml` declares dependencies and there is no `manifest.toml`, or while
  the manifest disagrees with `gleam.toml` or with the installed packages. Run
  `gleam deps download` or `gleam build` to bring them back in step. The same
  holds while the manifest lists a hex or git package and `build/packages`
  cannot be listed.
- In a `where returns` clause on an `assume` line, a variable stands for
  what is passed to the parameter whose bound introduces it, as it already
  did in the line's effects term. With
  `assume m.wrap(cb: [e], other: [cb]) : [] where returns : [cb]`, the
  returned function is charged what is passed as `other`, where it was
  charged what is passed as `cb`. Such a variable is no longer flagged as
  naming no bound.
- girard 4.0.2 or later in the 4.x series is required. Functions girard 3.0.0
  could not type, such as one that pipes into `echo`, are now typed, so a field
  call in one on a receiver only the type inference types reads the field's
  effects instead of `[Unknown]`.

### Removed

- The warning that a function passed as a value is not tracked. Such a function
  is charged where it may run, so a `check … : []` over
  `list.each([io.println], fn(f) { f("x") })` fails where it passed with a
  warning, and the charge names what was passed: "passes `loud` to
  `app/ffi.run_all`, which may run it".

### Fixed

- A recursive call is charged what the function does with the arguments the
  call passes, where it was charged nothing. With
  `fn choose(n, f) { case n { 0 -> f() _ -> choose(n - 1, shout) } }`,
  `choose(1, quiet)` reads `[Stdout]` where it read `[]`, and `check` reports
  it. The same holds through mutual recursion, a recursive function that
  returns a function, and a function that hands itself to another, and for a
  field of a record the function calls: with
  `fn choose(n, b) { case n { 0 -> b.run() _ -> choose(n - 1, Box(shout)) } }`,
  `choose(1, Box(quiet))` reads `[Stdout]` where it read `[]`.
- A function returning what another returns for one of its own callbacks
  publishes a `where returns` clause, and its callers read what they pass:
  with `fn outer(f) { inner(f) }` and `fn inner(g) { g }`, `outer(quiet)()`
  reads `[]` and `outer(shout)()` reads `[Stdout]`, where both read
  `[Unknown]`.
- An `assume` line over an `@external` answers only for the targets the
  external declares. Where its Gleam fallback body runs on another target your
  package is read on, callers pay the line's term unioned with what that body
  does, and a function the external returns is charged its `where returns`
  clause joined with what the body returns there — `[Unknown]` for a
  dependency's body. `assume dep.go : []` over an Erlang external whose
  JavaScript body prints read `[]` with both targets named and now reads
  `[Stdout]`, the explanation naming the body's share beside the line. This
  reverses 0.18.0's rule that a written line answers alone.
- A `carries` or `runs` clause on such a line applies only on the targets the
  external declares, in a package read on one target as on two. With
  `assume carrier.make : [] where carries : []` over an Erlang external whose
  JavaScript body returns a printing record, `ffi.sink(carrier.make())` read
  `[]` in a package read on JavaScript alone, and now reads `[Unknown]`; read
  on Erlang alone, it still reads `[]`.
- `graded infer` writes, for one of your own `@external`s whose Gleam body runs
  on another target your package is read on, `[Unknown]` unioned with what
  that body does — `run(f: [f]) : [Unknown, f]` where it wrote
  `run : [Unknown]` — as `graded effect` states, and `graded effect` no longer
  lists a bound for a callback its answer does not charge.
- A function defined once per target with `@target` is charged what each
  variant the package builds does: `get()` whose JavaScript variant prints
  reads `[Stdout]` where it read `[]`. Calling it, passing it and using what
  it returns had each read one variant, in a package with one target sometimes
  the one it never builds.
- A public function defined once per target has one `effects` line, where it
  had one per variant. Its parameters are those of the variant written first.
- In a package whose `targets` names both, `graded check` passes a line only
  where it holds on every target that builds the function, and names the
  targets each violation holds on, as in `(on javascript)`. `graded why` marks
  each contributor with the targets it comes from. A function built on one
  target is checked and explained there alone, as `graded infer` and
  `graded effect` read it.
- A call to a dependency's function defined once per target reads the
  dependency's line in the variant your target builds: a positional or
  labelled argument reaches the parameter it reaches in that variant, where it
  could reach another variant's, and `e.returns` in a `carries` clause is what
  the callback whose bound introduces `e` returns. A catalog line or your own
  `assume` line over such a function is written in the parameters the
  dependency publishes and read the same way. Your own line is weighed in the
  variant your target builds: one the rules forbid there is refused on that
  target alone, with a warning naming it, and read on the others, and a run on
  that target alone stops on it. The dependency's own line is read only on a
  target the dependency's `targets` names; on another, the call reads
  `[Unknown]`, with the functions you pass charged, and `graded effect` on the
  function adds `[Unknown]` for that target and names it, whether the run
  reads that target alone or beside the other. Its answer names the
  parameters, and the bounds of a `where returns` clause, as the dependency
  publishes them, whichever variant your target builds.
- A name is read as the binding it names where it is written. A pattern,
  destructured `let` or `use` binding that reuses a parameter's, a module
  function's or an unqualified import's name, a closure a `case` arm returns
  over its pattern, and a record field read after its stored name is bound
  again no longer borrow the other binding's effect: each read `[]` where the
  program printed, and now reads `[Unknown]` or what it calls.
- A `case` whose branches are themselves `case`s over the same functions,
  nested a few levels deep, is read once per distinct function. Inference over
  such code ran out of memory.
- A record a function returns, read in another module, is read by the
  returning module's names. A field holding what that function was handed now
  reads `[Unknown]`, and one holding a function of its module reads that
  function, where either could read an unrelated parameter or function of the
  reading module and give `[]` while the program printed.
- A call into a path dependency that your `gleam.toml` does not declare by path
  — one another path dependency declares, or one an installed package requires
  — resolves from that package's spec or source, where it read `[Unknown]`.
  Its answers only replace catalog lines and your own module-level `assume`
  lines, never another line of yours. Path dependencies that call each other
  resolve the same whatever their names. A path dependency's call into a
  running fallback body still reads `[Unknown]`.
- A path dependency calling another package's higher-order function binds the
  callback as your own call does: `b.apply(fn() { io.println("x") })` from a
  path dependency reads `[Stdout]`, where it read `[Stdout, Unknown]`.
- `graded check` reports `assume` lines naming no real module in a project
  with a path dev-dependency, or a path dependency declared by another path
  dependency. Before, such a project silenced the check.
- The same lines — module-level, or naming a function of a module graded
  cannot place — are reported in a project depending on a package Gleam
  builds with rebar3 or mix: one with no Gleam module, an Elixir package
  with no `src/`, or one whose optional dependencies are not installed.
  Before, such a dependency silenced the check too.
- A symbolic link leading back to one of its own parent directories is skipped,
  as the Gleam compiler skips it. graded no longer refuses a project holding
  one, or reads a dependency holding one as having no modules.
- `graded check ../app/src/`, and any argument starting with `..` that ends in
  or repeats a slash, report what `../app/src` reports; they passed over
  violations.
- Run from the package root, a folder outside `src/` that no nearer
  `gleam.toml` encloses reads its own spec however it is spelled. An absolute
  path read the package's spec, and `infer` wrote the folder's effects into it.
- A `..` path to a folder outside the current directory, with no `gleam.toml`
  of its own, no longer reads the current directory's package.
- Run from the package root, `graded format` on a `src/` subtree formats the
  package's spec.
- A directory argument that does not exist, or that the OS does not resolve,
  is an error for every command. `graded check src/typo` reported "all checks
  passed".
- A function defined once per target with the deprecated `@target(erl)` and
  `@target(js)` is read on the targets they name. In an Erlang package,
  `make()` whose `@target(erl)` variant prints reads `[Stdout]`, where it could
  read the `@target(js)` variant's `[]`.
- `echo` is charged `[Stderr]`, piped or not: `fn f(x) { echo x }` reads
  `[Stderr]` where it read `[]`.
- What a `let assert` message and a bit-array `size(…)` expression do is
  charged: `let assert [x] = xs as { echo "none" }` and
  `<<0:size({ echo n })>>` read `[Stderr]` where they read `[]`.
- A module declaring a cyclic type alias, such as `type A = B` beside
  `type B = A`, no longer makes graded hang.
- Two imports binding one name, each kept to its own target with `@target`,
  bind it on their own targets. With `@target(erlang) import louder as chosen`
  beside `@target(javascript) import quieter as chosen`, `chosen.emit()` in an
  Erlang package reads `louder.emit`'s `[Stdout]`, where it could read
  `quieter.emit`'s `[]`. A package naming both targets is read on each, and one
  naming neither reads the Erlang import, save in a body `@target` keeps to
  JavaScript.

## [0.23.0] - 2026-11-12

### Added

- `graded infer --check` exits non-zero when inference would change the spec
  file, printing the diff `--dry-run` previews, so CI can fail on stale
  `effects` lines. It writes nothing; `run_infer_check` is the same gate in the
  API.
- The catalog covers modem 2.x: `modem.initial_uri` reads the browser's
  location (`[Dom]`), and `init`, `advanced`, `push`, `replace`, `load`,
  `forward`, `back` and `simulate` only build values, so they are pure. Before,
  these calls read `[Unknown]`.

### Changed

- **Breaking (library API).** `GradedError` has a new `StaleSpec(path, diff)`
  variant, which `run_infer_check` returns. A `case` that matches every
  `GradedError` variant must handle it.
- graded is verified on Gleam 1.19.0, and `graded coverage` reports it as
  `(verified)`. The verified versions are 1.15.4, 1.16.0, 1.17.0, 1.18.0 and
  1.19.0; the `gleam >= 1.15.4` requirement is unchanged.
- `check`, `infer`, `effect`, `why` and `coverage` stop with an error when
  graded's bundled catalog can't be found or holds no catalog file. They warned
  and carried on, answering `[Unknown]` for every call the catalog covers.
- `graded format` keeps a comment with the statement directly below it, moving
  them together as it sorts, instead of moving every comment to the top of the
  file. A comment block followed by a blank line, or ending the file, still
  goes to the top. `graded infer` removes a stale `effects` line's comment with
  it.
- `graded effect --format=graded` prints its provenance comments above the line
  instead of below, so a pasted answer keeps them through `graded format`.

### Fixed

- On JavaScript, graded finds its bundled catalog where it is installed, as it
  does on Erlang. Run as a path dependency or from outside the package root, it
  found none.

## [0.22.0] - 2026-09-29

### Added

- An `assume` line can apply a bound's variable, so a foreign function that
  hands its callback a function of its own can declare what that function does:
  `assume m/ffi.with_tx(cb: [cb]) : [cb([Db])]`. Such a line read `[Unknown]`.
- The catalog covers `gleam/javascript/promise.new`, so a promise built in your
  code charges what your callback does instead of `[Unknown]`.
- `graded check` warns when an `assume` line's bound names a parameter the
  function does not have.

### Changed

- A dependency's spec now speaks only for the modules that package ships. Its
  lines about other code — the standard library, other dependencies, your own
  modules — and its unqualified field lines (`assume Repo.find : [Disk]`) are
  ignored with a warning, and those names answer from their own package, the
  catalog, or `[Unknown]`. A `check` over such a call can change result; the
  same line in your own spec restores the old answer.

### Fixed

- Calling a function picked by a `case` (`let op = case flag { … }` then
  `op()`, or `case flag { … }(x)`) now charges what every branch's function
  does. It could charge nothing or the wrong function, so a `check` could pass
  over code that performs the effect and can now fail. A `case` piped into
  (`x |> case … { … }`) now charges its subject and branches too.
- A call labelling an argument with a sibling parameter's name now binds each
  argument to the right parameter: `f(first: loud, cb: quiet)` against
  `fn(first cb: …, cb other: …)` charged `quiet`'s effects and now charges
  `loud`'s. Under a module-level `assume`, a callback passed by position is now
  charged too, not only one passed by label.
- An `effects` line spelled as an operator (`effects m.f : fn(x) -> [x]`) now
  reads `[Unknown]` when the function is passed as a value, as it already did
  when called. It could reduce to effects the line never stated.
- A function that ignores a callback parameter (`fn ignores(_f: fn() -> Nil)`)
  now charges what its body does when passed to a function that calls it with
  a callback, instead of `[Unknown]`, and with several callback parameters each
  argument reaches its own position. `graded infer` rewrites the lines this
  touches: `[x([y])]` becomes `[y]`, and a function returning such a function
  writes `where returns : fn(_) -> []`.
- A function handed to a labelled parameter that itself takes a callback
  (`with action: fn(fn() -> Nil) -> Nil`) now charges what it does with that
  callback instead of adding `[Unknown]`.
- `graded infer` no longer writes `effects` lines it cannot read back, such as
  `[([])]`, which stopped every later command on a parse error. A callback
  picked by a `case` and called now writes what each branch does; any other
  such term is written `[Unknown]`, what it always charged. Lines earlier
  versions wrote as `[Unknown([])]` read as `[Unknown]`, and an unreadable line
  already in a spec must be deleted by hand once.

## [0.21.0] - 2026-09-23

### Changed

- A dependency's spec with a line graded cannot read now uses every other line
  in the file, where one such line used to cost the package its whole spec. The
  path the rejected line names is charged the wildcard `[_]` from that
  dependency rather than from the bundled catalog, so it fails every budget but
  `[_]`. A rejected line whose path names a *module* is charged as the blanket
  its shape states: every name in that module answers `[_]`, and the file's own
  `effects` lines for it yield, exactly as they yield to a blanket graded can
  read. A name that used to fall to the catalog or `[Unknown]` now answers from
  the dependency's own line, and a `check` over a call into it can newly pass or
  newly fail. The warning names the first three rejected lines and counts the
  rest.
- A path dependency whose spec file is there but cannot be read — a directory at
  the spec path, bytes that are not UTF-8, denied permissions — is now inferred
  from its source, with a warning naming the cause, where it used to answer
  nothing at all and print nothing. A `check` over a call into it can newly pass
  or newly fail.
- A dependency's module-level `assume` over a module that package ships now
  answers for every name in it, including the ones the bundled catalog covers
  with a per-function line. Path dependencies and installed packages alike, so a
  `check` over a call into such a module can newly pass or newly fail. A
  module-level line naming a module its package does not ship still changes
  nothing.
- A path dependency with no spec file of its own now answers from its own source
  for every function graded fully resolved there, in place of the bundled
  catalog's line for that name. One graded could not resolve still answers from
  the catalog — now from the catalog's module-level lines too, where an
  unresolved `[Unknown]` used to answer instead. Either half can turn a passing
  `check` into a failing one or the reverse; `graded effect` and `graded why`
  name the source that answered.

## [0.20.0] - 2026-09-12

### Added

- `graded coverage [dir]` reports what the type inference could and could not
  read of a package: the versions in play beside the ones graded was verified
  on, the targets it typed on and why, how many modules and definitions it
  read, declined or left out, every declined definition with its error bucket,
  and every call charged `[Unknown]` with its reason and its `file:line:column`.
  A line names any version that is not one graded was verified on, and any
  girard the analyzed project pins other than the one running. It is read-only,
  decides nothing, and always exits 0. Every count and every listing is walked
  with a worked example in [docs/COVERAGE.md](docs/COVERAGE.md).
- `graded why` now prints a **typed resolutions** section after the blocks: one
  line per `name.label(args)` in the function's own body, stating what the type
  inference resolved the site to beside what graded charged it as, and whether
  the two agree, name different halves of one site, or disagree. Most rows
  report the resolution beside graded's answer and change no charge; a row
  reading `decided by the type inference` is one where the resolution is what
  chose between the module call and the field call.

### Changed

- `gleam.toml` now states a compiler requirement, `gleam >= 1.15.4`. Versions
  below it were not verified and are not claimed.
- A definition gated to a build target with `@target` is now typed for that
  target. The type inference runs once per target the package's own source
  gates a function to, and each definition is read on the target that builds
  it, so a shadowed receiver inside a `@target(javascript)` function of an
  Erlang package — and the mirror — now reads the module or the field it
  resolves to instead of `[Unknown]`, and a `check` over such a body that
  could not be satisfied before now can be. A package with no gated function
  runs the inference once, exactly as before.
- A call through a receiver that shadows an imported module is now read as the
  module call or the field call by the type inference, not by a written
  parameter annotation. Where the inference settles neither, the call charges
  `[Unknown]` and `graded check` and `graded why` name the reason — the
  enclosing function was skipped, the definition belongs to the other build
  target, or the site resolved to nothing, or to something its name does not
  match.
- A path dependency inferred from its source is now typed by the type
  inference the way the project is, resolved against the consuming project's
  installed packages and the dependency's own path dependencies. Calls it used
  to charge `[Unknown]` — a field call on a receiver only the inference types,
  a receiver that shadows a module — now get the field's or the module's
  effects, both in the dependency's own modules and in the Gleam fallback body
  of any dependency's `@external`.
- girard 3.0.0 or later is required: the typed resolutions `graded why` prints
  are read from the reference resolutions it reports.
- A field call whose receiver is an alias of a narrowed value, or is bound
  inside the branch that narrowed it, now charges the field's own effects
  instead of `[Unknown]`. A `check` line over such a body that could not be
  satisfied before now can be.
- A receiver that shadows an imported module and whose inferred type is a
  tuple or a function now resolves to that module, instead of reading
  `[Unknown]`. A written `fn(..)` or tuple annotation already did this; the
  inferred type now covers closure parameters, which no annotation reaches.
- A receiver that is a bare alias of another parameter (`let list = e`) is now
  read against *that* parameter's type annotation rather than against nothing.
  A label the type declares on no variant now resolves to the module the
  receiver's name shadows, instead of reading `[Unknown]`; a label it declares
  stays the field. An alias of a *field* of a parameter is unaffected.

### Fixed

- A module imported under a discarded alias (`import app/b.{helper} as _b`) is
  now inferred before the module that imports it. Such an import drew no edge
  in the import graph, so a call to one of the unqualified items it brings in
  could be charged `[Unknown]` for having been walked first.
- A qualified call is no longer charged against a module imported under a
  discarded alias (`import gleam/http as _ghttp`). Such an import binds no
  module name, so `http.f(..)` beside it names whatever other import does —
  what the compiler reads, and now what graded charges. The spec lint reads a
  *type* qualifier the same way, so a field line written `http.Handler` beside
  such an import is no longer resolved through the discarded module.
- A call through a receiver that shadows an imported module, whose variant
  nothing fixed and whose type is unknown, now charges `[Unknown]` instead of
  the value its construction site wired in; `graded check` and `graded why`
  blame the module shadowing rather than an untraceable value. A hand-written
  field bound (`check f(c.send: [Net])`) still answers, and nothing changes
  where the receiver's type is known.
- A call through an un-narrowed call result named after an imported module,
  whose label sits on one variant of the receiver's type only, is now charged
  as the module call the compiler emits. Such a body — `let io = make_logger()`
  followed by `io.println("hi")` — could be reported pure before, and a `check`
  line over one can start failing.

## [0.19.0] - 2026-09-01

### Added

- `check <module>.<Type>.<field> : [...]` is now verified instead of warned
  about: every value the package wires into a function-typed field — direct
  construction, record update, or a call to a factory or update builder — must
  stay within the budget. Sites outside the package are not visible, so a
  constructor called from elsewhere is not covered.
- `check <module>.<function> : [...] where returns : <operator>` is now verified
  too: the operator the function hands back must be contained by the declared
  one. Neither shape answers a lookup — an `assume` line still declares a
  field's effect or a foreign producer's returned operator.
- An assertion that can be neither proved nor disproved — an untraceable wired
  value, a factory no visible call reaches, a producer with no return type
  annotation — is reported as unproved and `graded check` exits non-zero,
  instead of passing.
- Warnings for a field path naming no field, a field no variant makes callable,
  and a callable field nothing in the package constructs.

### Changed

- `graded effect` now states the `where returns` clause a name answers with, in
  both formats, naming the source that wrote it — which need not be the one that
  wrote the effects half. A clause the printed line's own bounds do not scope is
  stated in the comment channel instead.
- A `check` line's `where returns` clause is linted for unbound and aliased
  variables like every other live clause. A bound list or `where returns` clause
  on a *field* path is reported as unsupported; the field budget on that line is
  still verified.

### Removed

- `graded.pack_project` no longer takes a tarball path: the signature is now
  `pack_project(project_root: String)`, and the archive it patches is
  `build/<name>-<version>.tar` and no other. The `graded pack` command never
  accepted an archive path, so nothing changes for it. A caller that named a
  path builds the archive at the default location instead — re-run `gleam
  export hex-tarball` if it built the archive itself, or copy the one it kept
  to `build/<name>-<version>.tar` before packing.

### Fixed

- A call through a local name that shadows an imported module is now charged as
  the module call the compiler emits, where the label is not on every variant of
  the receiver's type or sits at a differing position or type in one. Such a
  body — `gleam/io.println` called through a parameter named `io` — could be
  reported pure before; a receiver narrowed to one variant is unaffected, and a
  `check` line over one of the rest can start failing.
- A call through a name that shadows an imported module now resolves to that
  module where the receiver's type declares the label on no variant, instead of
  reading `[Unknown]`. A parameter named `result`, `list` or `int` no longer
  leaves every public entry that reaches it undetermined.
- A name bound by a `case` pattern no longer inherits the type annotation of the
  parameter it shadows, so a field call on it is charged against the value it
  actually names. Effect sets that were under-reported for such a body grow, and
  a `check` line over one can start failing.
- `graded pack` on a package whose `gleam.toml` states no `version` now says to
  add one, instead of advising a tarball path that no caller could pass.
- `graded infer --dry-run` no longer stalls previewing a large spec file. A
  five-thousand-line spec with every tenth line changed took 43 seconds to
  preview and now takes milliseconds.
- A field call whose receiver shares a name with an imported module now resolves
  to the receiver's own field where the value is known to have one, instead of
  to the module. `let int = Fmt(to_string: shout)` then `int.to_string("hi")`
  was charged the pure `gleam/int.to_string` for a body that writes to stdout,
  so a `check` line that passed on such a receiver may now fail.
- `graded format --stdin` now reports a read error and exits non-zero instead of
  treating it as end-of-input, which truncated the spec and exited successfully.
  The read is UTF-8 on both targets.
- A catalog file whose name is not a bare `major.minor.patch` is now skipped
  with a warning, rather than read as some other version — `1.x.3` as `1.0.3`,
  `1.2.3-rc.1` as the stable `1.2.3`. The installed version a file is selected
  against still compares by its prefix.
- A record of another module's type constructed positionally
  (`handler.Handler(io.println)`) now routes its arguments to the fields they
  fill, through the defining module's labels — this package's modules and its
  dependencies' alike. Only labeled wiring crossed a module boundary before, so
  a field call on such a record read `[Unknown]`.

## [0.18.0] - 2026-08-28

### Added

- `graded check` now warns about an `effects` line whose path is not
  `module.function` — a field path (`myapp/ui.Handler.on_click`) or a bare
  module path. Such a line resolves nothing and the next `graded infer` deletes
  it, both silently until now. A field's effect is declared with an `assume`
  line. An `effects` line naming a function that no longer exists is untouched:
  that tier is regenerated from source.

### Changed

- **Breaking (library API).** Every type the public API names is now defined in
  `graded` itself, so calling it never means importing `graded/internal`. The
  CLI is unchanged.

  - `run` returns `List(ModuleReport)` — per file, its rendered warnings and
    violations — not `List(types.CheckResult)`.
  - `run_effect_formatted` takes `graded.Graded` / `graded.Prose`.
  - `catalog_list` and `catalog_show` replace `run_catalog`.
  - `run_format_stdin` returns `Result(String, GradedError)`.
  - `GradedParseError` and `InvalidConfig` carry the cause as a `String`, and
    `InvalidConfig` now says what was wrong with the manifest.
  - `infer_path_dep` and `run_effect_from_project` are `@internal`.
- An `assume` line over your own or a dependency's `@external` now answers
  alone even where a Gleam fallback body runs; previously the body's effects
  were unioned into what callers pay. Explanations quote the suppressed half,
  the external's own `check` line still weighs the body, and catalog and
  module-level assumptions keep the union.
- A written `assume … where returns` clause on such an external is now
  trusted, where it was previously refused whole.
- A boundless `assume` over a higher-order external now charges its callback
  argument however the external is reached — called, passed to a helper, wired
  into a field, referenced by a sibling — where only a direct call charged it
  before. Checks that passed because the external was handed around as a value
  may now fail; a line with its own bound list is unaffected.
- A module-level `assume` says nothing about the callbacks its functions are
  handed, so `assume myapp/util : []` over `util.each(cb)` now charges each
  caller the callback it passes. Previously that callback was charged to
  nobody.
- A Gleam function a catalog entry declares — `gleam/list.map` and kin —
  charges its callback when passed as a value or wired into a field. Direct
  calls are unchanged.

### Fixed

- A `gleam.toml` that cannot be read is now an error naming the cause. Any read
  failure used to fall back to defaults, so `check` and `infer` silently used a
  spec file named after the directory. A missing `gleam.toml` still defaults.
- A callback parameter typed through a `fn` alias — `run(action: Action)` with
  `type Action = fn() -> Nil` — now resolves like a directly annotated one. It
  read `[Unknown]`, or charged too little where the callback was discharged, so
  checks that passed on the old answer may now fail.
- A helper whose callback parameter carries no `fn(...)` annotation now charges
  callers in its own module what callers elsewhere paid, not `[Unknown]`.
- `x |> f(_, y)` now charges the caller the callback it pipes in. The piped
  value bound nothing, so such a call could read as pure.
- A call from inside a walked fallback body to an external declared for the
  walk's targets now charges its callback arguments beside the declaration,
  instead of the declaration alone.
- An import cycle no longer drops a higher-order external's callback charge:
  callers pay each callback argument's effects beside the body's `[Unknown]`.

## [0.17.0] - 2026-08-26

### Added

- Catalog entries for the 1.x majors of `gleam_stdlib`, `gleam_erlang` and
  `gleam_otp`. The old majors stay bundled, so older installs keep resolving.
- An `assume` line over a function takes a bound list.
  `assume myapp/ffi.each(f: [f]) : [f]` charges a caller the callback
  argument's actual effects, and `assume myapp/ffi.wrap(cb: [cb]) : []
  where returns : [cb]` declares the closure a producer hands back. As ever,
  nothing verifies an assumption. The effects term is flat — anything deeper
  reads `[Unknown]` — and bounds on a module or field path are a parse error.
- Two new warnings on bounded lines: an effects-term variable no bound's
  payload binds (no call site can ever resolve it), and a payload reusing
  another bound's parameter name (`cb: [e], other: [cb]`), which can charge
  the term and the `where returns` clause different arguments.

### Changed

- The catalog entries for `simplifile`, `gleam_httpc`, `gleam_http` and
  lustre's `server_component` now cover their full surfaces, resolving calls
  that previously read `[Unknown]`.
- `gleam/crypto.strong_random_bytes`, `gleam/float.random` and
  `gleam/int.random` are now charged `[Random]` instead of reading as pure.
- An `assume` line's `where returns` clause is accepted when the line's own
  bounds scope its variables, instead of being dropped for not being ground;
  the warning for an unscoped clause lists only the open variables.
- A `where` region takes a comma-separated clause list. `returns` is still the
  only key graded reads; any other key now parses, warns once per line, and is
  kept verbatim by `graded format` and `graded infer` instead of failing the
  file.
- A statement past 80 columns wraps its `where` region onto an indented
  continuation, one clause per line; the reader accepts either form.

### Fixed

- A decoupled bound (`cb: [e]`) scoping a `where returns` clause now binds
  the clause's variable by parameter name, on `effects` and `assume` lines
  alike — previously `[Unknown]`, or, with an aliased payload
  (`cb: [e], other: [cb]`), silently another parameter's argument. The same
  fix covers a producer called unqualified in its own module.
- `graded pack` refuses a tarball whose contents name an absolute path, instead
  of copying the host file at that path into the archive it tells you to
  publish. A name escaping the package with `..` is refused too.
- `graded pack` refuses an archive carrying a symlink, directory, or device
  member, naming the entry and its kind. Such a member was dropped from the
  output, and the run then failed on a files-list mismatch that named nothing.
- `graded pack` refuses a tarball whose stored `CHECKSUM` does not match its
  contents, rather than replacing it with a fresh one and handing you an
  archive that verifies.
- A malformed tarball now says what is wrong with it — not a tar, a missing
  member, a `metadata.config` that does not parse, a `contents.tar.gz` that is
  not gzip — instead of failing with a raw Erlang term.
- `graded pack` no longer follows a symlink planted at its temporary output
  path while it writes.
- A `where returns` clause on a path dependency that vendors a catalogued
  package now resolves the returned function at the call site, instead of
  charging it `[Unknown]`.
- A clause variable its own line does not scope no longer binds to a call
  argument. Such a clause resolves to `[Unknown]`, and `graded check` reports it
  as open.
- An operator-spelled effects term (`m.f : fn(x) -> [x]`) no longer fails the
  spec file. Every spelling of a statement — bounded or not, any status —
  now reads the same term language, and an operator term reads `[Unknown]`.

## [0.16.0] - 2026-08-24

### Changed

- A call into a dependency `@external` whose Gleam fallback body runs on a
  target you compile is now charged what that body does — read from the
  dependency's source under `build/packages` and walked like one of your own —
  instead of `[Unknown]`. A field call in such a body resolves through the
  field `assume` lines in reach, the dependency's own and yours for its types.
  Callers of `gleam/dict.insert` and its stdlib kin lose their inherited
  `[Unknown]`, so a `check f : [Unknown]` written over the old answer now
  fails, and a committed `effects` line for such a caller changes on the next
  `graded infer`.
- `graded effect` for a dependency `@external` with a running fallback now reads
  that dependency's module before answering, so the query and `graded check`
  quote the same charge.
- graded requires girard 2.1.1 or later, whose shipped spec is written in the
  current grammar. 2.1.0's carried a retired line, which graded rejected the
  file over, resolving calls into girard as unannotated.

### Fixed

- A field call on a parameter typed from its annotation alone (`insert(r:
  Runner)`) now reads a module-qualified `assume myapp/store.Runner.run :
  [Disk]` line, not only a bare `assume Runner.run`. Such a line keyed nothing,
  so the call stayed polymorphic in the field and a caller constructing the
  record specialized the declared effect away.
- A field call on a parameter annotated with an imported type (`insert(r:
  model.Runner)`, however that import is written) now reads the field `assume`
  keyed by the module defining it. A qualified annotation named no type at all,
  so the call cost `[Unknown]`.

## [0.15.0] - 2026-08-23

### Changed

- **Breaking.** `external effects` and `type` lines are now written `assume`.
  What a line covers is read off its path: `assume gleam/list : []` a module,
  `assume gleam/io.println : [Stdout]` a function, `assume
  myapp.Handler.on_click : [Dom]` a function-typed field. The rewrite is
  mechanical:

  ```sh
  sed -i 's/^external effects /assume /; s/^type /assume /' your_package.graded
  ```

  An old spelling is a parse error naming the line and its rewrite, so nothing
  is silently reinterpreted. Bundled catalog files are already rewritten; a
  dependency's spec must be regenerated before its entries are read again.
- **Breaking.** A returned operator is now a `where returns` clause of the
  statement it belongs to, not a line of its own: `effects myapp.make_logger :
  [] where returns : [Stdout]`, and for a foreign producer `assume
  myapp/ffi.make_client where returns : [Net]`. `returns` and `external
  returns` lines are parse errors naming their rewrite — delete an inferred one
  and re-run `graded infer`, rewrite a declared one as an `assume` clause.
- **Breaking.** Upgrade every consumer of a spec to this version *before*
  rewriting that spec to the new grammar. An older graded reads a line it does
  not know as no line at all, so it checks the package as if unannotated and
  says nothing — the one direction the parse errors above cannot cover.
- An `assume` may now carry a clause alone: `assume myapp/ffi.make_client where
  returns : [Net]` states what the producer hands back and claims nothing about
  its own effect, so the catalog or a dependency's spec keeps answering for it.
- An inferred clause now carries a bound for every callback it mentions —
  `effects myapp.traced(action: [action]) : [] where returns : fn(cb) ->
  [Stdout, action([cb])]` — so a decorator whose callback runs only inside the
  closure it returns resolves at the call site instead of costing `[Unknown]`.
- An assumption no longer deletes the inferred clause of the functions it
  covers. `assume db : []` declares what those functions *do*; what one of them
  *returns* is a separate claim, so the clause stays in the spec and consumers
  still resolve the returned function.
- A clause whose variables name no callback parameter of the function is
  flagged by the spec lint and resolves to `[Unknown]`, replacing the warning
  about a polymorphic `external returns` operator. On an `assume` line the
  warning names that channel's own rule: a declared operator must be ground,
  since an assumption carries no bound list to scope a variable with.
- A `check` on a field (`check myapp.Handler.on_click : []`) now warns that
  nothing verifies that shape yet, rather than that the name matches no
  function, and a `check` carrying a clause warns about the clause alone — the
  effects budget on that line is enforced as on any other `check`.

### Fixed

- A `.graded` spec file with a line the parser rejects is now an error naming
  the file and the line, from every command; `format --stdin` names it too, and
  a *dependency's* unparseable spec is a warning naming the package, with its
  entries ignored. Such a file used to read as empty — `check` passed with
  nothing to check, and `infer` wrote its merge over the hand-written lines.
- `graded pack` now refuses to inject a spec the parser rejects, naming the
  file and the line and leaving the tarball untouched. It used to publish one
  happily, and every consumer's loader then dropped the whole file — the
  package shipped with no effect metadata at all.
- A near-miss of the clause keyword — `check myapp.f : [] where returns:
  [Stdout]` or `check myapp.f : []where returns : [Stdout]` — is now a parse
  error instead of an effect variable named after the typo that formatted back
  byte-identically, so a clause that did nothing looked like one that worked.
  An effect set may hold only bare labels and variables.

## [0.14.0] - 2026-08-20

### Added

- New `graded catalog [package[@version]]` command: lists the bundled catalog
  files, or prints the one selected for an installed package (or an explicit
  version), as a valid `.graded` file with a header comment naming the
  selection. Selection follows the `manifest.toml` of the package enclosing the
  directory given — or the current directory, from a subdirectory too — and a
  directory, manifest or catalog directory it cannot read is reported by name
  instead of answered around. Shows the bundled catalog only; `graded effect`
  answers what wins for a name.

### Fixed

- A dependency installed at a pre-release or build-metadata version
  (`1.2.0-rc.1`, `1.2.0+build.5`) now resolves against the catalog entry for
  its `1.2.0` release. Such a version compared as `0.0.0`, so the highest
  bundled entry stood in for it.

## [0.13.0] - 2026-08-20

### Added

- `external returns <module>.<function> : <operator>` declares the closure an
  FFI producer hands back, so calling it resolves instead of costing
  `[Unknown]`. The line is hand-written and preserved by `graded infer`, and it
  answers where the declaration stands alone — a call refuses it where the
  declaration is out of the build's reach or a Gleam fallback body runs beside
  it, and says which. Dependencies and path dependencies can ship the line for
  their own producers.

## [0.12.1] - 2026-08-19

### Fixed

- A catalog entry that both declares a function `external effects` and carries
  an `effects` line for it now resolves to the declaration, so the function's
  effects no longer come from a term whose parameter bounds were dropped.
- Two catalog files keying the same function now settle it whole: the file
  whose `effects` line wins the term supplies its parameter bounds too. A
  higher-order entry another package declares `external effects` no longer
  loses its bounds — and with them its callers' effects — depending on which
  catalog file was read last.
- A stale duplicate copy of a dependency module left under `build/packages` —
  a dependency moved to a path dependency without a `gleam clean` — no longer
  has a say in anything graded reads from dependency source. The copy the build
  compiles against alone decides whether an `external effects` line naming one
  of its functions is dead, which parameter signatures match at call sites,
  which update builders resolve, and which of its functions are foreign; a
  winning copy graded cannot read contributes nothing and still shadows the
  stale one beside it.

## [0.12.0] - 2026-08-18

### Added

- New `graded why <name>` command: explains where a function's effects come
  from, one line per effect contributor, naming the source that resolved each
  one or the reason it stayed `[Unknown]`. Works for any project function,
  private ones included, with or without a `check` line, and writes nothing.
- New `graded effect <name>` command: looks up a function or type-field
  effect and prints it in prose, without writing the spec file or the cache.
  Pass `--format=graded` for a `.graded` line that parses back.
- `graded effect` names the source that answered — your spec, a dependency's
  shipped spec, a catalog entry, inference — as a `source:` line in prose and
  a `// resolved from ...` comment in `--format=graded`.
- New `graded infer --dry-run` flag: prints a line diff of what `infer` would
  change in the spec file, and writes nothing.
- New `graded pack` command: injects the configured `.graded` spec into the
  hex tarball built by `gleam export hex-tarball`, so the spec ships with the
  package and downstream projects read it with no setup.
- New `graded --help` and `graded --version`.
- New `[tools.graded].targets` setting for packages built for more than the
  one target `gleam.toml`'s `target` field can name.
- A record field set through a builder (`with_*`) record update now resolves
  to the set value's precise effect, last-write-wins, instead of `[Unknown]`
  — including when the builder lives in a dependency.

### Changed

- BREAKING: a per-function `external effects` line naming one of your own
  Gleam-bodied functions is now ignored, with a warning — the body is what
  runs, and every path now walks it. `graded infer` deletes the line and
  writes the `effects` line it was suppressing. There is no replacement
  override: fix the source or widen the `check` budget. The module-level
  `external effects <module>` form is unchanged.
- A `check` line on an `@external` function is now verified against what
  declares it — an `external effects` line, a module-level external, or a
  catalog entry — instead of silently passing. Without a declaration it
  checks against `[Unknown]`, and a stale `effects` line no longer answers
  for an external anywhere: not for its callers, not for `graded effect`.
- Foreign code is now opaque on every channel a value carries its effects
  through: a closure returned by an `@external`, or a record field wired
  through one, reads `[Unknown]` instead of inheriting the Gleam fallback
  body's inferred effect. `graded infer` no longer writes a `returns` line
  for an `@external`, and a dependency's shipped `effects`/`returns` line for
  a function its source declares `@external` is refused. Specs that leaned on
  fallback-derived results will report new violations; wrap the producer in
  ordinary Gleam or annotate the field with a `type` line.
- graded now reads build targets. `gleam.toml`'s `target` (or
  `[tools.graded].targets`) decides which `@external` implementations are
  compiled: a Gleam fallback body that runs on a compiled target is charged
  to every caller and weighed against the function's own `check` line, a body
  no compiled target reaches is dead text and charged nothing, and a
  declaration covering only targets the build never compiles reads
  `[Unknown]` under a message that says why. `@target` narrows a single
  function the same way.
- A package that names no `target` now reads Gleam fallback bodies on Erlang
  — the compiler's own default — so stdlib functions with JavaScript
  externals (`list.append`, `dict.from_list`, ...) no longer resolve to
  `[Unknown]` in a default project.
- Violation messages now say why an effect is unresolved (``whose type could
  not be resolved``, ``an external with no declared effects``, ...) and where
  a resolved one came from (``(from gleam_stdlib's catalog entry)``).
- Violation messages describe call sites in prose — ``calls field `resolver`
  on `config` ``, ``calls a computed function value`` — instead of printing
  internal sentinels, and say "unresolved effects" only when the reported set
  carries `Unknown`.
- `graded check` flags `external effects` lines that resolve to nothing — a
  function or module no dependency, catalog entry, or project module can
  place — mirroring the existing `check` and `type` lints.
- The "passed as a value" warning now quotes the declaration callers are
  actually charged rather than a stale spec line, and stays silent when the
  whole effect set is `[Unknown]`.
- `graded effect` reads publicity and existence from your source: a private
  function, a private `@external`, or a spec line naming a function your
  source doesn't define now exits non-zero, and a module that fails to parse
  is reported as such instead of being answered from the spec.
- A directory inside a package's `src/` now narrows what is reported, not
  what is analysed, so a scoped `graded check` reports exactly what the
  whole-package run reports for those files. A scoped `infer` still writes
  the whole package's spec.
- Calls into girard resolve from the spec girard now ships in its hex
  tarball. graded requires girard 2.1.0 or later.
- An unknown command or option now prints a usage error and exits non-zero
  instead of being treated as a directory to check.

### Fixed

- A `check` line admitting `[Unknown]` no longer fails on an effect variable
  the caller has no way to bind; such a variable now reads as the
  `[Unknown]` it is on every channel.
- A call to a function-typed parameter no `check` line names now resolves to
  that parameter's effects instead of `[Unknown]`, agreeing with what
  `graded effect` answers for the same function.
- `graded check` no longer reports one violating call once per call site
  that reaches it, and violations print in source order.
- A spec file that exists but can't be read now errors with
  `Could not read: <path>` instead of being treated as absent.
- A dependency's shipped `external effects` declarations now resolve for
  consumers; previously such functions reported `[Unknown]`.
- A path dependency's committed spec now outranks the bundled catalog for
  the same function, as documented.
- A committed higher-order `effects` line now applies its own parameter
  bounds with its own term, instead of pairing the term with bounds
  re-derived from source.
- `graded infer` no longer writes an effect line that fails to parse back;
  an under-applied effect operator renders as `[Unknown]`.
- A record field wired to a function from the module doing the wiring now
  resolves to that function's effect instead of `[Unknown]`.
- A field a builder overlay does not replace now resolves through a
  traceable base instead of `[Unknown]`.
- A module resolving a field through a builder overlay now reports the same
  effect to its consumers as it does when checked directly.
- A record field wired to one of the producer's own functions now resolves
  in the module that defined it, never against a same-named function of the
  consumer's.
- A field call on a receiver graded can't trace to a construction no longer
  borrows the effect of an unrelated construction elsewhere in the package;
  it stays conservative instead of understating.
- A record field wired from a producer whose return type is a module-local
  alias to a function type now infers the producer's real effect instead of
  `[Unknown]`.
- A polymorphic producer wired into a field now binds the construction-site
  argument's effect instead of dropping it.
- A residual effect variable that collides with a returned closure's
  callback parameter now grounds to `[Unknown]` instead of being captured
  and silently dropped.
- README documentation links now point at the published hexdocs pages
  instead of 404-ing on the package page.
- `graded check`/`infer` pointed at a package root now scope to `src/`
  instead of reporting all checks passed while checking nothing.

## [0.11.0] - 2026-07-16

### Changed

- Modules using arithmetic in bit-array pattern segment sizes
  (`<<value:size(n * 8)>>`) now parse and infer instead of collapsing every
  function in them to `[Unknown]`, via glance 7.0.0 (through girard 2.0.0).

### Fixed

- A computed receiver whose helper returns one of its parameters — as a bare
  parameter, a receiver path (`config.options`), or a constructor rebuilt
  from parameter-rooted fields — now forwards field effects instead of
  collapsing to `[Unknown]`. Same-module and cross-module helpers both
  resolve; anything the provenance can't trace still widens.
- A helper returning a `case`/`if` forwards through every branch when all
  branches are parameter-rooted; a branch it can't trace still widens the
  whole receiver.
- A helper that rebuilds a record from a mix of parameters and literal
  defaults now forwards the parameter-rooted fields instead of collapsing
  the whole build, and field shorthand (`Options(resolver:)`) resolves to
  the parameter it puns.
- A labeled computed-receiver call now reorders its arguments into declared
  parameter order before substituting, forwarding exactly as a positional
  call does.
- A helper returning a parameter through direct tail recursion now resolves
  by a bounded fixpoint instead of widening.
- A path dependency inferred from source now propagates its return-value
  provenance to the consumer, so computed-receiver calls into it forward
  field effects like same-package modules do.
- Function-typed field effects now forward through more receiver argument
  shapes: a parameter passed directly, a field path rooted at a caller
  parameter, an inline constructor or factory call wired from a caller
  parameter, and a let-bound alias of any of these. A caller bound such as
  `config.options.resolver: [Stdout]` discharges the forwarded effect;
  left unbound it still collapses to `[Unknown]`.
- Calling a let-bound alias of a parameter (`let f = handler; f(x)`) now
  resolves through the parameter's bound, shadowing a same-named
  unqualified import.
- A recursive function reached through a higher-order call (`list.flat_map(
  children, walk)`) now resolves to its real effect instead of `[Unknown]`.
- graded now finds its bundled catalog relative to its own install
  directory instead of the working directory, and warns when none can be
  found instead of degrading silently.
- `infer` and `check` against an out-of-tree source directory now root the
  spec and cache at that project's own `gleam.toml`, not the passed
  directory.

## [0.10.1] - 2026-06-26

### Fixed

- A function-typed field on a dependency-defined type now resolves to its
  declared effect instead of `[Unknown]`: the dependency's source is read
  to type the receiver, so a `type dep/repo.Repo.find : [Storage]` line
  resolves at the call site.
- A dependency's `type` field annotations, and the catalog's, are now
  loaded into the knowledge base, so a consumer resolves field calls on
  dependency-defined records without re-declaring them.

## [0.10.0] - 2026-06-25

### Added

- Lustre 5 catalog entry (`lustre@5.0.0.graded`); 4.x projects keep
  `lustre@4.0.0.graded`.
- `graded check` warns on spec lines that match nothing: a `check` line
  naming no project function, or a `type` line resolving no callable field.
- Function-typed record fields on receivers with no traceable construction
  site now resolve polymorphically as field-effect variables, dischargeable
  by a field bound or a `type` line; left unbound they concretize to
  `[Unknown]`, never silently `[]`.

### Fixed

- A module-level `external effects <module>` declaration now governs a path
  dependency's inferred module with its full effect set, instead of being
  flattened to pure or shadowed by source inference.
- A module-level external now governs the consumer's own project modules
  too, at both `check` and `infer` time, instead of being shadowed by
  in-memory inference of the module's source.

## [0.9.4] - 2026-06-24

### Fixed

- A closure passed to a second-order parameter now keeps the callable
  bindings captured at its creation site, so a name bound there
  (`let suffix = string.append`) resolves precisely on re-analysis instead
  of `[Unknown]`.
- Expression-valued callees — an immediately invoked closure, an applied
  returned function, a `case`/`if` selecting the function being called —
  now propagate the callee's effect instead of being inferred pure; an
  opaque computed callee resolves to `[Unknown]` rather than `[]`.
- A parameter that shadows an unqualified import now resolves to the
  parameter, not the import.
- A let-bound closure called directly by name (`let helper = fn(x) { ... };
  helper(1)`) now resolves to its body's effect instead of `[Unknown]`.
- More higher-order closure patterns resolve precisely: callbacks with
  ordinary value parameters, callbacks that ignore a higher-order
  parameter, producers whose returned closure captures a first-order
  callback, and immediately invoked closures with several arguments.
- An immediate application of a returned function (`make(io.println)()`) no
  longer drops the producer's arguments, and an internal effect variable no
  call site can bind collapses to `[Unknown]` instead of leaking.

## [0.9.3] - 2026-06-23

### Fixed

- A same-module (unqualified) call into a bodyless `@external` now applies
  its `external effects` declaration, matching the cross-module path.
  Undeclared externals still resolve to `[Unknown]`.

## [0.9.2] - 2026-06-23

### Fixed

- Record update expressions (`Rec(..base, field: expr)`) now have their
  updated field values walked, so their effects are counted.
- Dependency, catalog, and path-dependency resolution now read from the
  checked project's own root instead of the process working directory.
- A higher-order function defined in a path dependency now discharges its
  callback parameter's effect at the call site instead of leaking the
  parameter's effect variable, reaching parity with `build/packages`
  dependencies.
- graded now compiles and runs on the JavaScript target.

## [0.9.1] - 2026-06-23

### Added

- Catalog entries for the pure value libraries `bigi`, `glearray`, `iv`,
  and `gleam_community_maths`.

### Fixed

- A higher-order callback passed with a Gleam label (`apply(with: parser)`)
  now binds to its parameter, matching positional arguments.

## [0.9.0] - 2026-06-22

### Added

- Field bounds: a `check` line can bound a function-typed field reached
  through a parameter (`check myapp.view(handler.on_click: [Dom]) :
  [Dom]`), taking priority over receiver-type resolution.
- A field bound whose path matches no field call in the body, and a
  parameter bound naming no declared parameter, now emit warnings.

### Fixed

- `gleam/time/calendar.utc_offset` is now `[]` instead of `[Time]`: it is
  a compile-time constant, not a clock read.
- A same-module named function passed to a first-order fn-typed parameter
  now resolves to its actual effect instead of `[Unknown]`.

## [0.8.1] - 2026-06-22

### Changed

- Dropped the `stdin` and `gleam_yielder` dependencies; `graded format
  --stdin` now reads standard input through a small built-in FFI. The
  `stdin` package capped `gleam_stdlib` below `1.0.0`, making graded
  uninstallable alongside packages requiring `gleam_stdlib >= 1.0.0`.

## [0.8.0] - 2026-06-21

### Added

- Catalog entries for 27 more of the most-used Gleam packages: glance,
  glexer, justin, snag, ranger, marceau, gleam_community_colour,
  gleam_community_ansi, glam, splitter, gleam_bitwise, gleam_javascript,
  and gleam_deque (pure); glisten, mist, wisp, pog, gleam_fetch,
  gleam_hackney, gleam_cowboy, gleam_elli, shellout, logging, argv,
  directories, birl, and youid (effectful). The catalog now covers all of
  the core `gleam-lang` runtime, data, and HTTP packages.
- New effect labels `Network`, `Database`, `Exec`, and `Random`.

### Fixed

- A function in both an installed dependency's spec file and the bundled
  catalog now takes its effects from the dependency's spec file.
- Effects inside `panic`/`todo`/`echo` messages and bit-string segments are
  now counted.
- `graded format` and `format --check` now error on an unparseable spec
  file instead of succeeding silently.
- A malformed `gleam.toml` is now reported as an error instead of being
  silently ignored.

## [0.7.0] - 2026-06-19

### Added

- Second-order (higher-kinded) effect variables: the effect representation
  is now an `EffectTerm` (a lambda calculus with union), so an operator
  parameter (`action: fn(fn() -> Nil) -> a`) infers a curried application
  over its callbacks and beta-reduces to concrete effects at each call
  site. Named refs, closures, `case`/`if` branches, and returned operators
  all lift; the `.graded` syntax gained operator applications and bounds
  (`fn(a, b) -> [a, b]`), with first-order lines unchanged. See
  [docs/SECOND_ORDER_EFFECTS.md](docs/SECOND_ORDER_EFFECTS.md).
- More value flow resolves instead of `[Unknown]`: blocks resolve to their
  tail expression; returned operators cross modules and packages via
  `returns` lines; record fields wired to an inline closure infer from the
  body; `check` auto-infers project modules missing from the spec (in
  memory, nothing written); operator-typed record fields are lifted and
  applied; and a producer returning or wrapping an operator parameter (a
  decorator) resolves.
- `Environment` effect and an envoy catalog entry for process env-var
  access.

### Fixed

- `@external` (FFI) functions are now `[Unknown]` by default — foreign code
  is opaque, and a Gleam fallback body only runs on the other compile
  target. Opt into a precise effect with `external effects` or the catalog.
- Field calls on a record built at several construction sites no longer
  leak operator bounds; the union of operators is applied to the call's
  arguments and distributes.
- `infer` no longer hangs on densely mutually-recursive modules: analysis
  is memoized per module and SCC-partitioned, with results unchanged.

### Notes

- Remaining residuals, all sound and collapsing to `[Unknown]`: a parameter
  selected through a branch, a field wired to a constructor parameter, a
  function reached through arbitrary computation, a `use`-tailed return,
  and external/FFI code. Annotate explicitly where needed.

## [0.6.0] - 2026-04-21

### Added

- Same-function value flow: calls through local `let` bindings now
  resolve — function-ref aliases (`let f = io.println; f("hi")`,
  transitively), and record construction (`let v = Validator(to_error:
  io.println); v.to_error("oops")`), labelled or positional. Shadowing and
  Gleam's block/closure scoping are respected.

### Notes

- Cross-function record construction remains opaque and still needs
  type-level annotations. Pattern destructuring and `use`-bound names are
  deliberately treated as opaque.

## [0.5.0] - 2026-04-13

### Added

- Effect polymorphism: effect variables let one signature propagate a
  callback's effects (`effects myapp.map_with_log(f: [e]) : [Stdout, e]`);
  `graded infer` produces them automatically for fn-typed parameters.
- Call-site substitution: at each call, effect variables bind to the
  concrete effects of the argument passed — labeled or positional, across
  modules and into dependencies.
- Dependency parameter positions are learned by parsing each dependency's
  source, so positional arguments to polymorphic dependency functions
  resolve without labels.
- Wildcard `[_]` documented as the top of the effect lattice — a declared
  budget of `[_]` permits any effects.

### Changed

- Violation messages now hint at a `check` bound or a concrete argument
  when the actual effects contain unresolved effect variables.

## [0.4.2] - 2026-04-12

### Fixed

- Added `gleam/dynamic/decode` to the `gleam_stdlib` catalog; decoder
  combinators are pure but resolved as `[Unknown]`.
- Cross-module type constructors (`types.NotFound(id)`) now resolve as
  pure, matching unqualified constructors; effects inside a constructor's
  arguments still propagate.

## [0.4.1] - 2026-04-11

### Fixed

- `graded infer` now reads the spec file's `external effects` and `type`
  declarations into the knowledge base before walking the import graph, so
  functions calling a module declared pure stop inferring `[Unknown]`.

## [0.4.0] - 2026-04-10

### Added

- `[tools.graded]` config table in `gleam.toml`, with `spec_file` and
  `cache_dir` fields.

### Changed

- Annotations moved out of `priv/graded/`: each package now has a single
  spec file at the project root (default `<package_name>.graded`) holding
  the public-API effects, `check` invariants, externals, and `type` lines,
  while per-module inferred effects live in `build/.graded/` as a
  regenerable cache.
- Spec-file names are now module-qualified (`myapp/router.handle_request`,
  `type myapp.Handler.on_click : [Dom]`); cache files keep bare names.
- Library authors must add their spec file to `included_files` in
  `gleam.toml` for consumers to see their effects.
- No automatic migration: move every line from `priv/graded/*.graded` into
  the root spec file, qualify the names, run `graded infer`, and delete
  the old directory.

## [0.3.0] - 2026-04-07

### Added

- Cross-module effect propagation: inferred effects from sibling project
  modules are used when analyzing other modules in the same project.

## [0.2.0] - 2026-04-07

### Added

- Catalog entries for `gleam_time` (`system_time`, `local_offset`,
  `utc_offset` are `[Time]`, the rest pure) and `houdini` (pure).
- Automatic effect inference for path dependencies declared in
  `gleam.toml`, two-pass so cross-dependency calls resolve, loading any
  existing `.graded` files for parameter bounds.

### Fixed

- Record constructors (`Ok`, `Error`, `Some`, custom types) are no longer
  inferred as `[Unknown]`; constructors are always pure.

## [0.1.0] - 2025-04-04

### Added

- Effect checker for Gleam via sidecar `.graded` annotation files.
- `graded check` command to enforce `check` annotations.
- `graded infer` command to infer and write `effects` annotations.
- `graded format` command with `--check` and `--stdin` modes.
- Higher-order effect tracking with parameter bounds.
- Field call effect tracking with type-aware resolution.
- External effect declarations for third-party functions.
- Wildcard effect `[_]` as the universal top element.
- Warnings for function references passed as values with known effects.
- Versioned catalog system resolved against `manifest.toml`.
- Catalog entries for `gleam_stdlib`, `gleam_erlang`, `gleam_otp`,
  `gleam_http`, `gleam_httpc`, `gleam_json`, `gleam_regexp`,
  `gleam_yielder`, `gleam_crypto`, `lustre`, `lustre_http`, `simplifile`,
  `filepath`, `tom`.

[0.24.0]: https://github.com/alvivi/graded/compare/v0.23.0...v0.24.0
[0.23.0]: https://github.com/alvivi/graded/compare/v0.22.0...v0.23.0
[0.22.0]: https://github.com/alvivi/graded/compare/v0.21.0...v0.22.0
[0.21.0]: https://github.com/alvivi/graded/compare/v0.20.0...v0.21.0
[0.20.0]: https://github.com/alvivi/graded/compare/v0.19.0...v0.20.0
[0.19.0]: https://github.com/alvivi/graded/compare/v0.18.0...v0.19.0
[0.18.0]: https://github.com/alvivi/graded/compare/v0.17.0...v0.18.0
[0.17.0]: https://github.com/alvivi/graded/compare/v0.16.0...v0.17.0
[0.16.0]: https://github.com/alvivi/graded/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/alvivi/graded/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/alvivi/graded/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/alvivi/graded/compare/v0.12.1...v0.13.0
[0.12.1]: https://github.com/alvivi/graded/compare/v0.12.0...v0.12.1
[0.12.0]: https://github.com/alvivi/graded/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/alvivi/graded/compare/v0.10.1...v0.11.0
[0.10.1]: https://github.com/alvivi/graded/compare/v0.10.0...v0.10.1
[0.10.0]: https://github.com/alvivi/graded/compare/v0.9.4...v0.10.0
[0.9.4]: https://github.com/alvivi/graded/compare/v0.9.3...v0.9.4
[0.9.3]: https://github.com/alvivi/graded/compare/v0.9.2...v0.9.3
[0.9.2]: https://github.com/alvivi/graded/compare/v0.9.1...v0.9.2
[0.9.1]: https://github.com/alvivi/graded/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/alvivi/graded/compare/v0.8.1...v0.9.0
[0.8.1]: https://github.com/alvivi/graded/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/alvivi/graded/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/alvivi/graded/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/alvivi/graded/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/alvivi/graded/compare/v0.4.2...v0.5.0
[0.4.2]: https://github.com/alvivi/graded/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/alvivi/graded/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/alvivi/graded/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/alvivi/graded/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/alvivi/graded/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/alvivi/graded/releases/tag/v0.1.0
