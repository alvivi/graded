import glance.{type Expression, type Span, type Statement}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/set.{type Set}
import gleam/string

// Names
//
// Qualified function names and the lexical rule that classifies identifiers,
// shared by every stage of the pipeline.

// A fully qualified function name: module path + function name.
pub type QualifiedName {
  QualifiedName(module: String, function: String)
}

// A qualified name written the way a spec line and a diagnostic write it. The
// one place the dot is put in, so a name reads the same wherever it is printed
// or keyed. An unqualified name — a sentinel, a same-module local — is its
// function alone rather than a leading dot.
pub fn dotted_name(name: QualifiedName) -> String {
  case name.module {
    "" -> name.function
    module -> module <> "." <> name.function
  }
}

// Compilation targets
//
// The targets a Gleam package is analysed on. Two readings of them, because one
// of the two sources they come from is an assumption rather than a statement.

// Every target a Gleam package can be compiled for. The widest reading, which
// charges a declaration and its running fallback body alike rather than
// deciding either away.
pub fn every_target() -> Set(String) {
  set.from_list(["erlang", "javascript"])
}

// The target the Gleam compiler builds when nothing says otherwise.
pub fn default_target() -> Set(String) {
  set.from_list(["erlang"])
}

// Where the targets a package is analysed on came from.
//
// `gleam.toml`'s `target` field is optional, and a package that leaves it out is
// still compiled for whatever `--target` the build passes — a flag graded never
// sees. So the two readings below come apart for such a package, and a decision
// reads whichever one it cannot be wrong about.
pub type PackageTargets {
  // Targets `gleam.toml` names, in `target` or `[tools.graded].targets`, and
  // every target where there is no `gleam.toml` to name any. Both readings are
  // this set.
  NamedTargets(targets: Set(String))
  // No field names a target.
  DefaultedTargets
}

// Every target under both readings. What a package graded holds no `gleam.toml`
// for is analysed on: no field is absent there for the compiler's default to
// stand in for, so nothing is assumed and nothing is narrowed.
pub fn all_targets() -> PackageTargets {
  NamedTargets(every_target())
}

// The targets a build compiles: what the package names, or the compiler's
// default where it names none. Read by decisions that only ever *add* to a
// charge — whether a Gleam fallback body runs beside a declaration, which
// unioned it — so an assumption too narrow costs precision and nothing else.
pub fn build_targets(targets: PackageTargets) -> Set(String) {
  case targets {
    NamedTargets(targets:) -> targets
    DefaultedTargets -> default_target()
  }
}

// The targets whose definitions a body built on `targets` reads, where a name
// is defined once per target: the default target's where `targets` holds it,
// the target a package naming no target is built for, and `targets` otherwise.
pub fn preferred_targets(targets: Set(String)) -> Set(String) {
  use <- bool.guard(
    when: set.is_disjoint(targets, default_target()),
    return: targets,
  )
  default_target()
}

// The targets a declaration is read on: every target where the package names
// none. Read by decisions that can *drop* what a declaration states — a
// `@external` reclassified as ordinary Gleam, a spec line called stale, a
// foreign half left out of a charge — so an assumption never loses a declared
// effect the build performs.
pub fn declaration_targets(targets: PackageTargets) -> Set(String) {
  case targets {
    NamedTargets(targets:) -> targets
    DefaultedTargets -> every_target()
  }
}

// Whether a name's first character is an uppercase letter. This single
// lexical rule distinguishes effect labels from effect variables and record
// constructors from ordinary functions — the comparison against both cases
// excludes non-cased graphemes (digits, symbols) that compare equal to
// themselves under both `uppercase` and `lowercase`.
pub fn is_upper_initial(name: String) -> Bool {
  case string.first(name) {
    Ok(first) ->
      first == string.uppercase(first) && first != string.lowercase(first)
    Error(Nil) -> False
  }
}

// Types
//
// What a value's type is, as girard read it or a definition states it.

// A type as a definition's field states it, or as girard inferred it, with
// every name resolved.
pub type TypeExpr {
  // A nominal type: a prelude type (module `gleam`), a custom type or an
  // alias, by the module that defines it.
  NamedExpr(module: String, name: String, arguments: List(TypeExpr))
  FnExpr(parameters: List(TypeExpr), return: TypeExpr)
  TupleExpr(elements: List(TypeExpr))
  // One of the enclosing definition's generic parameters.
  ParamExpr(name: String)
  // A type variable girard left open, by its id in `namespace`.
  VarExpr(namespace: VarNamespace, id: Int)
  // A name nothing in reach places: no definition, no import, no prelude type.
  UnresolvedExpr
}

// Where a girard type variable's id is read. A variable a scheme quantifies
// is apart from every instance a reference makes of it.
pub type VarNamespace {
  InstanceVariable(reading: Reading)
  SchemeVariable(reading: Reading)
}

// One girard run's reading of one module. girard numbers type variables
// afresh per module and per run, so a variable's id means something only
// beside the reading that recorded it. Readings compare and merge within one
// analysis, which runs each module once per target: another analysis's run of
// that module on that target is an equal `Reading`. The `Reading("", "")` of
// a module girard never saw holds no typed entry.
pub type Reading {
  Reading(module: String, target: String)
}

// One constructor of a custom type as the definition built on `targets`
// states it: the type with its generic parameters and whether it is opaque,
// the constructor's position among the type's, and its fields.
pub type Constructor {
  Constructor(
    module: String,
    type_name: String,
    parameters: List(String),
    opaque_: Bool,
    targets: Set(String),
    index: Int,
    name: String,
    fields: List(ConstructorField),
  )
}

// One field of a constructor: its label, its type, and its shape where the
// declared type is a function.
pub type ConstructorField {
  ConstructorField(
    label: Option(String),
    type_: TypeExpr,
    callable: Option(CallableFieldSignature),
  )
}

