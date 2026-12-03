# Second-order effect variables

This is the design reference for graded's **higher-kinded (second-order) effect
variables** — effect *operators* of kind `Eff → Eff`, the step beyond the flat
`Eff` sets of first-order polymorphism.

[Goal](#goal) motivates them, [The core reframe](#the-core-reframe) gives the
representation (a small `EffectTerm` lambda calculus), and
[Resolution coverage](#resolution-coverage) summarises every program form graded
resolves through. The remaining sections cover the data model, reduction
semantics, surface syntax, and the property suite.

## Goal

Let graded express and resolve **higher-kinded effect variables** — effect
variables of kind `Eff → Eff` (effect *operators*), not just `Eff` (flat sets).
The motivating program that requires it:

```gleam
pub fn with_logger(action: fn(fn(String) -> Nil) -> a) -> a {
  action(fn(msg) { io.println(msg) })   // action applied to a [Stdout] callback
}
```

Target inferred signature, and its resolution at a concrete call site:

```
effects myapp.with_logger(action: fn(cb) -> [cb]) : [action([Stdout])]

// at  with_logger(run)  where  run : fn(cb) -> [Http, cb]
//   action := λcb. [Http, cb]
//   action([Stdout])  ──β──►  [Http, Stdout]
```

In `.graded` syntax an operator application's arguments are each a bracketed
effect term and are **curried** (order-significant): `action([Stdout])` is one
callback, `action([Stdout], [FileSystem])` is two. A single multi-label callback
is `action([Stdout, FileSystem])`. Operator bounds may take several parameters:
`fn(a, b) -> [a, b]`.

First-order effect polymorphism (a variable standing for a flat set, e.g.
`map(f: [e]) : [e]`) already works. What's new is that the quantified variable
can be *higher-kinded* — an effect operator that must be **applied** to an
argument effect and **beta-reduced**. That is the System F-ω story transplanted
from types to effects: `e :: Eff` vs `action :: Eff → Eff`.

## The core reframe

**`EffectSet` is the ground normal form of `EffectTerm`.** There are no longer
"first-order" and "second-order" annotations as two species — there is one
representation (`EffectTerm`), and `EffectSet` is simply what a fully-resolved
term normalizes to. `EffectSet` survives only at the **checking boundary**:
`is_subset` compares ground sets, and that is the one place a term must be
reduced first.

```gleam
// new module: src/graded/internal/effect_term.gleam
pub type EffectTerm {
  TLabels(Set(String))                  // ground labels ({} = pure).        kind Eff
  TTop                                  // wildcard [_], absorbing.          kind Eff
  TVar(String)                          // free effect variable e.           kind Eff
  TApp(fn: EffectTerm, arg: EffectTerm) // operator applied: action(Stdout). kind Eff
  TAbs(param: String, body: EffectTerm) // λcb. body — an effect operator.   kind Eff → Eff
  TUnion(List(EffectTerm))              // composition (set union).          kind Eff
}
```

Kinds stay **implicit in structure** — a `TAbs`-bound variable used under `TApp`
is `Eff → Eff`; a bare `TVar` is `Eff`. No kind field is stored. An explicit
kind-check pass that rejects ill-kinded input (`e(Stdout)` where `e` was
declared flat) is a later nicety, not core.

## Data model

`EffectSet` is the normal form, with `union` / `is_subset` / `empty` /
`from_labels` as its operations. The annotation types carry `EffectTerm`:

```gleam
pub type ParamBound {
  ParamBound(name: String, effects: EffectTerm)
}

pub type EffectAnnotation {
  EffectAnnotation(
    kind: AnnotationKind,
    function: String,
    params: List(ParamBound),   // first- and second-order entries, uniformly
    effects: EffectTerm,        // result; may contain applications
  )
}
```

`TypeFieldEffect` and `TypeFieldAnnotation` likewise carry `EffectTerm`, so
field calls compose with second-order resolution the same way resolved calls do.

## Where `EffectSet` still appears (the boundary)

| Concern                                            | Representation                       |
| -------------------------------------------------- | ------------------------------------ |
| `is_subset` / violation check                      | `EffectSet` — reduce term, then compare |
| Knowledge-base lookup result, after resolution     | `EffectSet`                          |
| `.graded` serialization of a fully-ground annotation | formats identically to today       |
| Annotation as parsed / stored / inferred (may be symbolic) | `EffectTerm`                 |

Two bridges in `effect_term.gleam`:

- `from_effect_set : EffectSet → EffectTerm` — `Wildcard → TTop`,
  `Specific → TLabels`, `Polymorphic(l, v) → TUnion([TLabels(l), ..v.map(TVar)])`.
- `to_effect_set : EffectTerm → EffectSet` — **normalize first**, then leftover
  free `TVar`s become `Polymorphic` variables and a residual **stuck `TApp`**
  collapses to `[Unknown]` (see "Stuck-term semantics").

## Reduction semantics (`normalize`)

- **Union laws:** `TUnion` flattens nested unions, drops empty `TLabels`, dedups
  labels, and `TTop` absorbs everything.
- **Beta:** `TApp(TAbs(p, body), arg) → body[p := arg]`, capture-avoiding.
- **Stuck:** `TApp(TVar f, arg)` with `f` unbound stays symbolic until a binding
  for `f` arrives at a call site.
- **Distribution:** `TApp(TUnion(members), arg)` becomes the union of each
  member applied to `arg` when every member is an abstraction, or when every
  member is variable-headed (a `TVar`, or a stuck application under one), so
  `(a ⊔ b)(x)` reads `a(x) ⊔ b(x)`. A union holding a label set, or mixing an
  abstraction with a variable-headed member, stays stuck as a whole.
- Substitution `subst : EffectTerm → Dict(String, EffectTerm) → EffectTerm`
  replaces the single-pass `types.substitute`; bindings may themselves be
  `TAbs` (an operator), which is what enables the nested case.

### Stuck-term semantics

When a call site cannot resolve an operator application (e.g.
`with_logger(mystery)` where `mystery`'s operator behavior is unknown), a stuck
`TApp` collapses to `[Unknown]` — exactly as unresolved field effects and free
variables already concretize today. This is **sound** (it never hides a
violation), predictable, and consistent with existing behavior. `check` always
applies this collapse before the subset test. `infer` writes a stuck
application only when its head is a variable (`[action([Stdout])]`); one under
any other head has no spelling and is written `[Unknown]`, the set it charges.

## Surface syntax (`annotation.gleam`)

The effect grammar gains two productions; existing lines are unaffected:

- **Operator bound:** `action: fn(cb) -> [cb]` → `ParamBound("action", TAbs("cb", …))`,
  and curried `fn(a, b) -> [a, b]` → `TAbs("a", TAbs("b", …))`.
- **Application in any effect position:** `[action([Stdout])]` →
  `TApp(TVar("action"), TLabels({Stdout}))`; arguments are bracketed effect terms
  and curried, so `[action([Stdout], [FileSystem])]` →
  `TApp(TApp(TVar("action"), TLabels({Stdout})), TLabels({FileSystem}))`;
  `[Http, action([Stdout])]` unions the application with the label.

**Invariant to protect:** a term with no `TAbs` / `TApp` and no higher-kinded
free variables must format to **byte-identical** text vs. today
(`format(from_effect_set(s)) == format_effect_set(s)`). This keeps every
existing `.graded` file and fixture stable; it is a dedicated test, not an
assumption.

## Resolution coverage

graded lifts a function value into an operator (or a flat effect) from many
program forms, and resolves the result wherever it is used.

**Operators are n-ary, by currying.** An operator parameter whose type takes
several functions (`fn(fn() -> _, fn() -> _) -> _`) threads *all* its callbacks as
a curried application `((action e1) e2)`, and an operator argument is lifted to a
curried operator `λp1. λp2. body` over the same callbacks in order. The unary
`TApp`/`TAbs` need no special case — `reduce` already walks spines.

**Binders follow parameter positions.** A function reference is lifted with one
binder per callback parameter, in declaration order, whether the parameter is
named or not: `fn pick(_a: fn() -> Nil, b: fn() -> Nil)` passed where both are
callbacks lifts to `λ_. λb. [b]`, so the first argument lands on the discarded
position and the second on `b`. A parameter with no name takes a binder only
where the use site supplies an argument at its position: where the operator's
type holds a type variable there (`action: fn(x, fn() -> Nil) -> Nil`), or a
record field wired to the function is called, `pick` lifts to `λb. [b]` and a
function discarding its only callback to its body. The binder is a fresh one
spelled `_` (`_0`, `_1`, … where that is taken), never a bound and never a
seeded variable; it reaches disk only inside a `where returns` operator
(`fn(_) -> []`). A discarded parameter counts only when its annotation is a
function type.

**Operator arguments are lifted from:**

- **Named function references** — cross-module via the knowledge base; same-module
  via the function's summary (siblings aren't in the KB during their own
  module's inference pass).
- **Inline closures** and **let-bound closures** (`let h = fn(cb) { … }`).
- **`case`/`if` branches over function-like options** — each branch is lifted, and
  the operators are **joined** by descending their `TAbs` spines in lockstep:
  `(f ⊔ g)(cb) = f(cb) ⊔ g(cb)`.
- **Functions returned from a call** (`let h = pick_handler()`). The producer's
  returned operator is read from its summary where the producer is defined — so
  its private callees are in scope — and **serialized into the spec** as the statement's
  `where returns` clause (`effects mod.fn : [] where returns : fn(cb) -> [cb]`).
  Loaded from project and dependency specs, it resolves across module *and
  package* boundaries during `check`, not only `infer`.

A returned value resolves whether it is **passed to an operator parameter**
(`with(h)`) or **applied directly** (`h(cb)`). A returned *first-order* function
carries a **latent effect** instead of an operator (`fn make() -> fn() -> Nil`,
serialized as `effects make : [] where returns : [Stdout]`), so
`let f = make(); f()` yields that effect.

**Further resolving cases:**

- A **block** resolves to its tail expression.
- A record **field wired to a closure** resolves from the closure body — including
  an **operator-typed field** whose closure calls its callback (`λnext. [next]`,
  applied at the field call).
- A record **field wired to a parameter** resolves through a **factory** — a
  function whose tail constructs the record from its parameters; `let v =
  make(io.println)` then binds the result's fields like a direct construction.
- `check` **auto-infers** project modules missing from the spec.
- A returned operator may be **polymorphic in the producer's parameters**: a
  producer that returns one of its operator parameters (`fn wrap(base) { base }`),
  or **wraps** it in a closure (a decorator,
  `fn traced(action) { fn(cb) { log(); action(cb) } }`), binds the parameter to the
  producer call's argument. A returned closure is lazy, so it is excluded from the
  producer's own direct call-effect (counted only when applied), keeping decorators
  precise.
- A producer that selects an operator parameter through a **branch**
  (`case … { _ -> a  _ -> b }`) resolves too — the union of operators beta-reduces
  by distributing application over the union.
- A `case` of functions **called** with arguments — in place
  (`case … { … }(x)`) or through a `let` (`let op = case … { … }` then `op(x)`) —
  is charged as the same `case` with the call written in every branch. A branch
  naming a parameter reads the parameter's bound, before a module function of
  the same name; a branch naming a function binds the arguments through its
  signature; only a closure branch binds every argument, and a let-bound
  closure's body is counted once, at the `let`.

**Residuals** collapse soundly to `[Unknown]`:

- a function value reached through *arbitrary computation* (would need
  whole-program control-flow analysis);
- a record receiver from an untraceable source (no provenance to a factory or
  construction);
- a `use`-tailed *returned operator*.

See [LIMITATIONS.md](./LIMITATIONS.md).

## Invariants

1. **Capture-avoidance** in `subst` — freshen bound names before substituting
   under a `TAbs`. Variables are param-named and controlled, so capture is rare
   but must be handled. Property-tested (see P-SUBST-3).
2. **Termination** — finite terms, no recursive *binding* within a function
   (call-graph recursion is already guarded by `visited`), so beta-reduction
   terminates. Backstop: a reduction **fuel** counter that bails to `[Unknown]`.
   Property-tested (see P-TERM-1).
3. **Round-trip byte-identity** for first-order lines (above) — dedicated test.
4. **Soundness of the stuck-term collapse** for `check` — centralized in
   `to_effect_set`, enforced in exactly one place. Property-tested (P-SOUND-1).

## Properties (qcheck)

The algebraic structure is verified with property-based testing using
**`qcheck`** (generators live in `test/generators.gleam`, using the
`use x <- qcheck.given(gen)` pattern). An `effect_term_gen()` drives the
properties below; each `P-*` tag is a test.

### Generators

- `effect_term_gen()` — recursive, depth-bounded (seed a size budget with
  `qcheck.bounded_int` and decrement through recursion), mixing all six
  constructors. Two flavours:
  - **arbitrary** terms (may contain free vars and stuck applications) — for
    normalization, union-law, and termination properties;
  - **closed / well-kinded** terms (operators only applied to `Eff`-kind
    arguments, all variables bound) — for beta and soundness properties.
- `binding_gen()` — `Dict(String, EffectTerm)` over a small variable pool,
  reusing the existing variable names (`e`, `e1`, `e2`, `a`) plus operator
  names, so substitution domains actually overlap term variables often enough
  to exercise the interesting paths.

### Union forms a bounded semilattice (ties to THEORY.md)

Effects are sets under union; `normalize` must respect the lattice laws.

- **P-LAT-1 commutativity** — `normalize(TUnion([a, b])) == normalize(TUnion([b, a]))`.
- **P-LAT-2 associativity** — `normalize(TUnion([a, TUnion([b, c])])) == normalize(TUnion([TUnion([a, b]), c]))`.
- **P-LAT-3 idempotence** — `normalize(TUnion([a, a])) == normalize(a)`.
- **P-LAT-4 identity** — pure (`TLabels(∅)`) is the unit: `normalize(TUnion([a, TLabels(∅)])) == normalize(a)`.
- **P-LAT-5 top is annihilator** — `normalize(TUnion([a, TTop])) == TTop`.

### Normalization is a well-behaved normal form

- **P-NORM-1 idempotence** — `normalize(normalize(t)) == normalize(t)`.
- **P-NORM-2 stability** — a term already in normal form is returned unchanged.
- **P-NORM-3 ground agreement** — for any `EffectSet s`,
  `to_effect_set(from_effect_set(s)) == s` (the bridge preserves ground sets).

### Serialization round-trips

- **P-SER-1 byte-identity (back-compat)** — for any `EffectSet s`,
  `format(from_effect_set(s)) == format_effect_set(s)`. Protects every existing
  `.graded` file.
- **P-SER-2 term round-trip** — `parse(format(t)) == normalize(t)` for terms in
  normal form (extends the existing annotation round-trip property to the new
  syntax).

### Substitution & beta-reduction (the second-order core)

- **P-SUBST-1 empty is identity** — `subst(t, dict.new()) == t`.
- **P-SUBST-2 closed terms are fixed** — substituting into a term with no free
  variables is identity.
- **P-SUBST-3 no capture / no invention** — `free_vars(subst(t, σ)) ⊆
  (free_vars(t) \ dom(σ)) ∪ ⋃ free_vars(σ(x))`. Directly catches variable
  capture under `TAbs`.
- **P-SUBST-4 redex elimination** — for a closed, well-kinded term, `normalize`
  leaves no `TApp(TAbs(...), _)` redex anywhere in the result.

### Soundness (the checker must never hide an effect)

- **P-SOUND-1 over-approximation** — concrete labels never disappear under
  resolution: `concrete_labels(normalize(t)) ⊆ concrete_labels(normalize(subst(t, σ)))`
  for any binding `σ`. Substitution and reduction can only *add* effects (or
  reveal `Unknown`), never silently drop one. This is the key safety invariant
  behind stuck → `[Unknown]`.
- **P-SOUND-2 subset reflexivity** — `is_subset(s, s)` for `s = to_effect_set(t)`.
- **P-SOUND-3 union upper bound** — `is_subset(to_effect_set(a), to_effect_set(TUnion([a, b])))`
  and symmetrically for `b` (monotonicity of union).

### Termination

- **P-TERM-1 fuel is never exhausted on finite terms** — for every generated
  term, `normalize` completes within the fuel bound. Acts as a fuzz test for the
  termination argument; any exhaustion is a bug to surface, not to swallow.