// Every constructor a package can name, by `#(defining module, constructor)`,
// one per definition: a module may define a type once per target.
pub opaque type ConstructorRegistry {
  ConstructorRegistry(
    constructors: Dict(#(String, String), List(Constructor)),
    // The same constructors by `#(defining module, type)`.
    by_type: Dict(#(String, String), List(Constructor)),
  )
}

pub fn no_constructors() -> ConstructorRegistry {
  ConstructorRegistry(dict.new(), dict.new())
}

pub fn constructor_registry(
  constructors: List(Constructor),
) -> ConstructorRegistry {
  let index = fn(key) {
    list.fold(list.reverse(constructors), dict.new(), fn(acc, constructor) {
      dict.upsert(acc, key(constructor), fn(existing) {
        [constructor, ..option.unwrap(existing, [])]
      })
    })
  }
  ConstructorRegistry(
    index(fn(constructor: Constructor) {
      #(constructor.module, constructor.name)
    }),
    index(fn(constructor: Constructor) {
      #(constructor.module, constructor.type_name)
    }),
  )
}

// The constructors of both; `b`'s win where both name one.
pub fn merge_constructors(
  a: ConstructorRegistry,
  b: ConstructorRegistry,
) -> ConstructorRegistry {
  ConstructorRegistry(
    dict.merge(a.constructors, b.constructors),
    dict.merge(a.by_type, b.by_type),
  )
}

pub fn every_constructor(registry: ConstructorRegistry) -> List(Constructor) {
  list.flatten(dict.values(registry.constructors))
}

// The constructor `module` defines as `name`, as the definition a body built
// on `targets` reads states it.
pub fn constructor_on(
  registry: ConstructorRegistry,
  module: String,
  name: String,
  targets: Set(String),
) -> Result(Constructor, Nil) {
  dict.get(registry.constructors, #(module, name))
  |> result.unwrap([])
  |> built_on(targets)
  |> list.first
}

// The constructors of `module`'s type `type_name`, as the definition a body
// built on `targets` reads states them.
pub fn type_constructors_on(
  registry: ConstructorRegistry,
  module: String,
  type_name: String,
  targets: Set(String),
) -> List(Constructor) {
  dict.get(registry.by_type, #(module, type_name))
  |> result.unwrap([])
  |> built_on(targets)
}

// Those of `constructors` whose definition is built on the preferred targets
// of `targets`, else those built on any of them.
fn built_on(
  constructors: List(Constructor),
  targets: Set(String),
) -> List(Constructor) {
  let on = fn(on) {
    list.filter(constructors, fn(constructor) {
      !set.is_disjoint(constructor.targets, on)
    })
  }
  case on(preferred_targets(targets)) {
    [] -> on(targets)
    preferred -> preferred
  }
}

// Effect sets
//
// The ground effect representation — sets of string labels ordered by subset
// inclusion — and its lattice operations.

// The label every unresolvable path collapses to. Minted by
// `effect_term.unknown` and by the stuck-term collapse in
// `effect_term.to_effect_set`.
pub const unknown_label = "Unknown"

// An effect set: either a concrete set of named effects, the universal
// wildcard [_], or a polymorphic set with effect variables.
//
// Effect variables (lowercase identifiers like `e`, `e1`) represent
// "whatever effects the corresponding callback has". They are bound at
// call sites by argument-to-parameter matching and substituted away.
pub type EffectSet {
  // [_] — the universal set, top element of the effect lattice.
  // Declaring [_] means "any effects are permitted here".
  Wildcard
  // A concrete set of named effects, e.g. [Http, Stdout] or [].
  Specific(set: Set(String))
  // A polymorphic set mixing concrete labels with effect variables,
  // e.g. [e] or [Stdout, e]. Variables are resolved by substitution
  // at call sites.
  Polymorphic(labels: Set(String), variables: Set(String))
}

// True iff `actual` is a subset of `declared` in the effect lattice.
// Wildcard as declared always passes; Wildcard as actual against a
// finite declared set always fails. Polymorphic sets are conservatively
// handled: as `actual`, any unresolved variables fail the subset check
// (substitution should happen before comparison); as `declared`, an
// actual's variables must each be named by the declared set, so a
// declared variable accepts itself, not anything.
pub fn is_subset(actual: EffectSet, declared: EffectSet) -> Bool {
  case declared, actual {
    Wildcard, _ -> True
    _, Wildcard -> False
    Polymorphic(d_labels, _), Specific(a) -> set.is_subset(a, of: d_labels)
    Polymorphic(d_labels, d_vars), Polymorphic(a_labels, a_vars) ->
      set.is_subset(a_labels, of: d_labels) && set.is_subset(a_vars, of: d_vars)
    Specific(d), Specific(a) -> set.is_subset(a, of: d)
    // Polymorphic with unresolved variables cannot be verified against
    // a finite concrete set. Return False conservatively.
    Specific(_), Polymorphic(_, _) -> False
  }
}

// Union of two effect sets. Wildcard absorbs everything. Polymorphic
// sets merge labels and variables component-wise.
pub fn union(a: EffectSet, b: EffectSet) -> EffectSet {
  case a, b {
    Wildcard, _ -> Wildcard
    _, Wildcard -> Wildcard
    Specific(x), Specific(y) -> Specific(set.union(x, y))
    Polymorphic(l1, v1), Polymorphic(l2, v2) ->
      Polymorphic(set.union(l1, l2), set.union(v1, v2))
    Specific(x), Polymorphic(l, v) -> Polymorphic(set.union(x, l), v)
    Polymorphic(l, v), Specific(x) -> Polymorphic(set.union(l, x), v)
  }
}

// The empty (pure) effect set.
pub fn empty() -> EffectSet {
  Specific(set.new())
}

// Construct a Specific effect set from a list of label strings.
pub fn from_labels(labels: List(String)) -> EffectSet {
  Specific(set.from_list(labels))
}

// True iff this effect set contains unresolved effect variables.
pub fn has_variables(effect_set: EffectSet) -> Bool {
  case effect_set {
    Polymorphic(_, variables) -> !set.is_empty(variables)
    _ -> False
  }
}

// True iff this effect set carries the `Unknown` label — some part of it came
// from a path graded could not resolve. `Wildcard` is a declared permission
// rather than an unresolved effect, so it is False.
pub fn contains_unknown(effect_set: EffectSet) -> Bool {
  case effect_set {
    Wildcard -> False
    Specific(labels) -> set.contains(labels, unknown_label)
    Polymorphic(labels, _) -> set.contains(labels, unknown_label)
  }
}

// True iff this effect set is exactly `[Unknown]` and nothing else: the whole
// of it came from a path graded could not resolve, so it names no effect a
// reader could act on. Distinct from `contains_unknown`, which holds of a mixed
// `[Disk, Unknown]` — there the known half is a real effect.
pub fn is_wholly_unknown(effect_set: EffectSet) -> Bool {
  case effect_set {
    Wildcard | Polymorphic(_, _) -> False
    Specific(labels) -> labels == set.from_list([unknown_label])
  }
}

// Effect terms
//
// The lambda-calculus-with-union form of effects, whose ground normal form is
// an `EffectSet`; it carries the second-order polymorphism `EffectSet` can't.

// A richer effect representation: a small lambda-calculus-with-union over
// effects. `EffectSet` is its ground normal form — anything an `EffectSet`
// can express, a variable-free, application-free `EffectTerm` can too.
//
// Effect variables come in two kinds, kept implicit in structure:
//   - `Eff`       — a flat effect (a bare `TVar`, e.g. `e`)
//   - `Eff -> Eff` — an effect *operator* (a `TAbs`, used under `TApp`,
//                    e.g. a higher-order parameter `action`)
//
// This is what lets graded express *second-order* effect polymorphism: an
// effect variable that is itself parameterized by a callback. See
// docs/SECOND_ORDER_EFFECTS.md.
pub type EffectTerm {
  // Ground labels. `TLabels(∅)` is pure. Kind `Eff`.
  TLabels(labels: Set(String))
  // The wildcard `[_]`, absorbing under union. Kind `Eff`.
  TTop
  // A free effect variable. Kind `Eff` when bare.
  TVar(name: String)
  // Operator application: `operator` applied to `argument`, e.g.
  // `action(Stdout)`. Stuck (left symbolic) when `operator` is an unresolved
  // variable. Kind `Eff`.
  TApp(operator: EffectTerm, argument: EffectTerm)
  // An effect operator `λparam. body` — a higher-order parameter's latent
  // effect as a function of its callback. Kind `Eff -> Eff`.
  TAbs(param: String, body: EffectTerm)
  // Composition of effects (set union). Kind `Eff`.
  TUnion(terms: List(EffectTerm))
}

// Annotations
//
// Every annotation kind a .graded file can carry, their resolved forms in the
// knowledge base, and the line-preserving file structure they round-trip
// through.

// Distinguishes auto-inferred annotations from enforced invariants.
pub type AnnotationKind {
  // Auto-generated by `graded infer`. Not enforced.
  Effects
  // Hand-written invariant. Violations break the build.
  Check
}

// An effect bound on a function-typed parameter. The `effects` is an
// `EffectTerm`: a flat `Eff` term for a first-order callback (`f: [e]`), or
// an operator `TAbs` for a higher-order one (`action: fn(cb) -> [cb]`).
//
// `name` is the bare parameter name (`f`) for a parameter bound, or a
// `param.field` path (`handler.on_click`) for a *field bound* — a hand-written
// declaration of a record field's effect at the function boundary, the
// boundary-scoped counterpart to a field `assume` line. A field bound's path carries a
// dot; a parameter name never can, so the two forms don't collide.
pub type ParamBound {
  ParamBound(name: String, effects: EffectTerm)
}

// An effect annotation from a .graded sidecar file. `effects` is an
// `EffectTerm` — for the common first-order case a variable-free or flat-
// variable term equivalent to an `EffectSet`, but it may carry operator
// applications (`[action(Stdout)]`) for second-order signatures.
// `returns` carries the `where returns` clause: the operator the function hands
// back, scoped by this line's own bound list.
pub type EffectAnnotation {
  EffectAnnotation(
    kind: AnnotationKind,
    function: String,
    params: List(ParamBound),
    effects: EffectTerm,
    returns: Option(EffectTerm),
  )
}

// Effect annotation for a type's field (e.g. `assume myapp.Handler.on_click : [Dom]`).
//
// `module` is `Some(...)` when the annotation comes from a spec file (one
// file per package, qualified names like `myapp.Handler.on_click`) and
// `None` when it comes from a per-module cache file (bare names scoped to
// the file's module by location).
pub type FieldAnnotation {
  FieldAnnotation(
    module: Option(String),
    type_name: String,
    field: String,
    effects: EffectTerm,
  )
}

// Whether a type field's effect was hand-written on an `assume m.Type.field : [...]`
// line (`Declared`) or inferred from a construction site (`Inferred`). A field
// call on a parameter/opaque receiver consults only `Declared` lines — an
// inferred, nominal-type-keyed entry never resolves such a receiver, since it
// holds package-wide evidence keyed by type rather than proof for this receiver.
// Whether a type field's effect was written by hand or read off a construction
// site. `Declared` carries the source that holds the field `assume` line.
pub type TypeFieldOrigin {
  Declared(source: LookupOrigin)
  Inferred
}

// Why a call's effect could not be resolved. Recorded by the resolver that
// decided it, at the moment it decided — never reconstructed afterwards.
pub type UnknownReason {
  // A qualified call no knowledge-base source keys: no spec line, no external,
  // no dependency spec, no catalog entry. The module is on the violation's
  // `call`, so this carries no payload.
  NoKnownEffects
  // A same-module call to a bodyless `@external` function with no
  // `assume` declaration.
  UndeclaredExternal
  // A call to an `@external` whose declaration names only targets this build
  // does not compile, and which has no Gleam body to run in their place. Nothing
  // in reach implements the name, so what it declares is no part of the charge —
  // which is why the value channel reuses it for a declared return the same
  // reading puts out of reach.
  UnbuiltExternal
  // A field call whose receiver girard could not type and no syntactic
  // parameter annotation names.
  ReceiverTypeUnresolved
  // A field call on a receiver of a known type that no field `assume` line, check
  // bound, or wired value decides. The payload names the receiver type; the
  // module is "" for the syntactic fallback, which has none.
  FieldNotAnnotated(module: String, type_name: String)
  // A call through a receiver whose name shadows an imported module, for which
  // the type inference established neither reading — so the call is charged
  // neither the module's effects nor the field's. The payload names the
  // shadowed module, which is half of what the reader has to disambiguate, and
  // why the reading was not established.
  AmbiguousShadowedReceiver(module: String, reason: UndecidedReason)
  // A field call whose receiver's construction could not be traced or grounded.
  UntraceableReceiver
  // A field call whose receiver's construction was traced, but the wired
  // value's effect still carries `Unknown` after substitution with no origin
  // explaining it: a wired function no source resolves, an unrecognised wired
  // value, a bare local name whose polymorphic marker concretized unbound, or a
  // locally analysed value whose effect is partly unknown.
  UnresolvedFieldValue
  // A direct application of a returned operator whose producer could not be
  // resolved.
  UntraceableProducer
  // A call whose own effect resolved, and whose effect variable call-site
  // substitution then bound to `[Unknown]` — an argument this call site passed
  // that nothing resolves.
  UntraceableArgument
  // A call into a function whose summary did not settle within the rounds,
  // the terms or the work it is allowed, and so reads `[Unknown]`.
  WidenedSummary(why: Widening)
}

// Why a summary widened to `[Unknown]`.
pub type Widening {
  // Its recursive component did not settle within the round bound.
  RoundsExhausted
  // Its computation spent the work its top-level summary is allowed.
  WorkExhausted
  // Its recursive component's head grew past the term bound.
  TermsExhausted
}

// Where a resolved effect came from: which source wrote the winning
// knowledge-base entry, or — for a field call — which rule decided it.
pub type LookupOrigin {
  // A per-function declaring line in this project's spec: an
  // `assume` line, with or without a `where returns` clause.
  UserAssume
  // A committed `effects` line in this project's spec.
  CommittedSpec
  // In-memory inference over this project's source, this run.
  ProjectInferred
  // A dependency's shipped spec under `build/packages`.
  DependencySpec(package: String)
  // A path dependency's committed spec file. A declaration: its author wrote it.
  PathDependency(package: String)
  // Inference over a spec-less path dependency's source. Held apart from the
  // committed form because only one of the two is a declaration: inference over
  // an `@external`'s body describes something the foreign implementation needn't
  // match, so it must not answer for foreign code the way a written line does.
  PathDependencyInferred(package: String)
  // The bundled versioned catalog entry for a package.
  Catalog(package: String)
  // An `assume <module>` line answered for a name nothing else keys.
  // `source` is the file that declares it. Named apart from
  // `AssumeTarget.ModuleAssume`, which shares this module's namespace.
  ModuleAssumeOrigin(source: LookupOrigin)
  // A hand-written field `assume` line resolved a field call. `source` is the file that
  // declares it. Set only by the field path, never stored beside a function
  // entry.
  FieldAssumeOrigin(source: LookupOrigin)
}

// Which kind of statement wrote a knowledge-base entry, kept apart from which
// source or tier it came from: a dependency's spec holds lines of both written
// kinds, and only the statement says which. A written line answers with its own
// clauses or its kind's defaults; a generated line and this run's inference are
// summaries of a body analysed under the same rules.
pub type Lineage {
  // An `assume` line of any shape, a bundled catalog line, or the wildcard
  // line standing in for a refused one.
  DeclaredLine
  // An `effects` line an earlier `infer` wrote.
  GeneratedLine
  // This run's inference over source.
  CurrentInference
}

// Which of the knowledge base's two maps answered a function lookup. Reported
// by the lookup itself, so a caller that renders provenance can't drift out of
// step with the branch order that produced the term.
pub type EffectSource {
  // An entry keyed by the function itself, from any of the merged sources.
  // `origin` names the source that wrote it, `lineage` the kind of statement.
  FunctionEntry(origin: LookupOrigin, lineage: Lineage)
  // The function's module carries `assume <module> : [...]`. Reached
  // only when nothing keys the function itself, so a per-function `assume` or a
  // catalog line for it takes precedence; it carries no per-function bounds.
  ModuleAssumeEntry(origin: LookupOrigin)
}

// A type field's resolved effect in the knowledge base. `effects` is the field
// call's effect set. When the field was inferred from a constructor site that
// wired an effect-polymorphic function, `bounds` and `source` carry that
// function's parameter bounds and qualified name, so a field call can bind the
// effect variables to its arguments (the same substitution resolved calls do).
// Both are empty/`None` for hand-written annotations and concrete field values.
// `origin` marks a hand-written field `assume` line apart from a construction-inferred
// entry.
pub type TypeFieldEffect {
  TypeFieldEffect(
    effects: EffectTerm,
    bounds: List(ParamBound),
    source: Option(QualifiedName),
    origin: TypeFieldOrigin,
  )
}

// Whether the package under analysis exports a function. Recorded for every
// function its parsed modules define, because `graded effect` answers for the
// public API alone and so has to tell a private name from one this package
// never defined. Resolution weighs none of it: a caller charges a private
// function exactly as it charges a public one.
pub type Visibility {
  Exported
  Internal
}

// What a knowledge base records about one `@external` it has seen the source
// of: whether its Gleam fallback body is code that runs on some target the
// function is compiled for. It travels with the name because it decides an
// answer no other entry can supply — a running fallback adds a half to the
// declaration downstream, and where nothing walked that body the half is
// `[Unknown]`.
//
// The target sets that decided it ride along, because a caller that runs on
// only some of them needs the same question answered for *its* targets: a body
// running where this name's declaration is compiled reaches foreign code, and
// one running where it isn't reaches the Gleam fallback. Reading the summary
// bool alone charges a caller both halves wherever either can happen.
pub type ForeignFunction {
  ForeignFunction(
    runs_fallback_body: Bool,
    // What the function is built for, and what its `@external` attributes
    // declare an implementation for. The difference is where the fallback runs.
    compiled_targets: Set(String),
    declared_targets: Set(String),
  )
}

// Whether an external targets a whole module or a specific function.
pub type AssumeTarget {
  // `assume gleam/list : []` — the entire module is pure.
  ModuleAssume
  // `assume gleam/httpc.send : [Http]` — a specific function.
  FunctionAssume(name: String)
}

// A trusted declaration (`assume gleam/httpc.send : [Http]`).
//
// `effects` is `None` for a line that carries only a `where returns` clause: it
// claims nothing about the function's own effect, and the tiers below keep
// answering for it. No reader may default a `None` to the empty set — that
// turns "claims nothing" into "is pure".
//
// `params` is the line's bound list (`assume m/ffi.each(f: [f]) : [f]`),
// meaningful for a function target only — a module has no parameters and a
// field's callable shape is not per-parameter, so a bound list on either path
// is a parse error. The bounds are substitution scaffolding: a bound's name
// matches a call-site argument and scopes the line's `where returns` clause,
// and its payload's free variables are the substitution keys the argument's
// effects bind. Nothing checks a caller's argument against a ground budget —
// nothing ever verifies an assumption — so `(f: [Disk]) : []` is
// documentation, not a constraint.
//
// `effects` may apply a bound's variable, exactly as an `effects` line's term
// may (`assume m/ffi.with_tx(cb: [cb]) : [cb([Db])]`). It is never an operator:
// the parser grounds a root abstraction to `[Unknown]`.
//
// `returns` carries the `where returns` clause, meaningful for a function
// target; a clause on a module path is a lint.
pub type AssumeAnnotation {
  AssumeAnnotation(
    module: String,
    target: AssumeTarget,
    params: List(ParamBound),
    effects: Option(EffectTerm),
    returns: Option(EffectTerm),
    // What the line states about the function values its arguments carry and
    // its result holds. `no_contract` on every line read without the
    // latent-effect rules, and on every line that states none.
    contract: LatentContract,
  )
}

// Latent-effect contracts
//
// What a written `assume` line states about function values held in data: which
// arguments the call may run, which callback parameters receive an argument's
// nested values, and what the result carries. Each names the line's bound
// variables: a bound on a callback names its cost, a bound on any other
// parameter names what that argument carries.

pub type LatentContract {
  LatentContract(
    // `runs : [v, ...]`: the carried variables of the arguments the call may
    // run. Exhaustive where present; `None` where the line has no `runs`
    // clause, which leaves every argument that is not a callback free to run.
    runs: Option(List(String)),
    // One `relay : f(l, _)` clause per callback, in the order written.
    relays: List(Relay),
    // `carries : [term]`: what the result carries, over the line's bound
    // variables. `None` where the line does not say.
    carries: Option(EffectTerm),
  )
}

// What a line that states nothing about function values in data says.
pub const no_contract =
  LatentContract(runs: option.None, relays: [], carries: option.None)

// One `relay` clause: the callback's bound variable, and for each of the
// callback's parameters, in order, the carried variable whose nested values it
// receives, or `None` for an unmapped position (`_`).
pub type Relay {
  Relay(callback: String, positions: List(Option(String)))
}

// The suffix that names what a callback's result carries: `n.returns` is the
// carried latent of what callback `n` returns. Read in a `carries` clause only.
pub const returns_suffix = ".returns"

// What a bound's parameter is, once the function's signature and the types it
// names are read.
pub type BoundKind {
  // A function-typed parameter: its bound names the callback's cost.
  CallbackKind
  // A parameter whose type is provably not a function: its bound names what
  // the argument carries.
  NonCallbackKind
  // Neither is proven: an unresolved alias, a type variable, an unannotated
  // parameter, a missing signature or an unmatched name. Gets no promise: its
  // argument is charged as a callback and as one that may run.
  UnknownKind
}

// One `where` clause this version retained but does not read. `payload` is the
// text between the entry's delimiters, verbatim: parsing it is precisely what
// this version cannot do, so it stays a `String` and no reader may give it
// meaning.
pub type UnknownClause {
  UnknownClause(key: String, payload: String)
}

// A single line in an .graded file, preserving structure for round-trip rewrites.
//
// `unknown_clauses` holds the line's retained clauses in the order they were
// read, duplicate keys included. It rides on the line rather than on the
// semantic record so no resolver can reach it.
pub type GradedLine {
  AnnotationLine(
    annotation: EffectAnnotation,
    unknown_clauses: List(UnknownClause),
  )
  FieldAssumeLine(field: FieldAnnotation, unknown_clauses: List(UnknownClause))
  AssumeLine(assume: AssumeAnnotation, unknown_clauses: List(UnknownClause))
  // An `assume` line whose every clause is one this version does not know, so
  // it carries no semantics at all: it keys nothing and is retained for its
  // clauses alone. One variant for all three path shapes — function, module and
  // field — so what a line keys never depends on its path's casing.
  RetainedAssumeLine(path: String, unknown_clauses: List(UnknownClause))
  CommentLine(text: String)
  BlankLine
}

// A complete parsed .graded file, preserving line-level structure.
pub type GradedFile {
  GradedFile(lines: List(GradedLine))
}

// Call extraction
//
// Call sites and argument values collected from function bodies, plus the
// provenance summaries that let receivers, factory-built records, and
// returned functions resolve at call sites instead of degrading to
// `[Unknown]`.

// A resolved call site found in a function body.
pub type ResolvedCall {
  ResolvedCall(name: QualifiedName, span: Span)
}

// What kind of value is at a call-site argument position? Used for
// binding effect variables during call-site substitution.
pub type ArgumentValue {
  // A qualified function reference, e.g. `io.println` or `types.OutOfRange`.
  // Effects are looked up in the knowledge base.
  FunctionRef(name: QualifiedName)
  // A bare identifier: a parameter, or a name no binding covers. `scope` is what
  // the name referred to where it is written, so a reader answers it from the
  // binder it named there — a parameter's bound only for that very parameter, the
  // module's own functions only for a name no binding covered.
  LocalRef(name: String, scope: LocalScope)
  // A record constructor (uppercase-initial qualified or bare name).
  // Pure by Gleam's semantics.
  ConstructorRef
  // An inline closure `fn(params) { body }`. `params` are its parameter names
  // (`_` for discarded), `body` its statements. When passed to an operator
  // parameter, the checker analyses the body — treating the first parameter as
  // the callback — and lifts it to an effect operator so the application
  // beta-reduces (rather than collapsing to `[Unknown]`). `captures` are the
  // bindings the body names, each as it stood at the closure's creation site
  // (`let suffix = string.append`), so re-analysing the body resolves a captured
  // name to what it denoted there instead of `[Unknown]`.
  Closure(params: List(String), captures: List(Captured), body: List(Statement))
  // A value selected among several liftable options by a `case`/`if`
  // (`case c { True -> f  False -> g }`). When passed to an operator parameter,
  // each option is lifted and the results are joined (`(f ⊔ g)(cb) = f(cb) ⊔
  // g(cb)`), so the effect over-approximates every branch.
  //
  // What the predicate behind it tests is liftability, not the value's type:
  // `classify_case_options` admits a call result, a returned operator and an
  // unresolved local beside a function reference and a closure, because an
  // option it cannot lift widens to `[Unknown]`, which is sound for lifting. So
  // a `Choice` is not proof that the value is a function — a `case` over
  // record-returning calls is one — and a branch it cannot classify at all
  // makes the whole expression `OtherExpression` instead.
  Choice(options: List(ArgumentValue))
  // A function capture `f(a, _, c)`: a function of one parameter that calls
  // `target` with `arguments` and its own parameter at `hole` (under `label`
  // where the hole is labelled). Each application evaluates the fixed argument
  // expressions, `evaluated`, again, with `captures` the bindings those
  // expressions name, as they stood where the capture is written. The latent-effect rules read it; every
  // other reader takes it as `OtherExpression`.
  Capture(
    span: Span,
    target: ArgumentValue,
    hole: Int,
    label: Option(String),
    arguments: List(CallArgument),
    evaluated: List(Expression),
    captures: List(Captured),
  )
  // A value produced by *calling* a function that returns a function
  // (`let h = pick_handler()`). `callee` names the producer; a `""` module is
  // the same-module sentinel (resolved on-demand via the function map),
  // otherwise it's resolved from the producer's inferred returned-operator in
  // the knowledge base. `args` are the producer call's arguments, bound to the
  // producer's parameters when its returned operator is *polymorphic* in them
  // (a decorator, `fn traced(action) { fn(cb) { action(cb) } }`). Lets
  // `with_logger(pick_handler())` resolve instead of `[Unknown]`.
  ReturnedOperator(callee: QualifiedName, args: List(CallArgument))
  // A receiver path rooted at a bare identifier (`config.options` or
  // `config.a.b`). Carries the dotted path so a forwarded field-effect variable
  // can be re-keyed onto it when the root is one of the caller's parameters.
  // Treated as opaque (`[Unknown]`) everywhere except call-site field forwarding.
  //
  // `root` is what the path's first segment referred to where it is written.
  // `wired` is the value extraction traced the path to, where the root is a
  // let-bound construction or update whose field the path selects.
  ReceiverPath(path: String, root: LocalScope, wired: Option(ArgumentValue))
  // An inline constructor or factory call passed as an argument
  // (`inner(Options(resolver: resolver))` / `inner(make_options(resolver))`).
  // `fields` maps each constructor field label to the argument value wired into
  // it, so call-site field forwarding can re-key a callee field-effect variable
  // (`o.resolver`) onto the caller parameter the field is wired to. Opaque
  // (`[Unknown]`) everywhere except call-site field forwarding.
  //
  // `components` is every argument the construction was given, labelled or
  // not, each with its span; `coverage` says whether they are the whole value.
  // A factory view is whole only where the factory wires every field of the
  // record from its own parameters.
  Constructed(
    fields: Dict(String, ArgumentValue),
    components: List(Component),
    coverage: ValueCoverage,
  )
  // A call whose result is a record/value (not a returned function): the
  // receiver of a forwarding site, e.g. `inner(get_options(config))`. `callee`
  // names the function (with the `""` same-module sentinel); `args` are the
  // call's grounded arguments. Resolved at the call site against the callee's
  // `ReturnProvenance`; opaque provenance leaves it `[Unknown]`, exactly as
  // `OtherExpression` would.
  CallResult(callee: QualifiedName, args: List(CallArgument))
  // A record-update overlay: `base` with `fields` replaced (last-write-wins).
  // Built from a `Constructor(..base, label: value)` record update or a builder
  // call (`with_resolver(opts, http)`) whose body is one. Read field-selectively
  // — an updated field takes its replacement value, any other field falls
  // through to `base` — so the base need not be traceable to resolve an updated
  // field. Composes: chained builders nest `Updated`s.
  //
  // `components` is the base and every replacement, each with its span: what
  // the overlay can hold, whatever it replaced.
  Updated(
    base: ArgumentValue,
    fields: Dict(String, ArgumentValue),
    components: List(Component),
  )
  // A list or tuple literal: every element with its span. A list's spread
  // tail is one more element, holding whatever the tail list holds.
  Composite(elements: List(Component))
  // Anything else (a computed expression, literal, etc.). Effects come from
  // the enclosing walk; at the argument level we have no concrete function to
  // propagate.
  OtherExpression
}

// What a function's return value is built from, abstract over its parameters.
// `Passthrough` is the whole Nth parameter; `Path` is a receiver path rooted at
// the Nth parameter (`config.options` from parameter `config`); `Build` is a
// record rebuilt from parameter-rooted field provenances. `Opaque` is the Top
// element — the return can't be traced and any call to it yields `[Unknown]`.
pub type ReturnProvenance {
  Passthrough(position: Int)
  Path(position: Int, tail: String)
  Build(fields: Dict(String, FieldProvenance))
  // A union of branch provenances from a `case`/`if` return (`case c { True -> a
  // False -> b }`). Every branch is grounded against the same call arguments and
  // the results join, over-approximating the branch — mirroring how `Choice`
  // lifts function-valued branches. Any `Opaque` branch makes the whole join
  // `Opaque` (widen to Top), so a partially-traceable branch never under-reports.
  Join(branches: List(ReturnProvenance))
  Opaque
}

// A constructor field's provenance inside a `Build` summary: the whole Nth
// parameter, a path rooted at it, a concrete value wired at the construction
// site (a function reference, same-module function, closure, or nested
// construction/call — resolved per receiver, independent of the call's
// arguments), or untraceable. A field wired to anything else makes that field
// `FieldOpaque`.
pub type FieldProvenance {
  FieldParam(position: Int)
  FieldPath(position: Int, tail: String)
  FieldValue(value: ArgumentValue)
  FieldOpaque
}

// One argument at a call site. `position` respects pipes (the piped
// expression is implicitly position 0 and explicit arguments shift up).
// `label` is `Some(name)` for labeled arguments, `None` otherwise.
pub type CallArgument {
  CallArgument(
    position: Int,
    label: Option(String),
    value: ArgumentValue,
    // Where the argument expression is written: what girard keys its type by.
    span: Span,
  )
}

// One component of a composite value: its classification, and the span girard
// keys its type by.
pub type Component {
  Component(span: Span, value: ArgumentValue)
}

// Whether a value's components are all it holds.
pub type ValueCoverage {
  WholeValue
  // Some of what the value holds was written where this site cannot see it: a
  // field a factory fixes in its own body.
  PartialValue
}

// One construction of a custom type in a function body: which constructor was
// called, what each labelled field was wired to, and where. The constructor is
// resolved to its defining module through the import context — a construction
// whose constructor the context cannot place is not recorded at all, since a
// site that names no type can be attributed to no check.
//
// A record update records only the fields it writes: those replace what the
// base held, and every other field is the base's own construction's business.
pub type Construction {
  Construction(
    constructor: BuiltConstructor,
    fields: Dict(String, ArgumentValue),
    span: Span,
  )
}

// A local (unresolved) call — needs transitive analysis.
pub type LocalCall {
  LocalCall(function: String, span: Span, scope: LocalScope)
}

// What an unqualified name refers to where it is written, decided there and
// carried with the reference.
//
// The name alone does not say: a parameter or local named like a sibling
// function shadows it, a later binding of the same name shadows an earlier one,
// and a reader that matches by name where the reference is read attributes it to
// a binding the code never reaches.
pub type LocalScope {
  // A binding in scope where the name is written — a parameter, a `let`, a
  // pattern variable, or a value that reached the callee position through one.
  // `binder` is the offset where that binding is introduced: a function's start
  // for its parameters, a closure body's start for the closure's, a pattern
  // variable's own. Distinct bindings of one spelling have distinct binders, so
  // a table keyed by spelling answers only for the binder it was built for.
  LexicalBinding(binder: Int)
  // No binding covers the name, so the module's own definitions answer for it.
  ModuleDefinition
}

// A name a closure or capture body reads from the scope it was written in: the
// value a reference to it denoted there, and the offset of its binder.
pub type Captured {
  Captured(name: String, binder: Int, value: ArgumentValue)
}

// A field access call: object.label(args) where object is a local variable.
// `span` is the whole call's span (for diagnostics); `receiver_span` is the
// receiver variable's own span, used to look up its inferred type;
// `access_span` is the `object.label` access itself, the span girard keys its
// resolution of the site by.
// `provenance` records what extraction proved about the receiver, so the checker
// can resolve the call by concrete evidence (a wired field value), a live
// parameter root, or conservatively as `[Unknown]`.
pub type FieldCall {
  FieldCall(
    object: String,
    label: String,
    span: Span,
    receiver_span: Span,
    access_span: Span,
    provenance: FieldCallProvenance,
    // The module the receiver's name also imports, where the name shadows one
    // and extraction could not prove the binding's type lacks `label`. Which
    // of the two the compiler reads is decided by the type inference's own
    // resolution of the access, so the checker re-reads the call there. `None`
    // on every unshadowed field call, and on one whose receiver provably has
    // the field.
    shadowed_module: Option(String),
  )
}

// What extraction proved about a field call's receiver, driving the checker's
// resolution precedence:
//
// - `ProvenValue` — this receiver's construction directly wired the queried
//   field to `value` (a closure, call result, returned operator, or inline
//   construction). Resolved per receiver via the field-value resolver, beating
//   any annotation. `FunctionRef`/`LocalRef` field values never reach here —
//   extraction resolves them to a plain call at their construction site.
// - `ParameterRoot` — the receiver path is rooted at a live top-level parameter
//   of the enclosing function (env-verified through nested aliases). Stays
//   polymorphic: a receiver-keyed field variable that forwards up and grounds to
//   `[Unknown]` if unbound.
// - `ProvenReceiver` — the whole receiver is a traced value (a let-bound call
//   result or a record-update overlay) whose construction is known but whose
//   queried field's value is not extracted until check time. The checker grounds
//   the receiver (a call result through its callee's return provenance) and reads
//   the queried field from it, resolving per receiver — never the nominal index.
// - `Untraceable` — the receiver is a shadowed/computed/opaque value, or a field
//   inherited from an untraceable base. Resolved conservatively to `[Unknown]`.
pub type FieldCallProvenance {
  ProvenValue(value: ArgumentValue)
  ProvenReceiver(value: ArgumentValue)
  ParameterRoot(path: String)
  Untraceable
}

// One callable record field's shape, as a field `check` measures a
// construction site against. `arity` is how many parameters the field's
// `fn(..)` type takes — the number of binders both sides canonicalize to.
// `callbacks` pairs each fn-typed parameter's position with that parameter's
// own callback positions, which is how many effect binders the constant
// operator standing in for an unconstrained one is curried over.
//
// Read per constructor and per definition: variants of one type may give a
// label different types, and so may the definitions of one type per target.
pub type CallableFieldSignature {
  CallableFieldSignature(arity: Int, callbacks: List(#(Int, List(Int))))
}

// A *factory* function's signature. `fields` maps each constructor field the
// factory wires to one of its own parameters to that parameter's position; a
// call `make(io.println)` to `fn make(logger) { Validator(to_error: logger) }`
// binds the result's `to_error` field to argument 0, so a later `v.to_error(..)`
// resolves like a direct construction instead of `[Unknown]`. `param_labels`
// maps each factory parameter's Gleam label to its position, so a labeled call
// (`make(logger: io.println)`) routes to the same fields as the positional one.
pub type FactorySignature {
  FactorySignature(
    fields: Dict(String, Int),
    param_labels: Dict(String, Int),
    constructor: BuiltConstructor,
    // Whether the record a call builds holds the call's arguments and nothing
    // the factory fixes in its own body.
    coverage: ValueCoverage,
    // The signature read on each target alone where it differs from this one,
    // read on the targets the factory's own body is built on.
    on: Dict(String, FactorySignature),
  )
}

// The signature a call from a body built on `targets` reads: the one its
// preferred target reads alone in `on`, else `signature`.
pub fn signature_on(
  on: Dict(String, a),
  signature: a,
  targets: Set(String),
) -> a {
  case set.to_list(preferred_targets(targets)) {
    [target] -> dict.get(on, target) |> result.unwrap(signature)
    _ -> signature
  }
}

// The constructor a factory or update template builds: the module that defines
// it and the variant's own name. A factory call names no type, so the template
// carries what it builds rather than the call site inferring it — and it names
// the *variant*, because variants of one type may give a label different types
// and a site has to be measured against the one it builds.
//
// The type's own name is not readable where a template is built: an imported
// constructor's defining module is not parsed there. It is resolved from this
// pair package-wide, which selects exactly one variant and so exactly one type.
pub type BuiltConstructor {
  BuiltConstructor(module: String, variant: String)
}

// An *update builder*'s signature: its body is a record update of one of its
// parameters (`with_resolver(o, resolver) { Options(..o, resolver:) }`).
// `base_param` is the position of the parameter being updated (`o`); `fields`
// maps each updated field label to the parameter position wiring it (`resolver`
// -> 1). A call `with_resolver(base, http)` then builds an `Updated` overlay of
// the base argument with those fields replaced. `param_labels` maps each
// parameter's Gleam label to its position, for labeled calls. `fields` holds the
// fields wired to a parameter and `coverage` says whether that is all of them.
pub type UpdateSignature {
  UpdateSignature(
    base_param: Int,
    fields: Dict(String, Int),
    param_labels: Dict(String, Int),
    constructor: BuiltConstructor,
    coverage: UpdateCoverage,
    // As a factory's.
    on: Dict(String, UpdateSignature),
  )
}

// Whether an update builder writes every field it updates from a parameter.
//
// The two readers of a builder want different things from one. An overlay
// states what a call's result holds, so it is built only from a builder that
// routes every field it writes: a field written from a fixed or rebound value
// would fall through to the base and under-report. A field `check` weighs one
// named field, and a builder that routes *that* field routes the caller's
// argument into it however its siblings are written.
pub type UpdateCoverage {
  EveryFieldRouted
  SomeFieldsFixed
}

// A *returned operator applied directly*: `let h = pick_handler(); h(cb)`.
// `callee` names the producer (with the `""` same-module sentinel, as in
// `ReturnedOperator`) and `producer_args` are the producer call's arguments;
// together they resolve the operator the producer returns. The direct call's
// own arguments (`cb`) are recorded in `call_args` under `span.start`, so the
// resolved operator is applied to them. Lets a let-bound returned operator
// resolve when *applied directly*, not only when passed to an operator
// parameter.
pub type DirectOperatorCall {
  DirectOperatorCall(
    callee: QualifiedName,
    producer_args: List(CallArgument),
    span: Span,
    // The expression the call applies: the producer's call, the variable it
    // was bound to, or the `case` it is an option of.
    function: Span,
  )
}

// A let-bound closure *applied directly by name*: `let h = fn(x) { ... }; h(a,
// b)`, or the closure option of a let-bound `case` of functions called that way.
// `params`, `captures` and `body` are the closure's, the lifted operator source;
// the call's own arguments are recorded in `call_args` under `span.start` and
// applied (curried) over the operator's binders. Lets a let-bound closure that
// is called — not just passed to an operator parameter — resolve to its body
// effect rather than collapsing to `[Unknown]`.
pub type DirectClosureCall {
  DirectClosureCall(
    params: List(String),
    captures: List(Captured),
    body: List(Statement),
    span: Span,
  )
}

// An inline closure applied where it is written: a *pipe target* applied to the
// piped value (`x |> fn(f) { f() }`), an immediately-invoked closure, or the
// closure option of a `case` of functions called in place. `params`, `captures`
// and `body` are the closure's, the lifted operator source; the arguments are
// recorded in `call_args` under `span.start`, a piped value as argument 0.
// Without this the closure body's use of its arguments is dropped — an
// *understatement*, so resolving it is a soundness fix, not just precision.
pub type DirectPipeOp {
  DirectPipeOp(
    params: List(String),
    captures: List(Captured),
    body: List(Statement),
    span: Span,
  )
}

// Check results
//
// The violations and warnings the checker reports, and the per-file result
// that carries them.

// Where the running-Gleam-fallback half of a foreign name's charge stands.
// Generic over the term's representation: the half travels as an `EffectTerm`
// until a report grounds it to an `EffectSet`.
//
// A value rather than an `Option`, so a renderer cannot print union wording
// over a term the body is no part of: whether the half was charged is matched,
// not inferred.
pub type FallbackDisposition(term) {
  // No Gleam fallback body contributes to the charge.
  NoFallback
  // A running body's own effects, a component of the charged total.
  FallbackCharged(term: term)
}

// Rewrite the term a disposition carries, keeping the disposition itself:
// substitution and grounding transform the half without deciding anew whether
// it was charged.
pub fn map_fallback(
  fallback: FallbackDisposition(a),
  transform: fn(a) -> b,
) -> FallbackDisposition(b) {
  case fallback {
    NoFallback -> NoFallback
    FallbackCharged(term) -> FallbackCharged(transform(term))
  }
}

// One reachable effect contributor of a function body: the call site, its
// position, the ground effect set it contributes, and why the set stayed
// unresolved or which source answered.
//
// `reason` and `origin` are what the resolver recorded about this call: why its
// effect could not be resolved, and which knowledge-base source answered.
// Either may be absent — a call whose kind already states the whole story
// records no reason, and a term no source keyed carries no origin.
pub type CallExplanation {
  CallExplanation(
    call: QualifiedName,
    span: Span,
    actual: EffectSet,
    reason: Option(UnknownReason),
    origin: Option(LookupOrigin),
    // What a running Gleam fallback body contributed to `actual`, when the call
    // reaches an `@external` that has one. `origin` speaks for the
    // declaration only, so without this the union would be credited to a
    // declaration that never stated it — `[]` reported as the source of a
    // `[Disk]`.
    fallback: FallbackDisposition(EffectSet),
  )
}

// Where the package builds a value of a custom type: the enclosing function a
// diagnostic names it by, its span, and what it builds. The file is the
// report's own — a field `check` is package-wide, and its findings are grouped
// by the file they are reported against.
pub type ConstructionSite {
  ConstructionSite(
    function: String,
    span: Span,
    constructor: ConstructorIdentity,
  )
}

// The constructor a site builds, named down to the variant. Variants of one
// type may give a label different types, so the variant is what selects the
// callable signature a site is measured against.
pub type ConstructorIdentity {
  ConstructorIdentity(module: String, type_name: String, variant: String)
}

// Which step of the gate that derives a producer's returned operator failed.
// Only `ReturnIsNotAFunction` proves the author wrong; the other says the
// operator could not be derived, which is an analysis limit.
pub type ReturnedOperatorReason {
  // The function's return type is proven not to be a function.
  ReturnIsNotAFunction
  // What it returns does not resolve to a function graded can follow, or its
  // return type is neither written nor inferred.
  UnresolvedReturnTail
}

// Why a `check` could not be proved. Every one of these is a limit of the
// analysis rather than a defect in the checked code, so each renders as
// something graded could not prove and never as something the code violates.
pub type UnprovedCause {
  // The value wired into the checked field at this site is not traceable to a
  // function.
  UntracedFieldValue
  // The site wires the field from a parameter of `factory`, and no call of
  // that factory is visible in the package.
  UncalledFactory(factory: String)
  // The producer returns a function, but no operator could be derived from it.
  UnderivableReturnedOperator(reason: ReturnedOperatorReason)
  // The producer is foreign and no trusted `where returns` clause answers for
  // what it returns.
  UndeclaredForeignReturn
  // A target-dependent external whose Gleam fallback runs: the clause holds
  // only when it agrees with the trusted declaration *and* the fallback's own
  // returned operator is proved, and one of those two halves is missing.
  UnprovedForeignFallback
  // A `check` line carrying a component nothing verifies.
  UnsupportedCheckComponent(component: CheckComponent)
}

// The combined `check` shapes that parse and that nothing gives a meaning:
// a bound list or a `where returns` clause on a field path.
pub type CheckComponent {
  FieldBoundList
  FieldReturnsClause
}

// A single effect violation: an annotated function called something that
// exceeds its declared effect budget. The call is held as the explanation
// `why` prints for it, so a violation states what a contributor states and the
// two can't drift apart.
pub type Violation {
  Violation(function: String, declared: EffectSet, explanation: CallExplanation)
}

// A `check` finding that is not about one call exceeding a budget: an operator
// the declared clause does not contain, a construction site outside a field's
// budget, or an assertion graded could not prove. These ride the same reported
// channel as `Violation` — the run exits on that channel, and a `check` nothing
// proved must not pass — so a reader of one must report the other.
pub type CheckFinding {
  // A `where returns` clause declaring an operator that does not contain the
  // one the function actually returns.
  ReturnsClauseViolation(
    function: String,
    declared: EffectTerm,
    computed: EffectTerm,
  )
  // A `where returns` clause on a function whose annotated return type is not
  // a function: there is no operator for the clause to describe.
  NonCallableReturnViolation(function: String, declared: EffectTerm)
  // A construction site wiring a value into a checked field whose effects
  // exceed the field's declared budget.
  FieldSiteViolation(
    field_path: String,
    declared: EffectTerm,
    actual: EffectTerm,
    site: ConstructionSite,
  )
  // A field `check` whose declared operator takes a different number of
  // arguments than the field the site builds. One line has one arity, so a
  // heterogeneous type can disagree with it at one variant and not another.
  FieldArityViolation(
    field_path: String,
    declared: EffectTerm,
    arity: Int,
    site: ConstructionSite,
  )
  // Something a `check` line asserts that graded could not prove. `site` is
  // present when the finding belongs to one construction site.
  UnprovedCheck(
    subject: String,
    cause: UnprovedCause,
    site: Option(ConstructionSite),
  )
}

// A warning surfaced during checking.
pub type Warning {
  // A field bound (`check f(recv.field: [..])`) whose `recv.field` path matched
  // no field call in the function's body. Such a bound resolves nothing and is
  // silently dead, so it's flagged. `receiver_is_param` distinguishes the cause:
  // when the receiver is a parameter it can't be traced to a construction site,
  // so a missing field call is a genuine typo; when it isn't, the field call may
  // exist but have resolved through value provenance, shadowing the bound.
  UnmatchedFieldBoundWarning(
    function: String,
    field_path: String,
    receiver_is_param: Bool,
  )
  // A plain parameter bound (`check f(g: [..])`) whose name matches no declared
  // parameter of the function — a typo. Matched on parameter *existence*, not
  // call presence: a callback forwarded but never called directly is still a
  // real parameter and isn't flagged, since its bound stays load-bearing during
  // substitution.
  UnmatchedParamBoundWarning(function: String, param: String)
  // A bound on a parameter that is not a callback whose payload is not one
  // variable. Such a bound names what the argument carries, which one variable
  // does; a ground set or an operator names nothing.
  MeaninglessBoundWarning(function: String, param: String)
  // A `check` line whose qualified function name matches no function defined in
  // any project module — a missing module qualifier or a typo. The check then
  // never runs against any function and passes vacuously, so it's flagged.
  // A `check` whose subject is a field rather than a function is weighed by
  // the field pass, and reports through its own warnings.
  UnmatchedCheckWarning(function: String)
  // A `check` on a field path naming no field of any type this package can
  // see — a typo, or a missing module qualifier. The check weighs no
  // construction site at all.
  UnmatchedFieldCheckWarning(name: String)
  // A `check` on a field path naming a real field that no variant makes
  // callable. Only a callable field has a budget to weigh.
  NonCallableFieldCheckWarning(name: String)
  // A `check` on a callable field that nothing in this package constructs a
  // value of. The line holds, over no site, so it proves nothing.
  UnconstructedFieldCheckWarning(name: String)
  // A `check` on a field path carrying a component a field head gives no
  // meaning: a bound list, a `where returns` clause, or both. Nothing scopes a
  // bound list on a field head, and nothing keys an operator returned by
  // calling a field. `components` lists what was unsupported, in the order the
  // grammar writes them.
  UnsupportedFieldCheckWarning(name: String, components: List(CheckComponent))
  // An `effects` line whose path is not `module.function` — a field path
  // (`m.Handler.on_click`) or a bare module path. Only a function path keys
  // this tier, so the line resolves nothing and the next `infer`, which
  // rewrites the tier from source, drops it without a word. The `check`
  // counterpart is `UnmatchedFieldCheckWarning`. A *dangling* function path is
  // deliberately not this: a stale line regenerating is the tier's normal life,
  // while these two shapes are ones no run can ever key. `name` is the subject
  // as written.
  UnkeyedEffectsShapeWarning(name: String)
  // A field `assume` line whose module/type/field matches no field of a project custom
  // type — unqualified, mis-qualified, or a typo. The annotation then resolves
  // nothing and the field call silently degrades to `[Unknown]`, so it's
  // flagged. `name` is the annotation as written (`Opts.on_change` when
  // unqualified, `myapp/opts.Opts.on_change` when qualified).
  UnmatchedFieldAssumeWarning(name: String)
  // A per-function `assume <module>.<function>` line naming one of
  // this package's own ordinary Gleam functions — a body graded can see and
  // every caller runs. The syntax declares foreign code, so the line describes
  // nothing the body does not; it is ignored and the body is walked instead.
  // Scoped to modules the project index holds: declaring a *dependency*
  // function with a visible body is the line's documented use.
  StaleFunctionAssumeWarning(function: String)
  // A per-function `assume <module>.<function>` line whose name
  // resolves nowhere — no dependency, no catalog entry, no project module. The
  // declaration then covers nothing, so it is a typo rather than a budget.
  UnmatchedFunctionAssumeWarning(function: String)
  // A module-level `assume <module>` line whose module is neither an
  // installed dependency, a path dependency, nor a project module. Same
  // reasoning one tier up: the declaration governs no module at all.
  UnmatchedModuleAssumeWarning(module: String)
  // A `where returns` clause on an `assume <module>.<function>` line naming
  // one of this package's
  // own ordinary Gleam functions. The same rule as
  // `StaleFunctionAssumeWarning` one channel over: the body is visible, so
  // every caller resolves what it hands back for itself and the line declares
  // nothing. It is ignored and the body walked instead.
  StaleReturnsClauseWarning(function: String)
  // A `where returns` clause on an `assume <module>.<function>` line whose
  // name resolves nowhere
  // — no dependency, no catalog entry, no project module. The declaration then
  // covers nothing, so it is a typo rather than a signature.
  UnmatchedReturnsClauseWarning(function: String)
  // A `where returns` clause with a free variable naming no callback parameter
  // of the function it sits on. Nothing binds such a variable at a call site,
  // so the clause is dropped and the returned function resolves to `[Unknown]`.
  UnclosedReturnsClauseWarning(function: String, free_vars: List(String))
  // A `where returns` clause on an `assume` line with a variable the line's
  // own bound list does not scope. An assumption's clause answers to its own
  // line alone — no registry, no dotted-variable leniency — so nothing binds
  // such a variable and the loader drops the clause. A ground clause on a
  // boundless line is the empty-bounds instance of the closed case.
  UngroundReturnsClauseWarning(function: String, free_vars: List(String))
  // A bounded `assume` line whose declared effects term names a variable no
  // bound's payload binds. Substitution keys are the payloads' free variables,
  // so no call site can ever bind it and resolution stays conservative.
  // Scoped to lines with an explicit bound list: a boundless polymorphic
  // assume resolves through registry-synthesized bounds and is not a defect.
  UnboundAssumeTermVariableWarning(function: String, free_vars: List(String))
  // A bound whose payload names a *different* bound's parameter, on a line
  // whose effects term or `where returns` clause uses that variable. The two
  // binding channels then disagree: the term binds the variable through the
  // payload, the clause binds it by parameter name, so one spelled variable
  // can charge two different arguments. Each pair is the variable beside the
  // bound whose payload binds it.
  AliasedBoundVariableWarning(
    function: String,
    variables: List(#(String, String)),
  )
  // A `where returns` clause on a module path. The declaration is per-function
  // by nature — nothing keys a whole module's returned value — so the clause
  // resolves nothing at all.
  DotlessReturnsClauseWarning(name: String)
  // A `where` clause whose key this version does not know. The line parses and
  // the clause is retained verbatim through every rewrite, but nothing resolves
  // it. One warning per line carrying all of its unknown keys.
  UnknownClauseWarning(path: String, keys: List(String))
}

// Result of checking one file. `violations` and `findings` are two shapes of
// one reported channel: the run exits on both together, so a caller rendering
// one renders the other.
// The function a warning is about, where it is about one.
pub fn warning_function(warning: Warning) -> Result(String, Nil) {
  case warning {
    UnmatchedFieldBoundWarning(function:, ..)
    | UnmatchedParamBoundWarning(function:, ..)
    | MeaninglessBoundWarning(function:, ..)
    | UnmatchedCheckWarning(function:)
    | StaleFunctionAssumeWarning(function:)
    | UnmatchedFunctionAssumeWarning(function:)
    | StaleReturnsClauseWarning(function:)
    | UnmatchedReturnsClauseWarning(function:)
    | UnclosedReturnsClauseWarning(function:, ..)
    | UngroundReturnsClauseWarning(function:, ..)
    | UnboundAssumeTermVariableWarning(function:, ..)
    | AliasedBoundVariableWarning(function:, ..) -> Ok(function)
    UnmatchedFieldCheckWarning(..)
    | NonCallableFieldCheckWarning(..)
    | UnconstructedFieldCheckWarning(..)
    | UnsupportedFieldCheckWarning(..)
    | UnkeyedEffectsShapeWarning(..)
    | UnmatchedFieldAssumeWarning(..)
    | UnmatchedModuleAssumeWarning(..)
    | DotlessReturnsClauseWarning(..)
    | UnknownClauseWarning(..) -> Error(Nil)
  }
}

pub type CheckResult {
  CheckResult(
    file: String,
    violations: List(Violation),
    findings: List(CheckFinding),
    warnings: List(Warning),
  )
}

// The dual run
//
// Every `name.label(args)` is classified twice — once by graded's own path, the
// extractor's reading as the shadowed-receiver split may have moved it, and once
// by what girard resolved the reference to — and the pair is recorded here.
// girard decides nothing: the comparison exists so a disagreement is visible
// before its answer is ever charged.
//
// The comparison is on the *classification*, not the name. graded resolving a
// field to the value wired into it at a construction site names a different
// thing from girard's member, and both are right; graded reading the module
// where girard proved a field, or the reverse, is the real disagreement.

// What girard resolved a reference to. Three states and no fourth: every way
// typed evidence can be absent or beside the point reads `Undecided`, keeping
// the reason it got there by.
pub type TypedClassification {
  ProvedModuleCall(module: String, name: String)
  ProvedFieldCall(receiver: #(String, String), label: String)
  Undecided(reason: UndecidedReason)
}

// Why girard's answer decides nothing at a site.
pub type UndecidedReason {
  // The enclosing definition was left out of the build for the other target, so
  // nothing inside it was walked.
  DefinitionDropped
  // girard declined to type the enclosing definition, under this error bucket.
  FunctionSkipped(bucket: String)
  // girard walked the definition and recorded no reference at the span.
  NoResolutionAtSpan
  // girard fixed the receiver's type only after the access, so it typed the
  // field without ever naming the member.
  ReceiverTypeUnknown
  // A resolution that is not a call target: a local binding, a constructor, or
  // a module constant in callee position.
  NotACallTarget(kind: String)
  // A field of a type with no nominal identity, which nothing can be keyed by.
  ReceiverNotNominal
  // A target proved for a site the reader did not ask about: a module function
  // under another module or another name, or a field under another label. The
  // payload names what was resolved, so a reader sees which of the two the span
  // landed on.
  ResolutionMismatch(resolved: String)
  // Two readings of the module that build the enclosing definition resolve the
  // site differently; the payload names the target of the one read second.
  ReadOtherwiseOn(target: String)
}

// What graded finally made of the call — the extractor's verdict, with the
// shadowed-receiver split's answer folded in, since the split is the one
// checker-side decision on this path and so the classification compared is the
// one charged.
pub type GradedClassification {
  // The extractor settled it: the name is an import alias and no binding.
  SyntaxModule(module: String)
  // A field call the shadowed split moved to the module its receiver's name
  // shadows.
  TypeSelectedModule(module: String)
  // A field call the split left alone, carrying the module its name shadows
  // where it shadows one.
  Field(shadowed: Option(String))
  // A field call whose receiver's name shadows a module and whose site the type
  // inference established neither reading for, charged `[Unknown]` rather than
  // either one, with the reason it established none.
  UndecidedShadowed(shadowed: String, reason: UndecidedReason)
  // A field whose receiver's construction site already named the value wired
  // in, so the call was charged that value rather than the field.
  WiredValue(value: WiredValue)
}

// What the construction site wired into the field. Lifted one-to-one from the
// extraction verdict, so a site that drifts from one kind of value to another
// changes its row rather than passing under the same one.
pub type WiredValue {
  WiredFunction(name: QualifiedName)
  WiredLocal(name: String)
  WiredConstructor
}

// One ambiguous call, classified both ways. Lossless on purpose: `typed` is
// kept whether or not the two agree, since it names the member an agreeing row
// reaches, which neither `Field` nor `SyntaxModule` can say on its own. How the
// two stand to each other is read off the pair by `checker.relate` rather than
// stored beside it, so no row can state a standing its own halves deny.
pub type ClassificationCheck {
  ClassificationCheck(
    module: String,
    function: String,
    object: String,
    label: String,
    // The whole `name.label` access — the span girard keys its resolution by.
    span: Span,
    graded: GradedClassification,
    typed: TypedClassification,
  )
}

// How the two classifications stand to each other: a comparison wherever girard
// named a target, and the reason it named none wherever it did not. The reason
// is restated here rather than left in `typed` alone, so a caller routing rows
// by relation reads it off the one value it already matched on.
pub type Relation {
  Compared(comparison: Comparison)
  NoTypedEvidence(reason: UndecidedReason)
}

// How graded's answer stands to a target girard proved. Reachable only where
// there is a target to stand against, which is why it is a type of its own: a
// row with no typed evidence has no comparison, rather than one more variant
// every reader of a comparison has to answer for.
pub type Comparison {
  Agree
  // The two name different things without contradicting each other: graded
  // named the value wired into the field at its construction site, and girard
  // named the member the access reaches. Keyed on the `WiredValue`
  // classification and nothing else — a wired value under a girard `ModuleFn`
  // is the undercharge shape and stays a disagreement.
  CompatibleWiredValue
  Disagree
}
