import glance.{
  type Clause, type Expression, type Field, type Module, type Statement,
}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import graded/internal/types.{
  type ArgumentValue, type CallArgument, type DirectClosureCall,
  type DirectOperatorCall, type DirectPipeOp, type FactorySignature,
  type FieldCall, type LocalCall, type QualifiedName, type ResolvedCall,
  type UpdateSignature, CallArgument, Constructed, ConstructorRef,
  DirectClosureCall, DirectPipeOp, FactorySignature, FieldCall, FunctionRef,
  LocalCall, LocalRef, OtherExpression, ParameterRoot, ProvenValue,
  QualifiedName, ResolvedCall, Untraceable, UpdateSignature,
}

// Lexical bindings
//
// The environment threaded through a function-body walk: each in-scope name
// mapped to what its value is statically known to be.

// Classification of a `let`-bound name inside a function body so that
// later calls through the name can be resolved. `BoundOpaque` covers
// everything we can't statically track (closures, computed values,
// destructuring) and is also written on shadowing to erase stale
// bindings.
type LocalBinding {
  BoundFunctionRef(name: QualifiedName)
  // A let-bound record value and the fields a construction wired into it, with
  // whether that wiring is the type's whole field set; every argument the
  // construction was given, with whether those are the whole value.
  BoundConstructor(
    fields: Dict(String, ArgumentValue),
    coverage: FieldCoverage,
    components: List(types.Component),
    value_coverage: types.ValueCoverage,
  )
  // A let-bound alias of a receiver path or a forwarded parameter (`let options
  // = config.options`, `let forwarded = options`). `path` is the dotted path the
  // alias stands for (single-segment for a bare parameter), so a later use as a
  // receiver argument re-keys a callee field-effect variable onto it — exactly
  // as the un-aliased path would. Opaque (`[Unknown]`) everywhere except
  // call-site field forwarding. `root` is the binder of the parameter the path
  // starts at.
  BoundReceiverPath(path: String, root: Int)
  // A closure's own parameter, bound while walking the closure body. A call
  // to it is a callback invocation whose effect is accounted where the
  // closure is applied (operator lifting), so it contributes nothing to the
  // enclosing function's direct effect — rather than surfacing as `[Unknown]`.
  BoundParam
  // A top-level function parameter, seeded before walking the body. A call to
  // it is a *local* call resolved via the function's own param bounds (fn-typed
  // params) or transitive analysis — never an unqualified import that happens to
  // share the name. Distinct from `BoundParam`, whose effect is deferred to the
  // operator-lifting site.
  BoundLocal
  // A let-bound inline closure (`let h = fn(cb) { ... }`). Keeping its
  // parameters and body lets a later use of `h` as an operator argument be
  // lifted to an effect operator, just like an inline closure passed directly,
  // rather than collapsing to `[Unknown]`. `captures` are the callable bindings
  // visible where the closure was written, carried so re-analysis resolves them.
  BoundClosure(
    params: List(String),
    captures: List(types.Captured),
    body: List(glance.Statement),
  )
  // A let-bound `case`/`if` over function-like options (`let h = case c { … }`).
  // A later use of `h` as an operator argument lifts and joins the options; a
  // later call of `h` makes `calls`, one per option, read where the `case` sits.
  BoundChoice(options: List(ArgumentValue), calls: List(OptionCall))
  // A let-bound result of calling a function that returns a function
  // (`let h = pick_handler(args)`). A later use of `h` as an operator argument
  // resolves the producer's returned operator, binding `args` to its params.
  BoundReturnedOperator(callee: QualifiedName, args: List(CallArgument))
  // A let-bound record-update overlay (`let o = with_resolver(base, http)` or
  // `let o = Options(..base, resolver:)`). A later field call reads it
  // field-selectively; a later use as a receiver argument forwards through it.
  BoundUpdated(
    base: ArgumentValue,
    fields: Dict(String, ArgumentValue),
    components: List(types.Component),
  )
  // A let-bound list or tuple literal, every element with its span.
  BoundComposite(elements: List(types.Component))
  BoundOpaque
}

// How a call through one option of a `case` of functions reads: the call the
// same option makes with the call written in its branch. Read in the scope of
// the `case` expression, so a let-bound choice keeps meaning what its options
// named there, whatever is bound between the `let` and the call.
type OptionCall {
  // A caller parameter, or a name no binding covers — a function of the
  // module — called as a local call.
  LocalOption(name: String, scope: types.LocalScope)
  // A qualified or imported function.
  FunctionOption(name: QualifiedName)
  // What a producer call returns (`True -> make()`).
  ProducerOption(callee: QualifiedName, args: List(CallArgument))
  // An inline closure, whose every parameter binds an argument.
  ClosureOption(
    params: List(String),
    captures: List(types.Captured),
    body: List(glance.Statement),
  )
  // A closure's own parameter, charged where its closure is applied, or a
  // record constructor, which is pure: the call charges nothing here.
  SilentOption
  // A value no call path reads.
  UnknownOption
}

// Whether a `BoundConstructor`'s `fields` is the whole field set of the type
// the receiver holds, which is what decides how a *missing* label reads. A
// direct construction whose every argument reached a declared label wires every
// field the type has, since Gleam requires them all be supplied — so a label
// absent from it is a label the type does not have. Anything else — a factory
// call, which routes only what the factory wires from its own parameters, a
// positional construction of a type whose labels are not in reach, or a value
// round-tripped through `Constructed` — traced a subset, so an absent label
// means untraced, not absent.
type FieldCoverage {
  CompleteConstruction
  PartialConstruction
}

// The lexical environment threaded through a body walk: what each in-scope
// name is bound to, and the offset of the binder that bound it.
type Env {
  Env(bindings: Dict(String, LocalBinding), binders: Dict(String, Int))
}

fn env_new() -> Env {
  Env(bindings: dict.new(), binders: dict.new())
}

// Bind `name` to `binding`, introduced by the binder at offset `binder`.
fn env_bind(env: Env, name: String, binder: Int, binding: LocalBinding) -> Env {
  Env(
    bindings: dict.insert(env.bindings, name, binding),
    binders: dict.insert(env.binders, name, binder),
  )
}

// The offset of the binder `name` is bound by, `Error(Nil)` where no binding
// covers it.
fn env_binder(env: Env, name: String) -> Result(Int, Nil) {
  dict.get(env.binders, name)
}

// What `name` is bound to, `Error(Nil)` where the env does not hold it — which
// is a different answer from a name it holds opaquely.
fn env_get(env: Env, name: String) -> Result(LocalBinding, Nil) {
  dict.get(env.bindings, name)
}

// Whether the env holds `name` at all.
fn env_has(env: Env, name: String) -> Bool {
  dict.has_key(env.bindings, name)
}

// Import context and module indexes
//
// Per-module lookup tables precomputed before any body walk — import aliases,
// the constructor registry, factory signatures — that call resolution and
// classification consult.

// Import context built from a module's import list.
pub type ImportContext {
  ImportContext(
    // The path of the module being analysed (e.g. `myapp/router`), so a
    // same-module bare call can be qualified back into a knowledge-base key.
    // Empty when unknown (synthetic test modules); the empty path matches no
    // entry, so resolution falls back exactly as before.
    module_path: String,
    aliases: Dict(String, String),
    unqualified: Dict(String, QualifiedName),
    // Types imported unqualified (`import dep/model.{type Runner}`), by the name
    // they are written under here -> the module that defines them. A parameter
    // annotated with one names no module at its use site, and the module is what
    // a field `assume` for that type is keyed by.
    unqualified_types: Dict(String, QualifiedName),
    // Every constructor the package can name, this module's own among them. A
    // record is constructed positionally as readily across a module boundary
    // as inside one, and without its labels an unlabelled argument routes to
    // no field at all.
    constructors: types.ConstructorRegistry,
    // The targets the body being read is built on: a constructor reads as the
    // definition built there states it. `imports_on` narrows them.
    targets: Set(String),
    // Same-module factory functions (bare name -> signature) and other modules'
    // factories (keyed by `#(defining module, function)`), so a let-bound
    // factory call resolves the result's fields like a direct construction.
    factories: Dict(String, FactorySignature),
    cross_factories: Dict(#(String, String), FactorySignature),
    // The module's own top-level function names. Lets return-provenance folding
    // tell a same-module function wired into a constructor field (a traceable
    // `FieldValue`) apart from an opaque local of the same shape.
    functions: Set(String),
    // Where the module's own top-level functions start: the binders of the
    // parameters a field path may be rooted at, which only a function's callers
    // bind.
    function_sites: Set(Int),
    // Same-module update builders (bare name -> signature) and other modules'
    // builders (keyed by `#(defining module, function)`), so a call to one
    // (`with_resolver(base, http)`) builds an `Updated` overlay of its base.
    updates: Dict(String, UpdateSignature),
    cross_updates: Dict(#(String, String), UpdateSignature),
    // The targets the package under analysis is compiled for, and whether it
    // named them. Carried whole so every reader inside one walk both classifies
    // a definition as foreign or native the same way — a function foreign to one
    // channel and ordinary Gleam to another is the disagreement this whole
    // boundary exists to prevent — and reads the same targets for a question
    // only one of the two readings answers. Every target until a caller narrows
    // it.
    package_targets: types.PackageTargets,
    // Every binding of a name the module's imports bind once per target, each
    // beside the targets its import is built on. `imports_on` chooses among
    // them for the targets a body is read on.
    gated: List(GatedBinding),
  )
}

// One binding of a name a module's imports bind once per target.
pub type GatedBinding {
  GatedModule(name: String, path: String, targets: Set(String))
  GatedValue(name: String, item: QualifiedName, targets: Set(String))
  GatedType(name: String, item: QualifiedName, targets: Set(String))
}

// Record which targets the package under analysis is compiled for.
pub fn with_package_targets(
  context: ImportContext,
  package_targets: types.PackageTargets,
) -> ImportContext {
  ImportContext(..context, package_targets:)
}

// Record which module the context describes, so same-module bare calls qualify.
pub fn with_module_path(
  context: ImportContext,
  module_path: String,
) -> ImportContext {
  ImportContext(..context, module_path:)
}

// Attach a module's own factory signatures (bare-keyed) to its context.
pub fn with_factories(
  context: ImportContext,
  factories: Dict(String, FactorySignature),
) -> ImportContext {
  ImportContext(..context, factories:)
}

// Record the constructors the package can name, so a positional construction
// of one routes its arguments to the right fields.
pub fn with_constructors(
  context: ImportContext,
  constructors: types.ConstructorRegistry,
) -> ImportContext {
  ImportContext(..context, constructors:)
}

// Attach the package-wide `#(defining module, function) -> factory signature`
// map, so a let-bound *cross-module* factory call resolves its result's fields.
pub fn with_cross_factories(
  context: ImportContext,
  cross_factories: Dict(#(String, String), FactorySignature),
) -> ImportContext {
  ImportContext(..context, cross_factories:)
}

// Attach a module's own update-builder signatures (bare-keyed) to its context.
pub fn with_updates(
  context: ImportContext,
  updates: Dict(String, UpdateSignature),
) -> ImportContext {
  ImportContext(..context, updates:)
}

// Attach the package-wide `#(defining module, function) -> update signature`
// map, so a cross-module builder call composes an overlay of its base.
pub fn with_cross_updates(
  context: ImportContext,
  cross_updates: Dict(#(String, String), UpdateSignature),
) -> ImportContext {
  ImportContext(..context, cross_updates:)
}

// Every module path the file imports, whatever name each import binds here —
// the nodes an import graph draws its edges to. Read off the imports rather
// than off `aliases`, which holds only the imports that bind a module name: a
// discarded alias (`import app/b.{helper} as _b`) binds none and still keys
// every unqualified item it brings in, so the importer has to be inferred
// after `app/b` all the same.
pub fn imported_modules(module: Module) -> Set(String) {
  list.fold(module.imports, set.new(), fn(acc, definition) {
    set.insert(acc, definition.definition.module)
  })
}

// Build import context from a parsed module's imports, read on every target.
pub fn build_import_context(module: Module) -> ImportContext {
  build_import_context_on(module, types.every_target())
}

// `context` read for a body built on `targets`: each name its module's
// imports bind once per target bound by the import built on its preferred
// targets, and each constructor read as the definition built there states it.
// Empty `targets` leave `context` as it is.
pub fn imports_on(
  context: ImportContext,
  targets: Set(String),
) -> ImportContext {
  use <- bool.guard(when: set.is_empty(targets), return: context)
  let context = ImportContext(..context, targets:)
  use <- bool.guard(when: context.gated == [], return: context)
  let preferred = types.preferred_targets(targets)
  list.fold(context.gated, context, fn(context, binding) {
    use <- bool.guard(
      when: set.is_empty(set.intersection(binding.targets, preferred)),
      return: context,
    )
    case binding {
      GatedModule(name:, path:, ..) ->
        ImportContext(
          ..context,
          aliases: dict.insert(context.aliases, name, path),
        )
      GatedValue(name:, item:, ..) ->
        ImportContext(
          ..context,
          unqualified: dict.insert(context.unqualified, name, item),
        )
      GatedType(name:, item:, ..) ->
        ImportContext(
          ..context,
          unqualified_types: dict.insert(context.unqualified_types, name, item),
        )
    }
  })
}

// `build_import_context` for a module read on `targets`: a name its imports
// bind once per target is bound as `imports_on` binds it for `targets`, and a
// constructor reads as the definition built there states it.
pub fn build_import_context_on(
  module: Module,
  targets: Set(String),
) -> ImportContext {
  let twice = names_bound_twice(module.imports)
  let item = fn(import_: glance.Import, unqualified: glance.UnqualifiedImport) {
    #(
      option.unwrap(unqualified.alias, unqualified.name),
      QualifiedName(module: import_.module, function: unqualified.name),
    )
  }
  // Each name bound once goes in its table; each binding of a name bound once
  // per target goes in `gated`, for `imports_on` to choose among.
  let #(aliases, unqualified, unqualified_types, gated) =
    list.fold(
      module.imports,
      #(dict.new(), dict.new(), dict.new(), []),
      fn(state, definition) {
        let import_ = definition.definition
        let built = compiled_targets(definition, types.every_target())
        let #(aliases, gated) = case bound_module_name(import_) {
          Some(#(name, path)) ->
            case list.contains(twice.modules, name) {
              True -> #(state.0, [
                GatedModule(name:, path:, targets: built),
                ..state.3
              ])
              False -> #(dict.insert(state.0, name, path), state.3)
            }
          None -> #(state.0, state.3)
        }
        let #(unqualified, gated) =
          list.fold(import_.unqualified_values, #(state.1, gated), fn(acc, one) {
            let #(name, qualified) = item(import_, one)
            case list.contains(twice.values, name) {
              True -> #(acc.0, [
                GatedValue(name:, item: qualified, targets: built),
                ..acc.1
              ])
              False -> #(dict.insert(acc.0, name, qualified), acc.1)
            }
          })
        let #(unqualified_types, gated) =
          list.fold(import_.unqualified_types, #(state.2, gated), fn(acc, one) {
            let #(name, qualified) = item(import_, one)
            case list.contains(twice.types, name) {
              True -> #(acc.0, [
                GatedType(name:, item: qualified, targets: built),
                ..acc.1
              ])
              False -> #(dict.insert(acc.0, name, qualified), acc.1)
            }
          })
        #(aliases, unqualified, unqualified_types, gated)
      },
    )

  let functions =
    list.map(module.functions, fn(definition) { definition.definition.name })
    |> set.from_list()
  let function_sites =
    list.map(module.functions, fn(definition) {
      definition.definition.location.start
    })
    |> set.from_list()
  ImportContext(
    module_path: "",
    aliases:,
    unqualified:,
    unqualified_types:,
    constructors: types.no_constructors(),
    targets:,
    factories: dict.new(),
    cross_factories: dict.new(),
    functions:,
    function_sites:,
    updates: dict.new(),
    cross_updates: dict.new(),
    package_targets: types.all_targets(),
    gated:,
  )
  |> imports_on(targets)
}

// The names imports bind, by namespace, each as written in the importing file.
type BoundNames {
  BoundNames(modules: List(String), values: List(String), types: List(String))
}

// The names `imports` bind to more than one thing: a module name to two
// modules, an unqualified item to two items. Gleam accepts that only of
// imports `@target` keeps to different targets.
fn names_bound_twice(
  imports: List(glance.Definition(glance.Import)),
) -> BoundNames {
  let item = fn(import_: glance.Import, item: glance.UnqualifiedImport) {
    #(option.unwrap(item.alias, item.name), import_.module <> "." <> item.name)
  }
  let #(modules, values, types) =
    list.fold(imports, #([], [], []), fn(acc, definition) {
      let import_ = definition.definition
      #(
        case bound_module_name(import_) {
          Some(binding) -> [binding, ..acc.0]
          None -> acc.0
        },
        list.append(
          list.map(import_.unqualified_values, item(import_, _)),
          acc.1,
        ),
        list.append(
          list.map(import_.unqualified_types, item(import_, _)),
          acc.2,
        ),
      )
    })
  BoundNames(
    modules: ambiguous(modules),
    values: ambiguous(values),
    types: ambiguous(types),
  )
}

// Whether two of `module`'s imports bind one name to different things, each
// kept to its own target.
pub fn binds_an_import_name_per_target(module: Module) -> Bool {
  let BoundNames(modules:, values:, types:) = names_bound_twice(module.imports)
  modules != [] || values != [] || types != []
}

// Each name `bindings` binds to more than one thing.
fn ambiguous(bindings: List(#(String, String))) -> List(String) {
  let #(_seen, twice) =
    list.fold(list.unique(bindings), #(set.new(), set.new()), fn(acc, binding) {
      case set.contains(acc.0, binding.0) {
        True -> #(acc.0, set.insert(acc.1, binding.0))
        False -> #(set.insert(acc.0, binding.0), acc.1)
      }
    })
  set.to_list(twice)
}

// The module name an import binds in the file that writes it, beside the module
// path it stands for. Its alias where it has one, its last segment where it has
// none, and *nothing at all* for a discarded alias
// (`import gleam/http as _ghttp`), which binds no module name: the import is
// there for its unqualified items. Keying a discarded import under its last
// segment names a module the file cannot reach through it, and shadows another
// import of that name written beside it — so a call reads a function the body
// never reaches, and a type qualifier resolves through the wrong module.
//
// Two unaliased imports whose last segments match bind the same name. The
// compiler rejects that module unless `@target` keeps the two to different
// targets.
pub fn bound_module_name(import_: glance.Import) -> Option(#(String, String)) {
  case import_.alias {
    Some(glance.Named(name)) -> Some(#(name, import_.module))
    Some(glance.Discarded(_)) -> None
    None -> Some(#(last_segment(import_.module), import_.module))
  }
}

fn last_segment(module_path: String) -> String {
  module_path
  |> string.split("/")
  |> list.last()
  |> result.unwrap(module_path)
}

// The signatures `of` recognises among `definitions`, keyed by bare function
// name, each read with its imports bound for the targets among `targets` it is
// built on, then handed to `kept` beside the one each of those targets reads
// alone where that differs. Shared by the factory and update-builder maps.
fn signature_map(
  definitions: List(glance.Definition(glance.Function)),
  context: ImportContext,
  targets: Set(String),
  of: fn(glance.Function, ImportContext) -> Result(a, Nil),
  kept: fn(a, Dict(String, a)) -> Result(a, Nil),
) -> Dict(String, a) {
  list.fold(definitions, dict.new(), fn(acc, definition) {
    let built = compiled_targets(definition, targets)
    let read = fn(on) { of(definition.definition, imports_on(context, on)) }
    let signature = {
      use signature <- result.try(read(built))
      set.fold(built, dict.new(), fn(on, target) {
        case read(set.from_list([target])) {
          Ok(alone) if alone != signature -> dict.insert(on, target, alone)
          Ok(_) | Error(Nil) -> on
        }
      })
      |> kept(signature, _)
    }
    case signature {
      Ok(signature) -> dict.insert(acc, definition.definition.name, signature)
      Error(Nil) -> acc
    }
  })
}

// A factory keyed where some target's signature routes a field, with each
// target's own.
fn factory_kept(
  signature: FactorySignature,
  on: Dict(String, FactorySignature),
) -> Result(FactorySignature, Nil) {
  let routes = fn(one: FactorySignature) { one.fields != dict.new() }
  case routes(signature) || list.any(dict.values(on), routes) {
    True -> Ok(FactorySignature(..signature, on:))
    False -> Error(Nil)
  }
}

// Whether a definition is `@external`: its implementation is foreign code, so
// graded cannot see what it does. A Gleam body it also carries is a fallback for
// the targets the declaration doesn't cover — on a covered target it does not
// run, and the foreign implementation may differ from it, so nothing derived
// from that body describes the function every caller reaches.
//
// Unless `@target` excludes every target the declaration names while leaving
// the function compiled for one. Then no foreign implementation is ever
// compiled, the Gleam body is the sole implementation, and the function is
// ordinary Gleam — weighing a declaration over it would charge callers for code
// that does not exist.
pub fn is_foreign_definition(
  definition: glance.Definition(glance.Function),
  package_targets: Set(String),
) -> Bool {
  declares_external(definition)
  && !declaration_is_excluded(definition, package_targets)
}

// Whether a definition hands its implementation to foreign code at all, whatever
// targets it names. What `is_foreign_definition` asks before weighing those
// targets, and what a reader with no body to walk asks on its own: a declaration
// the reader's targets exclude still says the name is not ordinary Gleam *there*.
pub fn declares_external(
  definition: glance.Definition(glance.Function),
) -> Bool {
  list.any(definition.attributes, fn(attribute) { attribute.name == "external" })
}

// Whether a definition is compiled for some target and every `@external` on it
// names one it is not compiled for.
//
// Only a definition that has a body qualifies: without one a declaration
// excluded this way leaves the function with no implementation at all, which is
// not Gleam the compiler accepts, so the conservative reading stays.
fn declaration_is_excluded(
  definition: glance.Definition(glance.Function),
  package_targets: Set(String),
) -> Bool {
  use <- bool.guard(when: definition.definition.body == [], return: False)
  // "No target declared" and "a target declared in a form this cannot read"
  // are the same empty set, and they mean opposite things: the first excludes
  // the declaration, the second is a declaration whose target is simply
  // unknown. Reading the second as the first would make the Gleam body the
  // trusted implementation of foreign code and publish what it does in place
  // of `[Unknown]`. Only compiler-accepted source reaches here, where every
  // `@external` names a target as a plain word — so this is the conservative
  // reading standing behind an assumption rather than a live case.
  use <- bool.guard(
    when: !every_declaration_names_a_readable_target(definition),
    return: False,
  )
  // A `@target` disjoint from the package's own leaves the function compiled
  // for nothing, so Gleam builds neither implementation and the body is nobody's
  // either. Only a function that is built, and built without foreign code, is
  // ordinary Gleam; reading "compiled for no target" as "excluded declaration"
  // would walk a body no caller reaches and publish what it does.
  use <- bool.guard(
    when: set.is_empty(compiled_targets(definition, package_targets)),
    return: False,
  )
  set.intersection(
    compiled_targets(definition, package_targets),
    declared_targets(definition),
  )
  |> set.is_empty
}

// Whether every `@external` attribute on the definition named a target
// `attribute_targets` could read.
fn every_declaration_names_a_readable_target(
  definition: glance.Definition(glance.Function),
) -> Bool {
  let declarations =
    list.count(definition.attributes, fn(attribute) {
      attribute.name == "external"
    })
  declarations == list.length(attribute_targets(definition, "external"))
}

// The targets a function is compiled for: what its package declares, narrowed
// further by a `@target` on the function itself.
//
// Both narrowings answer the same question, so both are read here: a
// javascript-only package compiles an `@external(erlang, …)` for nothing, and
// its Gleam body is the sole implementation exactly as it is under
// `@target(javascript)`. `package_targets` is what the package *declares* —
// a build overriding it with `--target` is invisible to graded, so a package
// whose `gleam.toml` names the target it is not built for reads wrongly here.
//
// Generalized over what the definition defines: only its attributes are read,
// so a constant is narrowed by its own `@target` exactly as a function is.
pub fn compiled_targets(
  definition: glance.Definition(a),
  package_targets: Set(String),
) -> Set(String) {
  case attribute_targets(definition, "target") {
    [] -> package_targets
    targets -> set.intersection(package_targets, set.from_list(targets))
  }
}

// `functions` without the definitions `@target` keeps off every one of
// `package_targets`, for each name another definition built on one of them
// shares. A name no definition is built for keeps all of its definitions.
pub fn built_functions(
  functions: List(glance.Definition(glance.Function)),
  package_targets: Set(String),
) -> List(glance.Definition(glance.Function)) {
  use <- bool.guard(
    when: !list.any(functions, fn(definition) {
      attribute_targets(definition, "target") != []
    }),
    return: functions,
  )
  let built = fn(definition) {
    !set.is_empty(compiled_targets(definition, package_targets))
  }
  let built_names =
    list.filter_map(functions, fn(definition) {
      case built(definition) {
        True -> Ok(definition.definition.name)
        False -> Error(Nil)
      }
    })
    |> set.from_list
  list.filter(functions, fn(definition) {
    built(definition) || !set.contains(built_names, definition.definition.name)
  })
}

// The definition each of `targets` builds among `variants`, one name's
// definitions, beside that target, for the targets that build one: the first
// definition `@target` keeps on it. Each definition's targets are read once.
pub fn built_variants(
  variants: List(glance.Definition(glance.Function)),
  targets: List(String),
) -> List(#(String, glance.Definition(glance.Function))) {
  let reading = set.from_list(targets)
  let reach =
    list.map(variants, fn(definition) {
      #(definition, compiled_targets(definition, reading))
    })
  list.filter_map(targets, fn(target) {
    list.find(reach, fn(one) { set.contains(one.1, target) })
    |> result.map(fn(one) { #(target, one.0) })
  })
}

// The targets the function's `@external` attributes declare an implementation
// for. A target argument that isn't a plain name states nothing this can read,
// so it declares no target and the fallback stays covered by the walk.
pub fn declared_targets(
  definition: glance.Definition(glance.Function),
) -> Set(String) {
  attribute_targets(definition, "external") |> set.from_list()
}

// Whether `definition` carries a `@target` attribute.
pub fn gated(definition: glance.Definition(a)) -> Bool {
  list.any(definition.attributes, fn(attribute) { attribute.name == "target" })
}

// Whether `definition` is a function whose `@external` attributes leave out
// some target, so what implements it depends on the target.
pub fn partly_external(definition: glance.Definition(glance.Function)) -> Bool {
  case attribute_targets(definition, "external") {
    [] -> False
    targets -> !set.is_subset(types.every_target(), set.from_list(targets))
  }
}

// The target named by the first argument of each `name` attribute, with the
// deprecated `@target` spellings `erl` and `js` read as `erlang` and
// `javascript`.
fn attribute_targets(
  definition: glance.Definition(a),
  name: String,
) -> List(String) {
  use attribute <- list.filter_map(definition.attributes)
  case attribute.name == name, attribute.arguments {
    True, [glance.Variable(name: "erl", ..), ..] -> Ok("erlang")
    True, [glance.Variable(name: "js", ..), ..] -> Ok("javascript")
    True, [glance.Variable(name: target, ..), ..] -> Ok(target)
    True, _ | False, _ -> Error(Nil)
  }
}

// A module's top-level functions minus the foreign ones: the functions whose
// body is what every caller runs. What the factory and update-builder
// signatures are derived from —
// an `@external` whose fallback tail happens to be a constructor call or a
// record update describes that fallback, not the foreign implementation, so
// binding a caller's fields from it would state something nothing backs.
fn native_functions(
  module: Module,
  package_targets: Set(String),
) -> List(glance.Definition(glance.Function)) {
  list.filter(module.functions, fn(definition) {
    !is_foreign_definition(definition, package_targets)
  })
}

// Detect each function in a module that is a *factory*: its body's tail is a
// constructor call with at least one field wired to a bare parameter. Purely
// syntactic — no knowledge base — so the whole package's factories can be
// precomputed up front (like the constructor registry). Keyed by bare
// function name.
pub fn factory_map(
  module_path: String,
  module: Module,
  package_targets: Set(String),
  constructors: types.ConstructorRegistry,
) -> Dict(String, FactorySignature) {
  signature_map(
    native_functions(module, package_targets),
    build_import_context_on(module, package_targets)
      |> with_module_path(module_path)
      |> with_constructors(constructors),
    package_targets,
    factory_signature,
    factory_kept,
  )
}

// The factory signature of a single function, or `Error` when it isn't a
// factory (tail isn't a bare constructor call, or no field is wired to a
// parameter).
fn factory_signature(
  function: glance.Function,
  context: ImportContext,
) -> Result(FactorySignature, Nil) {
  use tail <- result.try(case list.last(function.body) {
    Ok(glance.Expression(expression)) -> Ok(expression)
    _ -> Error(Nil)
  })
  use #(constructor, alias, arguments) <- result.try(constructor_call_parts(
    tail,
  ))
  // Reuse the constructor field-routing: classify the call in the scope in
  // effect at it, then keep the fields whose value is one of the function's
  // parameters — a name an earlier binding rebinds is not.
  let init = case list.reverse(function.body) {
    [_tail, ..init_reversed] -> list.reverse(init_reversed)
    [] -> []
  }
  let env = pre_tail_env(init, function, context)
  let param_positions = param_position_map(function)
  // The fields wired to a parameter, and the construction's components. A
  // qualified constructor's alias resolves to its module path, exactly as
  // `classify_rhs` does; an unqualified one is routed by the labels this
  // module declares.
  let module = case alias {
    Some(alias) -> dict.get(context.aliases, alias) |> option.from_result
    None -> None
  }
  let #(fields, components) = case
    classify_constructor(constructor, module, arguments, context, env)
  {
    BoundConstructor(fields:, components:, ..) -> #(fields, components)
    _ -> #(dict.new(), [])
  }
  let field_to_param =
    dict.fold(fields, dict.new(), fn(acc, label, value) {
      case parameter_position(value, param_positions) {
        Ok(position) -> dict.insert(acc, label, position)
        Error(Nil) -> acc
      }
    })
  // The record a call builds holds the call's arguments and nothing else only
  // where every argument of the construction is one of the factory's own
  // parameters.
  let coverage = case
    list.all(components, fn(component) {
      result.is_ok(parameter_position(component.value, param_positions))
    })
  {
    True -> types.WholeValue
    False -> types.PartialValue
  }
  // The module that defines the constructor, through the imports: the alias's
  // target when the call is qualified; this one when it is unqualified and
  // this module builds a constructor of that name, else the module the import
  // binding the name points at. A constructor the import context cannot place
  // is not a template: no check could own its sites.
  use defining_module <- result.try(constructor_module(
    alias,
    constructor,
    context,
  ))
  Ok(FactorySignature(
    fields: field_to_param,
    param_labels: param_label_map(function),
    constructor: types.BuiltConstructor(
      module: defining_module,
      variant: constructor,
    ),
    coverage:,
    on: dict.new(),
  ))
}

// Whether a module's public signatures wait on labels another module declares.
//
// A positional argument routes to its field through the labels the *defining*
// module declares, so a function whose tail constructs another module's record
// positionally derives nothing from a scan of this module alone. Answering True
// is what marks such a module to be read again once every module's labels are
// in hand; a scan that answers False derived everything it can.
//
// Over-approximate by design: it reads the tail's shape and not what routing
// would make of it, so an extra module read is the worst it costs. A tail is
// read on each target its definition is built on, since whether this module
// defines the constructor it names can differ between them.
pub fn awaits_declared_labels(
  module: Module,
  context: ImportContext,
  package_targets: Set(String),
) -> Bool {
  use definition <- list.any(public_functions(module, package_targets))
  use target <- list.any(
    set.to_list(compiled_targets(definition, package_targets)),
  )
  let context = imports_on(context, set.from_list([target]))
  tail_awaits_declared_labels(definition.definition, context)
}

// One function's tail: a construction of another module's record — named
// through an import alias, or imported unqualified and defined nowhere here —
// carrying an argument no label of its own routes. The tail is read by the
// same `constructor_call_parts` the factory and update signatures read theirs
// by, so one place decides what a construction in tail position is.
fn tail_awaits_declared_labels(
  function: glance.Function,
  context: ImportContext,
) -> Bool {
  case list.last(function.body) {
    Ok(glance.Expression(expression)) ->
      case constructor_call_parts(expression) {
        Ok(#(variant, alias, arguments)) ->
          another_modules_variant(variant, alias, context)
          && list.any(arguments, is_unlabelled)
        Error(Nil) -> False
      }
    _ -> False
  }
}

// Whether a construction names a variant this module does not define: through
// an import alias, or unqualified and declared nowhere here.
fn another_modules_variant(
  variant: String,
  alias: Option(String),
  context: ImportContext,
) -> Bool {
  case alias {
    Some(_) -> True
    None -> !defines_constructor(context, variant)
  }
}

fn is_unlabelled(argument: Field(Expression)) -> Bool {
  case argument {
    glance.UnlabelledField(..) -> True
    glance.LabelledField(..) | glance.ShorthandField(..) -> False
  }
}

// The *public* factories of a module as runtime signatures, keyed by
// `#(module_path, name)`. The dependency counterpart of `factory_map`: only a
// public factory is callable across a package boundary, and it is read from
// the source the consumer compiled against so the signature cannot skew.
pub fn public_factory_signatures(
  module: Module,
  module_path: String,
  context: ImportContext,
  package_targets: Set(String),
) -> Dict(#(String, String), FactorySignature) {
  signature_map(
    public_functions(module, package_targets),
    context,
    package_targets,
    factory_signature,
    factory_kept,
  )
  |> dict.to_list()
  |> list.map(fn(entry) { #(#(module_path, entry.0), entry.1) })
  |> dict.from_list()
}

// The *public* update builders of a module as runtime signatures, keyed by
// `#(module_path, name)`. Used to derive a dependency's builders from its source
// under `build/packages` — the source the consumer compiled against — so the
// signature can never skew. Only public builders are callable across a package
// boundary.
pub fn public_update_signatures(
  module: Module,
  module_path: String,
  context: ImportContext,
  package_targets: Set(String),
) -> Dict(#(String, String), UpdateSignature) {
  signature_map(
    public_functions(module, package_targets),
    context,
    package_targets,
    update_signature,
    fn(signature, on) { Ok(UpdateSignature(..signature, on:)) },
  )
  |> dict.to_list()
  |> list.map(fn(entry) { #(#(module_path, entry.0), entry.1) })
  |> dict.from_list()
}

// A module's public top-level functions, foreign ones excluded.
fn public_functions(
  module: Module,
  package_targets: Set(String),
) -> List(glance.Definition(glance.Function)) {
  native_functions(module, package_targets)
  |> list.filter(fn(definition) {
    case definition.definition.publicity {
      glance.Public -> True
      glance.Private -> False
    }
  })
}

// Detect each function in a module that is an *update builder*: its body's tail
// is a record update of one of its parameters, with every updated field wired to
// a parameter. Purely syntactic, precomputed up front. Keyed by bare name.
pub fn update_map(
  module_path: String,
  module: Module,
  package_targets: Set(String),
  constructors: types.ConstructorRegistry,
) -> Dict(String, UpdateSignature) {
  signature_map(
    native_functions(module, package_targets),
    build_import_context_on(module, package_targets)
      |> with_module_path(module_path)
      |> with_constructors(constructors),
    package_targets,
    update_signature,
    fn(signature, on) { Ok(UpdateSignature(..signature, on:)) },
  )
}

// The update-builder signature of a single function, or `Error` when its tail
// isn't a record update of one of its parameters, or an updated field is wired to
// anything but a parameter (which would require the base to ground).
fn update_signature(
  function: glance.Function,
  context: ImportContext,
) -> Result(UpdateSignature, Nil) {
  // Peek at the tail before splitting the body: every function in every scanned
  // module reaches here, and all but a builder bails on this one match.
  use #(record, fields, module_alias, variant) <- result.try(
    case list.last(function.body) {
      Ok(glance.Expression(glance.RecordUpdate(
        record:,
        fields:,
        module: module_alias,
        constructor:,
        ..,
      ))) -> Ok(#(record, fields, module_alias, constructor))
      _ -> Error(Nil)
    },
  )
  let init = case list.reverse(function.body) {
    [_tail, ..init_reversed] -> list.reverse(init_reversed)
    [] -> []
  }
  // Classify the tail with the lexical environment in effect there — parameters
  // seeded, the body's leading `let`s threaded — so a parameter rebound before
  // the update (`let resolver = impure; Options(..o, resolver:)`) no longer looks
  // like the live parameter. Only a value still bound to a live parameter routes
  // from the call site.
  let env = pre_tail_env(init, function, context)
  let param_positions = param_position_map(function)
  let live_param = parameter_position(_, param_positions)
  // The base record must be a live parameter, so the call site supplies it.
  use base_param <- result.try(
    live_param(classify_expression(record, context, env)),
  )
  // The updated fields wired to a live parameter, and whether that is all of
  // them. A field wired to a fixed value (or a rebound name) would need the base
  // to ground, so it routes nothing — it is left out of the signature and marks
  // the coverage its readers weigh a builder by.
  let field_to_param =
    list.fold(fields, dict.new(), fn(acc, field) {
      case live_param(record_update_field_value(field, context, env)) {
        Ok(position) -> dict.insert(acc, field.label, position)
        Error(Nil) -> acc
      }
    })
  let coverage = case dict.size(field_to_param) == list.length(fields) {
    True -> types.EveryFieldRouted
    False -> types.SomeFieldsFixed
  }
  use defining_module <- result.try(constructor_module(
    module_alias,
    variant,
    context,
  ))
  case dict.is_empty(field_to_param) {
    True -> Error(Nil)
    False ->
      Ok(UpdateSignature(
        base_param:,
        fields: field_to_param,
        param_labels: param_label_map(function),
        constructor: types.BuiltConstructor(module: defining_module, variant:),
        coverage:,
        on: dict.new(),
      ))
  }
}

// The lexical environment in effect just before a function's tail expression:
// parameters seeded, then the body's leading `let`/`use` bindings threaded.
fn pre_tail_env(
  init: List(glance.Statement),
  function: glance.Function,
  context: ImportContext,
) -> Env {
  bind_statements(init, context, seed_parameters(function))
}

// Thread a run of statements' bindings into the environment, in order — the
// scope in effect after them. Every reader that needs a body's scope part-way
// through shares it, so a `let` binds the same way wherever it is read from.
fn bind_statements(
  statements: List(glance.Statement),
  context: ImportContext,
  env: Env,
) -> Env {
  list.fold(statements, env, fn(acc, statement) {
    case statement {
      glance.Assignment(pattern:, value:, ..) ->
        bind_assignment(pattern, value, context, acc)
      glance.Use(patterns:, ..) -> bind_use_patterns(patterns, acc)
      glance.Assert(..) | glance.Expression(..) -> acc
    }
  })
}

// A block's tail expression and the environment in effect at it, or `None`
// where the block ends in something other than an expression and so evaluates
// to no value a caller can read.
fn block_tail(
  statements: List(glance.Statement),
  context: ImportContext,
  env: Env,
) -> Option(#(glance.Expression, Env)) {
  case list.reverse(statements) {
    [glance.Expression(tail), ..init_reversed] ->
      Some(#(tail, bind_statements(list.reverse(init_reversed), context, env)))
    _ -> None
  }
}

// Each labeled parameter's position (0-based) in a function's parameter list,
// keyed by its Gleam label. Lets a labeled factory call route to the same
// fields as the positional one.
fn param_label_map(function: glance.Function) -> Dict(String, Int) {
  function.parameters
  |> list.index_map(fn(parameter, index) { #(parameter, index) })
  |> list.fold(dict.new(), fn(acc, pair) {
    let #(parameter, index) = pair
    case parameter.label {
      Some(label) -> dict.insert(acc, label, index)
      None -> acc
    }
  })
}

// A constructor call's `#(constructor, module alias, arguments)` — the alias is
// `Some` for a qualified call (`a.Validator(..)`), `None` otherwise. `Error`
// when the expression isn't a constructor call.
fn constructor_call_parts(
  expression: Expression,
) -> Result(#(String, Option(String), List(Field(Expression))), Nil) {
  case expression {
    glance.Call(function: glance.Variable(_, name), arguments:, ..) ->
      case is_constructor_name(name) {
        True -> Ok(#(name, None, arguments))
        False -> Error(Nil)
      }
    glance.Call(
      function: glance.FieldAccess(
        container: glance.Variable(_, alias),
        label: constructor,
        ..,
      ),
      arguments:,
      ..,
    ) ->
      case is_constructor_name(constructor) {
        True -> Ok(#(constructor, Some(alias), arguments))
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

// Each named parameter's position (0-based) in a function's parameter list,
// keyed by its name and binder: a reference is the parameter only where it
// names that binder.
fn param_position_map(function: glance.Function) -> Dict(#(String, Int), Int) {
  let binder = function.location.start
  function.parameters
  |> list.index_map(fn(parameter, index) { #(parameter, index) })
  |> list.fold(dict.new(), fn(acc, pair) {
    let #(parameter, index) = pair
    case parameter.name {
      glance.Named(name) -> dict.insert(acc, #(name, binder), index)
      glance.Discarded(_) -> acc
    }
  })
}

// The position of the parameter a bare reference names, `Error(Nil)` for any
// other value.
fn parameter_position(
  value: ArgumentValue,
  positions: Dict(#(String, Int), Int),
) -> Result(Int, Nil) {
  case value {
    LocalRef(name:, scope: types.LexicalBinding(binder:)) ->
      dict.get(positions, #(name, binder))
    _ -> Error(Nil)
  }
}

// Extraction entry points and scope walk
//
// The public entry points that walk a function body, the parameter/capture
// seeding they start from, and the statement-by-statement scope threading
// (including `use` desugaring).

// Result of extracting calls from a function body.
//
// `call_args` maps a call's `span_key` (its full span) to its arguments. Only
// populated for resolved calls — local and field calls don't need argument
// tracking for substitution yet.
pub type ExtractResult {
  ExtractResult(
    resolved: List(ResolvedCall),
    local: List(LocalCall),
    field: List(FieldCall),
    direct_ops: List(DirectOperatorCall),
    direct_pipe_ops: List(DirectPipeOp),
    // Directly-applied let-bound closures / case-of-functions (`let h = fn(x)
    // { … }; h(a)`): lifted and applied with their binding-site walk supplying
    // first-order/captured effects.
    direct_closure_ops: List(DirectClosureCall),
    // Spans of applications whose callee is an opaque computed function value
    // (`funcs.0(x)`): applying it could do anything, so each collapses to
    // [Unknown] rather than being silently dropped as pure.
    unknown_apps: List(glance.Span),
    // Spans of the `echo` expressions, each a write to standard error.
    echoes: List(glance.Span),
    // Each `left |> callee(args)` whose callee is neither a name nor a field
    // access, read as `callee(args)(left)`: the written call, and the
    // application of its result to `left` among `unknown_apps`.
    piped_calls: List(PipedCall),
    call_args: Dict(#(Int, Int), List(CallArgument)),
    // Every custom-type value the walked body constructs, direct constructions
    // and record updates alike. A field `check` weighs the values a package
    // wires into a field, and these are where it wires them.
    constructions: List(types.Construction),
    // Every `name.label(args)` the walk had to decide between a module call and
    // a field call, recorded beside the call it was lowered to. Nothing reads
    // these to charge an effect; they exist so the decision can be compared
    // against girard's for the same span.
    ambiguous: List(AmbiguousCall),
  )
}

// A compound pipe, `left |> callee(args)`: the call's span, the span of
// `callee` and what it is, how many arguments the call writes, and the
// arguments that read it as `callee(left, args)`, the compiler's reading where
// the function `callee` evaluates to takes one argument more than the call
// writes.
pub type PipedCall {
  PipedCall(
    span: glance.Span,
    callee: glance.Span,
    function: PipedCallee,
    written: Int,
    inserted: List(CallArgument),
  )
}

// What a compound pipe's callee evaluates to, where its own text says: an
// inline closure taking `arity` parameters, the module's own function `name`,
// or the imported function `name`.
pub type PipedCallee {
  PipedClosure(arity: Int)
  PipedFunction(name: String)
  PipedImport(name: QualifiedName)
  PipedOther
}

// One `name.label(args)` whose callee is a field access, recorded before it is
// lowered. The four lowerings a construction-site field can take collapse into
// call shapes that no longer say where they came from — a wired function reads
// as an ordinary module call, a wired local as a lexical one, a wired
// constructor as nothing at all — so the verdict is kept here rather than
// recovered from the call.
pub type AmbiguousCall {
  AmbiguousCall(site: CallSite, verdict: ExtractionVerdict)
}

// What extraction made of an ambiguous call. `AsModule` and `AsField` are the
// two readings of `name.label`; `AsWired` is a field call the receiver's
// construction site already answered, named by the kind of value it wired in.
pub type ExtractionVerdict {
  AsModule(module: String)
  AsField(shadowed: Option(String))
  AsWired(value: types.WiredValue)
}

// Where an ambiguous call sits and what it is spelled as, built once at the call
// shape and carried to whichever builder lowers it.
//
// `access_span` is glance's own span for the `name.label` access, which is the
// span girard keys its resolution by. `call_span` is the whole call, the span
// the lowered call carries, so a row joins back to the checker's decision on it.
pub type CallSite {
  CallSite(
    object: String,
    label: String,
    access_span: glance.Span,
    call_span: glance.Span,
    receiver_span: glance.Span,
  )
}

// The one-row `ambiguous` list for `site` under `verdict`, so each builder sets
// the field on the record it already returns.
fn observed(site: CallSite, verdict: ExtractionVerdict) -> List(AmbiguousCall) {
  [AmbiguousCall(site, verdict)]
}

// Extract all calls from a list of statements, with an empty lexical scope.
pub fn extract_calls(
  statements: List(Statement),
  context: ImportContext,
) -> ExtractResult {
  walk_scope(statements, context, env_new())
}

// Extract all calls from a function body, seeding the function's own parameters
// into the lexical scope first. A parameter therefore shadows an unqualified
// import of the same name: a call to (or forwarding of) the parameter resolves
// to the parameter, not the import. Without this seeding a parameter named like
// a pure import could let an effectful argument be inferred as pure.
pub fn extract_function_calls(
  function: glance.Function,
  context: ImportContext,
) -> ExtractResult {
  walk_scope(function.body, context, seed_parameters(function))
}

// Extract the calls of a closure analysed apart from where it was written: the
// bindings it captured, then its own parameters, which shadow a capture of the
// same name and are bound at the closure's site, where the bounds the analysis
// seeds for them answer their calls.
pub fn extract_closure_calls(
  params: List(String),
  captures: List(types.Captured),
  body: List(Statement),
  context: ImportContext,
) -> ExtractResult {
  let env =
    bind_closure_names(seed_captures(captures), params, body, BoundLocal)
  walk_scope(body, context, env)
}

// An inline closure's tail expression as a component: classified with the
// closure's own parameters and the bindings it captured, so a parameter reads
// as the reference it is. `None` where the body does not end in an expression.
pub fn closure_tail(
  params: List(String),
  captures: List(types.Captured),
  body: List(glance.Statement),
  context: ImportContext,
) -> Option(types.Component) {
  let env =
    bind_closure_names(seed_captures(captures), params, body, BoundParam)
  use #(tail, inner) <- option.map(block_tail(body, context, env))
  types.Component(
    span: tail.location,
    value: classify_expression(tail, context, inner),
  )
}

// The offset a closure's parameters are bound at: the start of its body, or -1
// for an empty body, where nothing can name them.
pub fn closure_site(body: List(Statement)) -> Int {
  case body {
    [statement, ..] -> statement_start(statement)
    [] -> -1
  }
}

fn statement_start(statement: Statement) -> Int {
  case statement {
    glance.Use(location:, ..) -> location.start
    glance.Assignment(location:, ..) -> location.start
    glance.Assert(location:, ..) -> location.start
    // Every `glance.Expression` variant carries a `location` field.
    glance.Expression(expression) -> expression.location.start
  }
}

// Bind a closure's parameter names to `binding` at the closure's site; a
// discarded parameter (`_`) binds nothing.
fn bind_closure_names(
  env: Env,
  params: List(String),
  body: List(Statement),
  binding: LocalBinding,
) -> Env {
  let site = closure_site(body)
  list.fold(params, env, fn(env, param) {
    case param {
      "_" -> env
      name -> env_bind(env, name, site, binding)
    }
  })
}

// The bindings a closure captured, bound in a fresh scope at their own binders.
fn seed_captures(captures: List(types.Captured)) -> Env {
  list.fold(captures, env_new(), fn(env, capture) {
    env_bind(
      env,
      capture.name,
      capture.binder,
      binding_from_argument_value(capture.value),
    )
  })
}

// The named parameters of a function, dropping discards.
fn names(
  parameters: List(glance.FunctionParameter),
) -> List(glance.AssignmentName) {
  list.map(parameters, fn(p) { p.name })
}

// Map a classified argument value back to the lexical binding a bare reference
// to it would carry — the inverse of `classify_local_binding`. A parameter's
// reference is a parameter again, read by the bounds the body is walked under,
// and anything opaque stays opaque, so a body's call to it never reads a module
// function of the same name. A captured choice was read where it was bound, so
// a bare name among its options is one no binding here covers: a call reads it
// by the bounds the body is walked under.
fn binding_from_argument_value(value: ArgumentValue) -> LocalBinding {
  case value {
    FunctionRef(name:) -> BoundFunctionRef(name:)
    types.Closure(params, captures, body) ->
      BoundClosure(params, captures, body)
    types.Choice(options) ->
      BoundChoice(options, option_calls(options, env_new()))
    types.ReturnedOperator(callee, args) | types.CallResult(callee, args) ->
      BoundReturnedOperator(callee, args)
    Constructed(fields:, components:, coverage:) ->
      BoundConstructor(
        fields:,
        coverage: PartialConstruction,
        components:,
        value_coverage: coverage,
      )
    types.Updated(base:, fields:, components:) ->
      BoundUpdated(base:, fields:, components:)
    types.Composite(elements:) -> BoundComposite(elements:)
    LocalRef(..) -> BoundLocal
    types.ReceiverPath(path:, root: types.LexicalBinding(binder:), wired: None) ->
      BoundReceiverPath(path, binder)
    ConstructorRef
    | types.ReceiverPath(wired: Some(_), ..)
    | types.ReceiverPath(root: types.ModuleDefinition, ..)
    | OtherExpression
    | types.Capture(..) -> BoundOpaque
  }
}

// The bindings among `names` that cover a name here, excluding the closure's
// own parameters (which shadow an outer binding of the same name): each as the
// value a reference to it denotes here, with its binder. `names` are every name
// the body spells, a superset of the ones it reads from here — a name the body
// binds itself is rebound over the capture where the body is read again.
fn captured_bindings(
  env: Env,
  names: Set(String),
  params: List(String),
) -> List(types.Captured) {
  names
  |> set.to_list
  |> list.sort(string.compare)
  |> list.filter_map(fn(name) {
    use <- bool.guard(when: list.contains(params, name), return: Error(Nil))
    use binding <- result.try(env_get(env, name))
    use binder <- result.map(env_binder(env, name))
    types.Captured(
      name:,
      binder:,
      value: classify_local_binding(binding, name, binder),
    )
  })
}

// Every name a run of statements spells as a variable or a shorthand field, at
// any depth: a superset of the names it reads from the scope around it.
fn spelled_names(statements: List(Statement)) -> Set(String) {
  list.fold(statements, set.new(), spelled_in_statement)
}

fn spelled_in_statement(acc: Set(String), statement: Statement) -> Set(String) {
  case statement {
    glance.Use(function:, ..) -> spelled_in(acc, function)
    glance.Assignment(kind:, value:, ..) -> {
      let acc = spelled_in(acc, value)
      case kind {
        glance.LetAssert(message: Some(message)) -> spelled_in(acc, message)
        glance.LetAssert(message: None) | glance.Let -> acc
      }
    }
    glance.Assert(expression:, message:, ..) ->
      spelled_in_option(spelled_in(acc, expression), message)
    glance.Expression(expression) -> spelled_in(acc, expression)
  }
}

fn spelled_in_option(
  acc: Set(String),
  expression: Option(Expression),
) -> Set(String) {
  case expression {
    Some(expression) -> spelled_in(acc, expression)
    None -> acc
  }
}

fn spelled_in_fields(
  acc: Set(String),
  fields: List(Field(Expression)),
) -> Set(String) {
  list.fold(fields, acc, fn(acc, field) {
    case field {
      glance.LabelledField(item:, ..) | glance.UnlabelledField(item:) ->
        spelled_in(acc, item)
      glance.ShorthandField(label:, ..) -> set.insert(acc, label)
    }
  })
}

fn spelled_in(acc: Set(String), expression: Expression) -> Set(String) {
  case expression {
    glance.Variable(name:, ..) -> set.insert(acc, name)
    glance.Int(..) | glance.Float(..) | glance.String(..) -> acc
    glance.NegateInt(value:, ..) | glance.NegateBool(value:, ..) ->
      spelled_in(acc, value)
    glance.Block(statements:, ..) | glance.Fn(body: statements, ..) ->
      list.fold(statements, acc, spelled_in_statement)
    glance.Panic(message:, ..) | glance.Todo(message:, ..) ->
      spelled_in_option(acc, message)
    glance.Tuple(elements:, ..) -> list.fold(elements, acc, spelled_in)
    glance.List(elements:, rest:, ..) ->
      spelled_in_option(list.fold(elements, acc, spelled_in), rest)
    glance.RecordUpdate(record:, fields:, ..) ->
      list.fold(fields, spelled_in(acc, record), fn(acc, field) {
        case field.item {
          Some(item) -> spelled_in(acc, item)
          None -> set.insert(acc, field.label)
        }
      })
    glance.FieldAccess(container:, ..) -> spelled_in(acc, container)
    glance.Call(function:, arguments:, ..) ->
      spelled_in_fields(spelled_in(acc, function), arguments)
    glance.TupleIndex(tuple:, ..) -> spelled_in(acc, tuple)
    glance.FnCapture(function:, arguments_before:, arguments_after:, ..) ->
      spelled_in(acc, function)
      |> spelled_in_fields(arguments_before)
      |> spelled_in_fields(arguments_after)
    glance.BitString(segments:, ..) ->
      list.fold(segment_expressions(segments), acc, spelled_in)
    glance.Case(subjects:, clauses:, ..) ->
      list.fold(clauses, list.fold(subjects, acc, spelled_in), fn(acc, clause) {
        spelled_in_option(spelled_in(acc, clause.body), clause.guard)
      })
    glance.BinaryOperator(left:, right:, ..) ->
      spelled_in(spelled_in(acc, left), right)
    glance.Echo(expression:, message:, ..) ->
      spelled_in_option(spelled_in_option(acc, expression), message)
  }
}

// The expressions a bit array evaluates: each segment's value and each
// `size(…)` expression.
fn segment_expressions(
  segments: List(#(Expression, List(glance.BitStringSegmentOption(Expression)))),
) -> List(Expression) {
  list.flat_map(segments, fn(segment) {
    let sizes =
      list.filter_map(segment.1, fn(option) {
        case option {
          glance.SizeValueOption(size) -> Ok(size)
          _ -> Error(Nil)
        }
      })
    [segment.0, ..sizes]
  })
}

// Seed each named top-level parameter as `BoundLocal`, bound at the function's
// own start. Discarded parameters (`_`) bind nothing.
fn seed_parameters(function: glance.Function) -> Env {
  bind_names(
    env_new(),
    names(function.parameters),
    function.location.start,
    BoundLocal,
  )
}

// Bind each named parameter to `binding` in `env` at the offset `binder`;
// discarded parameters (`_`) bind nothing.
fn bind_names(
  env: Env,
  names: List(glance.AssignmentName),
  binder: Int,
  binding: LocalBinding,
) -> Env {
  list.fold(names, env, fn(env, name) {
    case name {
      glance.Named(name) -> env_bind(env, name, binder, binding)
      glance.Discarded(_) -> env
    }
  })
}

// Bind a closure's parameters as `BoundParam` in a child scope, at the
// closure's site.
fn bind_closure_params(
  env: Env,
  parameters: List(glance.FnParameter),
  body: List(Statement),
) -> Env {
  bind_names(
    env,
    list.map(parameters, fn(p) { p.name }),
    closure_site(body),
    BoundParam,
  )
}

// Walk a sequence of statements threading the binding env forward so
// later statements see earlier `let`s. The final env is discarded —
// block/closure bindings don't leak back to the enclosing scope.
fn walk_scope(
  statements: List(Statement),
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  walk_scope_with_env(statements, context, env).0
}

// Like `walk_scope` but also returns the environment after the statements —
// needed to classify a block's tail expression with its preceding `let`s in
// scope.
fn walk_scope_with_env(
  statements: List(Statement),
  context: ImportContext,
  env: Env,
) -> #(ExtractResult, Env) {
  case statements {
    [] -> #(empty(), env)
    // `use p <- callee(args)` consumes the rest of the scope as its callback.
    // Desugar to Gleam's own `callee(args, fn(p) { rest })` and walk that, so an
    // operator callee binds its callback to the continuation (resolving the
    // callback's effect variable) while the continuation's own effects are
    // still extracted from the closure body. The scope ends here — `rest` lives
    // inside the closure.
    [glance.Use(patterns:, function:, location:), ..rest] -> #(
      extract_from_expression(
        desugar_use(location, patterns, function, rest),
        context,
        env,
      ),
      env,
    )
    [statement, ..rest] -> {
      let #(result, next_env) = extract_from_statement(statement, context, env)
      let #(rest_result, final_env) =
        walk_scope_with_env(rest, context, next_env)
      #(merge(result, rest_result), final_env)
    }
  }
}

// Desugar `use p1, p2 <- callee(args)` followed by `rest` into the call
// `callee(args, fn(p1, p2) { rest })` — Gleam's own desugaring. Reusing the
// normal call walk binds an operator callee's callback to the continuation
// closure, while the continuation's effects are still extracted from the
// closure body (so a non-operator callee doesn't drop them). A destructuring
// pattern takes a parameter no Gleam identifier can spell and is matched
// against it by a `let` opening the body, so every name it binds covers the
// spelling in `rest`.
fn desugar_use(
  location: glance.Span,
  patterns: List(glance.UsePattern),
  function: Expression,
  rest: List(Statement),
) -> Expression {
  let #(params, matches) =
    patterns
    |> list.index_map(use_pattern_to_fn_param)
    |> list.unzip
  let body = list.append(option.values(matches), rest)
  let closure =
    glance.Fn(location:, arguments: params, return_annotation: None, body:)
  let closure_arg = glance.UnlabelledField(closure)
  case function {
    glance.Call(location: call_location, function: callee, arguments: args) ->
      glance.Call(call_location, callee, list.append(args, [closure_arg]))
    other -> glance.Call(location, other, [closure_arg])
  }
}

// Turn a `use` pattern into the synthetic closure's parameter. A simple
// variable binds by name and a discard discards; any other pattern takes the
// parameter `$use<index>` and the `let` that matches the pattern against it.
fn use_pattern_to_fn_param(
  pattern: glance.UsePattern,
  index: Int,
) -> #(glance.FnParameter, Option(Statement)) {
  case pattern.pattern {
    glance.PatternVariable(name:, ..) -> #(
      glance.FnParameter(name: glance.Named(name), type_: None),
      None,
    )
    glance.PatternDiscard(name:, ..) -> #(
      glance.FnParameter(name: glance.Discarded(name), type_: None),
      None,
    )
    destructuring -> {
      let name = "$use" <> int.to_string(index)
      let location = destructuring.location
      #(
        glance.FnParameter(name: glance.Named(name), type_: None),
        Some(glance.Assignment(
          location:,
          kind: glance.Let,
          pattern: destructuring,
          annotation: None,
          value: glance.Variable(location:, name:),
        )),
      )
    }
  }
}

// Call resolution
//
// Map a call's callee shape to the right result bucket — resolved
// (module-qualified or imported), local, or field — consulting the lexical
// environment before import-based lookup.

fn is_constructor_name(name: String) -> Bool {
  types.is_upper_initial(name)
}

// Env-captured function refs beat import-based resolution.
fn resolve_variable_call(
  name: String,
  at: glance.Span,
  span: glance.Span,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  case resolve_env(name, env) {
    BoundFunctionRef(name: qualified) ->
      ExtractResult(..empty(), resolved: [ResolvedCall(qualified, span)])
    // A closure parameter called inside its own body — its effect is the
    // callback's, accounted where the closure is applied, not here.
    BoundParam -> empty()
    // A top-level parameter: a local call resolved via the function's param
    // bounds (fn-typed params) or transitive analysis, shadowing any unqualified
    // import of the same name.
    BoundLocal ->
      ExtractResult(..empty(), local: [
        LocalCall(name, span, local_scope(name, env)),
      ])
    // A let-bound returned operator applied directly: `let h = pick(); h(cb)`.
    // Emit a direct-operator call so the checker resolves the producer's
    // returned operator and applies it to this call's arguments (captured in
    // `call_args` under `span.start` by `merge_with_args`).
    BoundReturnedOperator(callee, producer_args) ->
      ExtractResult(..empty(), direct_ops: [
        types.DirectOperatorCall(callee, producer_args, span, at),
      ])
    // A let-bound closure applied directly: `let h = fn(x) { ... }; h(a)`. Emit
    // a direct-closure call carrying the lifted operator source so the checker
    // lifts it and applies this call's arguments (captured in `call_args` under
    // the call span by `merge_with_args`), rather than emitting a `LocalCall`
    // the checker can only resolve to `[Unknown]`. The closure body's
    // first-order/captured effect is already counted at the binding site, so
    // the checker only adds its invoked parameters' effects.
    BoundClosure(params, captures, body) ->
      closure_call(params, captures, body, span, CalledAtLet)
    // A let-bound `case` of functions applied directly: `let op = case c { … };
    // op(a)`. Each option makes the call its branch would make, read where the
    // `case` sits, and every one reads this call's arguments under the span.
    BoundChoice(calls:, ..) -> called_options(calls, at, span, CalledAtLet)
    // A called let-bound alias (`let f = uppercase; f(x)`): a local call on the
    // aliased path, so a parameter alias resolves via the parameter's bound and
    // shadows an unqualified import of the same name, rather than the call-site
    // name resolving to the import. A multi-segment receiver path can't name a
    // callable, so it stays a local call the checker leaves `[Unknown]`.
    BoundReceiverPath(path:, root:) ->
      ExtractResult(..empty(), local: [
        LocalCall(path, span, types.LexicalBinding(root)),
      ])
    BoundConstructor(..)
    | BoundUpdated(..)
    | BoundComposite(..)
    | BoundOpaque -> resolve_unqualified_call(name, span, context, env)
  }
}

// A call to a name the walk traced nothing for: a binding that covers it is
// what it calls, an unqualified import only where none does, and the module's
// own definitions where neither does.
fn resolve_unqualified_call(
  name: String,
  span: glance.Span,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  case is_constructor_name(name), env_binder(env, name) {
    True, _ -> empty()
    False, Ok(binder) ->
      ExtractResult(..empty(), local: [
        LocalCall(name, span, types.LexicalBinding(binder)),
      ])
    False, Error(Nil) ->
      case dict.get(context.unqualified, name) {
        Ok(qualified_name) ->
          ExtractResult(..empty(), resolved: [
            ResolvedCall(qualified_name, span),
          ])
        Error(Nil) ->
          ExtractResult(..empty(), local: [
            LocalCall(name, span, types.ModuleDefinition),
          ])
      }
  }
}

// `alias.label` where `alias` is either an imported module (cross-module
// call), a locally-constructed record (field-call resolution via env),
// or an unknown local (FieldCall for type-level annotation lookup).
fn resolve_qualified_call(
  site: CallSite,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  case is_constructor_name(site.label) {
    True -> empty()
    False -> qualified_call_lookup(site, context, env)
  }
}

// `alias.label` where `alias` names an imported module, a local binding, or
// both. Where it names both, the compiler resolves the call type-directed: a
// binding whose type has a field `label` takes the field, and the module is the
// fallback where it does not — so reading the alias first undercharged a call
// to a wired field that happens to share an import's name, and overcharged a
// field call whose receiver shadows a module the label also names.
//
// Two shapes prove a binding's type has no such field, and nothing else does: an
// inline `fn` literal, which is a function and so has no fields at all, and a
// construction whose routing wired every field the type declares, where a label
// the dict does not hold is the type's own answer. Every other binding a
// shadowing name can hold — an imported name, which may be a record constant, a
// call result, a `case` over either — can be a record with a callable field, so
// it takes the field branch and resolves exactly as an unshadowed receiver of
// the same shape does. Where that resolution fails it yields `[Unknown]`, which
// over-approximates; answering the module there is the undercharge.
//
// The alias is read first for cost: only a receiver that shadows an import
// reaches the env at all, so an ordinary module call pays one dict lookup.
// Membership is tested with `dict.get` rather than `resolve_env`, which answers
// `BoundOpaque` both for a name the env does not hold and for one it holds
// opaquely — the two cases this has to tell apart.
fn qualified_call_lookup(
  site: CallSite,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  case dict.get(context.aliases, site.object) {
    Ok(module_path) ->
      case env_get(env, site.object) {
        Error(Nil) -> module_call(site, module_path)
        Ok(binding) ->
          case shadowed_receiver_has_field(binding, site.label) {
            False -> module_call(site, module_path)
            True ->
              env_field_call(binding, site, context, env, Some(module_path))
          }
      }
    Error(Nil) ->
      env_field_call(resolve_env(site.object, env), site, context, env, None)
  }
}

fn module_call(site: CallSite, module_path: String) -> ExtractResult {
  ExtractResult(
    ..empty(),
    resolved: [
      ResolvedCall(QualifiedName(module_path, site.label), site.call_span),
    ],
    ambiguous: observed(site, AsModule(module_path)),
  )
}

// Whether a binding that shadows an import alias could have a field `label` —
// the question the compiler answers from the receiver's type, answered here
// from what extraction proved about the value. Every variant is named, so a
// variant added later fails the build here rather than defaulting into whichever
// branch a catch-all held.
fn shadowed_receiver_has_field(binding: LocalBinding, label: String) -> Bool {
  case binding {
    // An inline `fn` literal is a function, and a function value has no fields.
    BoundClosure(..) -> False
    // Every field the type declares was wired, so an absent label is absent
    // from the type.
    BoundConstructor(fields:, coverage: CompleteConstruction, ..) ->
      dict.has_key(fields, label)
    // A traced subset: an absent label was untraced, not absent.
    BoundConstructor(coverage: PartialConstruction, ..) -> True
    // A lowercase imported name is not necessarily a function — a Gleam
    // constant may be a record, and a record's field may be callable — so this
    // proves nothing about the value's type.
    BoundFunctionRef(..) -> True
    // "Function-like" is what `classify_case_options` tests, which admits call
    // results and unresolved locals: a `case` over record-returning calls is a
    // `BoundChoice` whose value has fields.
    BoundChoice(..) -> True
    BoundUpdated(..)
    | BoundReturnedOperator(..)
    | BoundReceiverPath(..)
    | BoundParam
    | BoundLocal
    | BoundComposite(..)
    | BoundOpaque -> True
  }
}

// The field call a bare-identifier receiver resolves to, by what its binding
// holds. Reached for an unshadowed receiver, and for a shadowed one the rule
// above sent here.
// `shadowed_module` names the module the receiver's name also imports, carried
// on every call this cannot prove has the field so the checker can re-read it
// once the receiver's type is known.
fn env_field_call(
  binding: LocalBinding,
  site: CallSite,
  context: ImportContext,
  env: Env,
  shadowed_module: Option(String),
) -> ExtractResult {
  // Every reading below is the same call under a different provenance, so the
  // call is spelled once and the branches choose what the receiver proved.
  let field_call = fn(provenance) {
    ExtractResult(
      ..empty(),
      field: [
        FieldCall(
          site.object,
          site.label,
          site.call_span,
          site.receiver_span,
          site.access_span,
          provenance,
          shadowed_module,
        ),
      ],
      ambiguous: observed(site, AsField(shadowed_module)),
    )
  }
  case binding {
    BoundConstructor(fields:, ..) ->
      resolve_constructor_field_call(site, fields, shadowed_module)
    // A let-bound call result (`let l = make(); l.emit()`): the receiver's
    // whole value is the call, resolved at check time through the callee's
    // return provenance. Carried as `ProvenReceiver` so the field is read per
    // receiver, never borrowed from the nominal index.
    BoundReturnedOperator(callee, args) ->
      field_call(types.ProvenReceiver(types.CallResult(callee, args)))
    // A let-bound record-update overlay: the receiver's whole value is the
    // overlay, read field-selectively at check time.
    BoundUpdated(base:, fields:, components:) ->
      field_call(
        types.ProvenReceiver(types.Updated(base:, fields:, components:)),
      )
    // Everything else resolves through the receiver's own provenance: a
    // parameter-rooted path names the parameter, and a shadowed, computed
    // or opaque value is untraceable and reads as `[Unknown]`.
    BoundFunctionRef(..)
    | BoundClosure(..)
    | BoundChoice(..)
    | BoundReceiverPath(..)
    | BoundParam
    | BoundLocal
    | BoundComposite(..)
    | BoundOpaque ->
      field_call(field_receiver_provenance(site.object, context, env))
  }
}

// The provenance of a field call whose receiver is the bare identifier `alias`.
// A live top-level parameter (through nested `let` aliases) roots a
// `ParameterRoot`; anything shadowed, computed, or opaque is `Untraceable`.
fn field_receiver_provenance(
  alias: String,
  context: ImportContext,
  env: Env,
) -> types.FieldCallProvenance {
  case param_rooted_path(alias, context, env) {
    Some(#(canonical, _root)) -> ParameterRoot(canonical)
    None -> Untraceable
  }
}

// Canonicalize a receiver path to its live-parameter-rooted form (`let f =
// options; f.x()` → `Some("options.x")`). `None` when the root isn't a live
// parameter. A single step suffices: every `BoundReceiverPath` already stores a
// *canonical* param-rooted path (see `bind_receiver_path`), so an alias root
// resolves in one substitution rather than a chase through the env. That keeps
// this total — no recursion, so a self-referential rebind (`let options =
// options.inner`) can't loop — and correct under shadowing, since the alias's
// canonical form was fixed when it was created, not re-derived from names that a
// later `let` may have rebound. Paired with the binder of the parameter the
// path starts at, which is a top-level function's own: a closure's parameter
// roots no path, since nothing that calls the function binds it.
fn param_rooted_path(
  path: String,
  context: ImportContext,
  env: Env,
) -> Option(#(String, Int)) {
  let #(root, rest) = split_root(path)
  case resolve_env(root, env), env_binder(env, root) {
    BoundLocal, Ok(binder) ->
      case set.contains(context.function_sites, binder) {
        True -> Some(#(path, binder))
        False -> None
      }
    BoundReceiverPath(path: canonical, root: binder), _ ->
      Some(#(
        case rest {
          Some(tail) -> canonical <> "." <> tail
          None -> canonical
        },
        binder,
      ))
    _, _ -> None
  }
}

// The binding for a receiver-path alias, canonicalized at creation: resolve its
// root to a live parameter through the *current* env and store the fully-resolved
// path, so a later shadowing rebind of an intermediate name can never change what
// an existing alias resolves to (`let saved = options; let options = other`
// leaves `saved` pointing at the original `options`). A path not rooted at a live
// parameter is opaque.
fn bind_receiver_path(
  path: String,
  context: ImportContext,
  env: Env,
) -> LocalBinding {
  case param_rooted_path(path, context, env) {
    Some(#(canonical, root)) -> BoundReceiverPath(canonical, root)
    None -> BoundOpaque
  }
}

// Fallback to `FieldCall` preserves the type-level
// `type Foo.field : [...]` annotation path for unresolved cases. A field wired
// to a concrete function reference is resolved directly at the construction
// site; the complex field values (closure, call result, returned operator,
// inline construction) carry `ProvenValue` so the checker resolves them per
// receiver, and anything unwired or opaque is `Untraceable`.
//
// A label the routing did wire is the type's own answer that it has the field,
// so no reading of it as a module call survives; only the miss stays ambiguous
// and carries `shadowed_module` on.
fn resolve_constructor_field_call(
  site: CallSite,
  fields: Dict(String, ArgumentValue),
  shadowed_module: Option(String),
) -> ExtractResult {
  let untraceable = fn(shadowed) {
    ExtractResult(
      ..empty(),
      field: [
        FieldCall(
          site.object,
          site.label,
          site.call_span,
          site.receiver_span,
          site.access_span,
          Untraceable,
          shadowed,
        ),
      ],
      ambiguous: observed(site, AsField(shadowed)),
    )
  }
  case dict.get(fields, site.label) {
    Ok(FunctionRef(name: qualified)) ->
      ExtractResult(
        ..empty(),
        resolved: [ResolvedCall(qualified, site.call_span)],
        ambiguous: observed(site, AsWired(types.WiredFunction(qualified))),
      )
    // The call reads the binder the field's value named where the record was
    // built, never what the name means where the field is called.
    Ok(LocalRef(name: local_name, scope:)) ->
      ExtractResult(
        ..empty(),
        local: [LocalCall(local_name, site.call_span, scope)],
        ambiguous: observed(site, AsWired(types.WiredLocal(local_name))),
      )
    Ok(ConstructorRef) ->
      ExtractResult(
        ..empty(),
        ambiguous: observed(site, AsWired(types.WiredConstructor)),
      )
    Ok(types.Closure(_, _, _) as value)
    | Ok(types.ReturnedOperator(_, _) as value)
    | Ok(types.CallResult(_, _) as value)
    | Ok(Constructed(..) as value) ->
      ExtractResult(
        ..empty(),
        field: [
          FieldCall(
            site.object,
            site.label,
            site.call_span,
            site.receiver_span,
            site.access_span,
            ProvenValue(value),
            None,
          ),
        ],
        ambiguous: observed(site, AsField(None)),
      )
    Ok(types.Choice(_))
    | Ok(types.ReceiverPath(..))
    | Ok(types.Updated(..))
    | Ok(types.Composite(..))
    | Ok(OtherExpression)
    | Ok(types.Capture(..)) -> untraceable(None)
    // A label the construction did not wire. Under a `shadowed_module` this is
    // reachable only from `PartialConstruction`: `shadowed_receiver_has_field`
    // answers a `CompleteConstruction` from this same dict and sends a missing
    // label to `module_call` instead, so it never arrives here.
    Error(Nil) -> untraceable(shadowed_module)
  }
}

// The `object` of a field call whose receiver has no source path to name
// (`make().field()` — a call result). No `check` bound can name it, so every
// consumer treats it as "a computed value" rather than as a receiver path.
pub const computed_receiver = "<expr>"

// A *nested* field-access call `<receiver>.label(args)` whose receiver is itself
// a field access or a call (not a bare variable): `d.svc.find(..)`,
// `make_svc().find(..)`. Emits a `FieldCall` whose `receiver_span` is the
// receiver expression's own span, so girard's inferred type for that span drives
// `type`-line and polymorphic resolution exactly as the single-level case does —
// no level-by-level type walk. `object` is a dotted path (`d.svc`) when the
// receiver is a pure variable/field-access chain, so a `check f(d.svc.field: ..)`
// bound matches; otherwise a sentinel that matches no bound (girard still types
// the span). An uppercase label is a constructor, not a field — skipped.
fn resolve_nested_field_call(
  receiver: Expression,
  label: String,
  span: glance.Span,
  receiver_span: glance.Span,
  access_span: glance.Span,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  case is_constructor_name(label) {
    True -> empty()
    False -> {
      let object = case receiver_path(receiver) {
        Some(path) -> path
        None -> computed_receiver
      }
      let site = CallSite(object, label, access_span, span, receiver_span)
      // An inline-construction receiver (`Options(resolver: r).resolver()` or an
      // inline factory call) directly wires the queried field, so route it
      // through the constructor-field resolver — a fn ref resolves at the site,
      // a complex value becomes `ProvenValue`. Anything else classifies by
      // whether the path is rooted at a live parameter.
      case classify_expression(receiver, context, env) {
        Constructed(fields:, ..) ->
          resolve_constructor_field_call(site, fields, None)
        _ ->
          ExtractResult(
            ..empty(),
            field: [
              FieldCall(
                site.object,
                site.label,
                site.call_span,
                site.receiver_span,
                site.access_span,
                field_receiver_provenance(site.object, context, env),
                // A nested receiver is not a bare identifier, so it shadows
                // nothing.
                None,
              ),
            ],
            ambiguous: observed(site, AsField(None)),
          )
      }
    }
  }
}

// The dotted access path of a receiver expression (`d.svc.org` for nested field
// access on a variable), or `None` when the receiver isn't a pure
// variable/field-access chain (e.g. a call result). The path names the field
// bound a nested `check f(d.svc.field: ..)` line targets and the synthetic
// polymorphic field variable.
fn receiver_path(expression: Expression) -> Option(String) {
  case expression {
    glance.Variable(name:, ..) -> Some(name)
    glance.FieldAccess(container:, label:, ..) ->
      receiver_path(container)
      |> option.map(fn(prefix) { prefix <> "." <> label })
    _ -> None
  }
}

// Statement walk and let bindings
//
// Extract effects from a single statement and record what each `let`/`use`
// pattern binds, classifying right-hand sides (constructions, factory calls,
// aliases, closures) into `LocalBinding`s.

fn extract_from_statement(
  statement: Statement,
  context: ImportContext,
  env: Env,
) -> #(ExtractResult, Env) {
  case statement {
    glance.Expression(expression) -> #(
      extract_from_expression(expression, context, env),
      env,
    )
    glance.Assignment(kind:, pattern:, value: expression, ..) -> {
      let value_result = extract_from_expression(expression, context, env)
      // A `let assert` message is walked in the scope before the pattern binds.
      let result = case kind {
        glance.LetAssert(message: Some(message)) ->
          merge(value_result, extract_from_expression(message, context, env))
        glance.LetAssert(message: None) | glance.Let -> value_result
      }
      let next_env = bind_assignment(pattern, expression, context, env)
      #(result, next_env)
    }
    glance.Use(patterns:, function: expression, ..) -> {
      let result = extract_from_expression(expression, context, env)
      let next_env = bind_use_patterns(patterns, env)
      #(result, next_env)
    }
    glance.Assert(expression:, message:, ..) -> {
      let expression_result = extract_from_expression(expression, context, env)
      let combined = case message {
        Some(message_expression) ->
          merge(
            expression_result,
            extract_from_expression(message_expression, context, env),
          )
        None -> expression_result
      }
      #(combined, env)
    }
  }
}

// Record the names introduced by a `let` pattern.
//
// A `PatternVariable` (simple `let x = rhs`) is classified via
// Destructuring patterns always bind their names to `BoundOpaque` —
// tracking values through destructuring is out of scope.
fn bind_assignment(
  pattern: glance.Pattern,
  value: glance.Expression,
  context: ImportContext,
  env: Env,
) -> Env {
  case pattern {
    glance.PatternVariable(location:, name:) ->
      env_bind(env, name, location.start, classify_rhs(value, context, env))
    _ -> fold_pattern_names(pattern, env, bind_opaque)
  }
}

fn bind_opaque(env: Env, name: String, binder: Int) -> Env {
  env_bind(env, name, binder, BoundOpaque)
}

// Classify the right-hand side of a `let name = rhs`. Unrecognised
// shapes become `BoundOpaque`, which deliberately shadows any earlier
// binding of the same name.
fn classify_rhs(
  expression: glance.Expression,
  context: ImportContext,
  env: Env,
) -> LocalBinding {
  case expression {
    glance.Call(function: glance.Variable(_, name), arguments:, ..) ->
      case is_constructor_name(name) {
        True -> classify_constructor(name, None, arguments, context, env)
        // A factory call (`let v = make(io.println)`) binds its result like a
        // direct construction; otherwise fall through to the generic ref path.
        False ->
          factory_or_ref(
            lookup_factory_bare(name, env, context),
            expression,
            arguments,
            context,
            env,
          )
      }
    glance.Call(
      function: glance.FieldAccess(
        container: glance.Variable(_, alias),
        label: ctor,
        ..,
      ),
      arguments:,
      ..,
    ) ->
      case is_constructor_name(ctor) {
        True -> {
          let module = dict.get(context.aliases, alias) |> option.from_result
          classify_constructor(ctor, module, arguments, context, env)
        }
        False ->
          factory_or_ref(
            lookup_factory_qualified(alias, ctor, env, context),
            expression,
            arguments,
            context,
            env,
          )
      }
    _ -> classify_rhs_ref(expression, context, env)
  }
}

// Bind a factory call's result as a `BoundConstructor` (so later field calls
// resolve like a direct construction), or fall back to the generic ref path
// when the callee isn't a factory or the call can't be routed.
fn factory_or_ref(
  signature: Result(FactorySignature, Nil),
  expression: glance.Expression,
  arguments: List(Field(Expression)),
  context: ImportContext,
  env: Env,
) -> LocalBinding {
  case signature {
    Ok(signature) ->
      case factory_construction(signature, arguments, context, env) {
        Ok(binding) -> binding
        Error(Nil) -> classify_rhs_ref(expression, context, env)
      }
    Error(Nil) -> classify_rhs_ref(expression, context, env)
  }
}

// A factory/update signature applies only when its callee name resolves to the
// top-level function it describes. A name bound in the local environment — a
// parameter, or a `let`-bound closure/alias — shadows that top-level function, so
// the signature must not be applied to a call through the shadowing binding.
// Top-level functions are never seeded into the environment, so absence there
// means the name resolves to the top level.
fn unshadowed(
  name: String,
  env: Env,
  then: fn() -> Result(a, Nil),
) -> Result(a, Nil) {
  use <- bool.guard(env_has(env, name), Error(Nil))
  then()
}

// The signature for a bare callee — a same-module one from `local`, or an
// unqualified-imported one resolved through the cross-module map. Shared by the
// factory and update-builder lookups, which differ only in the maps they read.
fn lookup_bare(
  name: String,
  env: Env,
  local: Dict(String, a),
  cross: Dict(#(String, String), a),
  context: ImportContext,
) -> Result(a, Nil) {
  use <- unshadowed(name, env)
  case dict.get(local, name) {
    Ok(signature) -> Ok(signature)
    Error(Nil) ->
      case dict.get(context.unqualified, name) {
        Ok(QualifiedName(module:, function:)) ->
          dict.get(cross, #(module, function))
        Error(Nil) -> Error(Nil)
      }
  }
}

// The signature for a qualified callee `alias.name`.
fn lookup_qualified(
  alias: String,
  name: String,
  env: Env,
  cross: Dict(#(String, String), a),
  context: ImportContext,
) -> Result(a, Nil) {
  use <- unshadowed(alias, env)
  case dict.get(context.aliases, alias) {
    Ok(module) -> dict.get(cross, #(module, name))
    Error(Nil) -> Error(Nil)
  }
}

// The factory signature for a bare callee.
fn lookup_factory_bare(
  name: String,
  env: Env,
  context: ImportContext,
) -> Result(FactorySignature, Nil) {
  lookup_bare(name, env, context.factories, context.cross_factories, context)
  |> result.map(fn(f) { types.signature_on(f.on, f, context.targets) })
}

// The factory signature for a qualified callee `alias.name`.
fn lookup_factory_qualified(
  alias: String,
  name: String,
  env: Env,
  context: ImportContext,
) -> Result(FactorySignature, Nil) {
  lookup_qualified(alias, name, env, context.cross_factories, context)
  |> result.map(fn(f) { types.signature_on(f.on, f, context.targets) })
}

// The update signature for a bare callee.
fn lookup_update_bare(
  name: String,
  env: Env,
  context: ImportContext,
) -> Result(UpdateSignature, Nil) {
  lookup_bare(name, env, context.updates, context.cross_updates, context)
  |> result.map(fn(u) { types.signature_on(u.on, u, context.targets) })
}

// The update signature for a qualified callee `alias.name`.
fn lookup_update_qualified(
  alias: String,
  name: String,
  env: Env,
  context: ImportContext,
) -> Result(UpdateSignature, Nil) {
  lookup_qualified(alias, name, env, context.cross_updates, context)
  |> result.map(fn(u) { types.signature_on(u.on, u, context.targets) })
}

// Build a `BoundConstructor` from a factory call: route each wired field to the
// argument at the factory parameter's position (a labeled argument resolves its
// position through the signature's parameter labels). `Error` when no field
// could be routed.
fn factory_construction(
  signature: FactorySignature,
  arguments: List(Field(Expression)),
  context: ImportContext,
  env: Env,
) -> Result(LocalBinding, Nil) {
  let args = classify_arguments(arguments, context, env, 0)
  let fields = route_factory_fields(signature, args, env)
  case dict.is_empty(fields) {
    True -> Error(Nil)
    // A factory routes only the fields it wires from its own parameters, so
    // what it did not route was never the whole set to begin with.
    False ->
      Ok(BoundConstructor(
        fields:,
        coverage: PartialConstruction,
        components: argument_components(args, env),
        value_coverage: signature.coverage,
      ))
  }
}

// A call's arguments as the components of the value it builds.
fn argument_components(
  args: List(CallArgument),
  env: Env,
) -> List(types.Component) {
  list.map(args, fn(arg) {
    types.Component(span: arg.span, value: field_value(arg.value, env))
  })
}

// Route a factory call's arguments to the constructor fields its signature
// wires. Positional arguments route by position; labeled ones resolve their
// position through the factory's parameter labels — so `make(io.println)` and
// `make(logger: io.println)` produce the same field wiring.
fn route_factory_fields(
  signature: FactorySignature,
  args: List(CallArgument),
  env: Env,
) -> Dict(String, ArgumentValue) {
  let by_position = args_by_position(signature.param_labels, args)
  dict.fold(signature.fields, dict.new(), fn(acc, label, position) {
    case dict.get(by_position, position) {
      Ok(value) -> dict.insert(acc, label, field_value(value, env))
      Error(Nil) -> acc
    }
  })
}

// The element at `index` (0-based, non-negative) of a list, or `Error` when out
// of range.
pub fn at(items: List(a), index: Int) -> Result(a, Nil) {
  items |> list.drop(index) |> list.first()
}

// For RHS expressions that aren't constructor calls, reuse
// `classify_expression`'s shape recognition and map its result to a
// `LocalBinding`. Aliases are canonicalized at creation (`bind_receiver_path`),
// so they never need to be chased — or re-derived from shadowable names — later.
fn classify_rhs_ref(
  expression: glance.Expression,
  context: ImportContext,
  env: Env,
) -> LocalBinding {
  case classify_expression(expression, context, env) {
    FunctionRef(name:) -> BoundFunctionRef(name:)
    LocalRef(name:, ..) ->
      case env_get(env, name) {
        // Aliasing a top-level parameter (`let forwarded = options`): capture the
        // canonical parameter path so a forwarded field var re-keys onto it at
        // the use site rather than onto the dead alias name. Any other binding is
        // copied as-is (eager alias resolution).
        Ok(BoundLocal) -> bind_receiver_path(name, context, env)
        Ok(binding) -> binding
        Error(Nil) -> BoundOpaque
      }
    types.Closure(params, captures, body) ->
      BoundClosure(params, captures, body)
    types.Choice(options) -> BoundChoice(options, option_calls(options, env))
    // A let-bound call result acts as a returned-operator producer, so
    // `let h = producer(); with(h)` still resolves; a computed receiver bound to
    // a `let` stays opaque for forwarding (Phase 1 forwards inline receivers).
    types.ReturnedOperator(callee, args) | types.CallResult(callee, args) ->
      BoundReturnedOperator(callee, args)
    Constructed(fields:, components:, coverage:) ->
      BoundConstructor(
        fields:,
        coverage: PartialConstruction,
        components:,
        value_coverage: coverage,
      )
    types.Updated(base:, fields:, components:) ->
      BoundUpdated(base:, fields:, components:)
    types.Composite(elements:) -> BoundComposite(elements:)
    // A receiver-path alias (`let options = config.options`): capture the
    // canonical path so a forwarded field var re-keys onto `config.options`
    // (fixed now, immune to later rebinds), not the opaque alias.
    types.ReceiverPath(path:, ..) -> bind_receiver_path(path, context, env)
    ConstructorRef | OtherExpression | types.Capture(..) -> BoundOpaque
  }
}

// Build a BoundConstructor from a constructor call's arguments.
// Labelled arguments populate `fields` directly. Unlabelled ones are
// mapped to the corresponding labelled slot when the constructor's
// declared labels are known (same-module); otherwise discarded —
// field-call resolution only needs the labelled view.
fn classify_constructor(
  type_name: String,
  module: Option(String),
  arguments: List(Field(Expression)),
  context: ImportContext,
  env: Env,
) -> LocalBinding {
  // The constructor's declared labels, read from the module that defines it:
  // this one for an unqualified construction, the resolved module for a
  // qualified one. Without them an unlabelled argument routes to no field, and
  // a positional construction wires nothing at all.
  let declared_labels =
    declared_constructor(
      context,
      option.unwrap(module, context.module_path),
      type_name,
    )
    |> result.map(fn(constructor) {
      list.map(constructor.fields, fn(field) { field.label })
    })
    |> result.unwrap([])
  // Coverage rides the fold, derived from the routing rather than from the fact
  // that this is a direct construction: an argument that reaches no label wires
  // nothing, and every field Gleam required the caller to supply is then a
  // field this binding does not hold.
  let classified =
    list.map(arguments, fn(field) {
      #(field, constructor_argument_value(field, context, env))
    })
  let #(fields, _remaining, coverage) =
    list.fold(
      classified,
      #(dict.new(), declared_labels, CompleteConstruction),
      fn(acc, argument) {
        let #(fields_acc, remaining, coverage) = acc
        let #(field, value) = argument
        case field {
          glance.LabelledField(label:, ..)
          | glance.ShorthandField(label:, ..) -> #(
            dict.insert(fields_acc, label, value),
            remaining,
            coverage,
          )
          glance.UnlabelledField(..) -> {
            case remaining {
              [Some(label), ..rest] -> #(
                dict.insert(fields_acc, label, value),
                rest,
                coverage,
              )
              // An unlabelled field has no name a field call could use, so its
              // absence from the dict cannot be misread as the type lacking it.
              [None, ..rest] -> #(fields_acc, rest, coverage)
              // No declared labels left to route to: this argument wired
              // nothing, and the dict is a subset of the type's fields.
              [] -> #(fields_acc, [], PartialConstruction)
            }
          }
        }
      },
    )
  BoundConstructor(
    fields: field_values(fields, env),
    coverage:,
    components: list.map(classified, fn(argument) {
      types.Component(
        span: constructor_argument_span(argument.0),
        value: field_value(argument.1, env),
      )
    }),
    value_coverage: types.WholeValue,
  )
}

// The argument expressions a capture fixes: a shorthand field names a
// variable, which evaluating costs nothing.
fn fixed_expressions(arguments: List(Field(Expression))) -> List(Expression) {
  list.filter_map(arguments, fn(field) {
    case field {
      glance.LabelledField(item:, ..) | glance.UnlabelledField(item:) ->
        Ok(item)
      glance.ShorthandField(..) -> Error(Nil)
    }
  })
}

// What one argument of a construction holds. A shorthand field
// (`SelectOptions(on_change:)`) is sugar for `on_change: on_change`, so its
// value is the variable named by the label — matching how `classify_arguments`
// reads a shorthand argument.
fn constructor_argument_value(
  field: Field(Expression),
  context: ImportContext,
  env: Env,
) -> ArgumentValue {
  case field {
    glance.LabelledField(item:, ..) | glance.UnlabelledField(item:) ->
      classify_expression(item, context, env)
    glance.ShorthandField(label:, ..) -> classify_variable(label, context, env)
  }
}

// Where one argument of a construction is written.
fn constructor_argument_span(field: Field(Expression)) -> glance.Span {
  case field {
    glance.LabelledField(item:, ..) | glance.UnlabelledField(item:) ->
      item.location
    glance.ShorthandField(location:, ..) -> location
  }
}

fn expression_component(
  expression: Expression,
  context: ImportContext,
  env: Env,
) -> types.Component {
  types.Component(
    span: expression.location,
    value: field_value(classify_expression(expression, context, env), env),
  )
}

fn resolve_env(name: String, env: Env) -> LocalBinding {
  env_get(env, name) |> result.unwrap(BoundOpaque)
}

// What a called name refers to: the binding that covers it, or the module's own
// definitions where none does. A top-level function is never in the env, so a
// name the env holds is the binding and nothing else.
fn local_scope(name: String, env: Env) -> types.LocalScope {
  case env_binder(env, name) {
    Ok(binder) -> types.LexicalBinding(binder)
    Error(Nil) -> types.ModuleDefinition
  }
}

// `use` bindings come from the callback call-site, which we can't
// trace syntactically — mark them all opaque.
fn bind_use_patterns(patterns: List(glance.UsePattern), env: Env) -> Env {
  list.fold(patterns, env, fn(acc, use_pattern) {
    fold_pattern_names(use_pattern.pattern, acc, bind_opaque)
  })
}

// Walk a pattern and fold over every variable name it binds into scope, with
// the offset of the pattern that binds it, avoiding the intermediate list a
// collect-then-fold would allocate.
fn fold_pattern_names(
  pattern: glance.Pattern,
  acc: a,
  step: fn(a, String, Int) -> a,
) -> a {
  case pattern {
    glance.PatternVariable(location:, name:) -> step(acc, name, location.start)
    glance.PatternAssignment(location:, pattern: inner, name:) ->
      fold_pattern_names(inner, step(acc, name, location.start), step)
    glance.PatternTuple(elements:, ..) ->
      list.fold(elements, acc, fn(inner, p) {
        fold_pattern_names(p, inner, step)
      })
    glance.PatternList(elements:, tail:, ..) -> {
      let head =
        list.fold(elements, acc, fn(inner, p) {
          fold_pattern_names(p, inner, step)
        })
      case tail {
        Some(tail_pattern) -> fold_pattern_names(tail_pattern, head, step)
        None -> head
      }
    }
    glance.PatternVariant(arguments:, ..) ->
      list.fold(arguments, acc, fn(inner, field) {
        case field {
          glance.LabelledField(item:, ..) ->
            fold_pattern_names(item, inner, step)
          glance.ShorthandField(label:, location:) ->
            step(inner, label, location.start)
          glance.UnlabelledField(item:) -> fold_pattern_names(item, inner, step)
        }
      })
    glance.PatternConcatenate(location:, prefix_name:, rest_name:, ..) -> {
      let with_prefix = case prefix_name {
        Some(glance.Named(n)) -> step(acc, n, location.start)
        _ -> acc
      }
      case rest_name {
        glance.Named(n) -> step(with_prefix, n, location.start)
        glance.Discarded(_) -> with_prefix
      }
    }
    glance.PatternBitString(segments:, ..) ->
      list.fold(segments, acc, fn(inner, segment) {
        fold_pattern_names(segment.0, inner, step)
      })
    glance.PatternInt(..)
    | glance.PatternFloat(..)
    | glance.PatternString(..)
    | glance.PatternDiscard(..) -> acc
  }
}

// Expression walk
//
// The recursive walk over every expression shape: dispatch calls to
// resolution, thread pipes and blocks to their real targets, and apply
// expression-valued callees so no latent effect is dropped.

fn extract_from_expression(
  expression: Expression,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  case expression {
    // Qualified call: io.println(x), or qualified type constructor: types.NotFound(id).
    // The argument walk is unconditional so side-effecting sub-expressions
    // inside a constructor's args (e.g. NotFound(io.println(x))) still propagate.
    glance.Call(
      location: span,
      function: glance.FieldAccess(
        location: access_span,
        container: glance.Variable(receiver_span, alias),
        label: function_name,
      ),
      arguments:,
    ) ->
      merge(
        qualified_construction(
          alias,
          function_name,
          arguments,
          span,
          context,
          env,
        ),
        merge_with_args(
          resolve_qualified_call(
            CallSite(alias, function_name, access_span, span, receiver_span),
            context,
            env,
          ),
          extract_from_arguments(arguments, context, env),
          span,
          classify_arguments(arguments, context, env, 0),
        ),
      )

    // Unqualified or local call: println(x) or helper(x)
    glance.Call(
      location: span,
      function: glance.Variable(location: at, name:),
      arguments:,
    ) ->
      merge(
        unqualified_construction(name, arguments, span, context, env),
        merge_with_args(
          resolve_variable_call(name, at, span, context, env),
          extract_from_arguments(arguments, context, env),
          span,
          classify_arguments(arguments, context, env, 0),
        ),
      )

    // Nested field-access call: `d.svc.find(args)` or `make_svc().find(args)`.
    // The callee is a field access whose container is NOT a bare variable (that
    // single-level case is handled above), so it resolves through the receiver's
    // inferred type rather than as a module-qualified call. The receiver
    // expression is still walked for its own effects, and the arguments are
    // walked and recorded for call-site substitution.
    glance.Call(
      location: span,
      function: glance.FieldAccess(
        location: access_span,
        container: receiver,
        label:,
      ),
      arguments:,
    ) ->
      merge_with_args(
        resolve_nested_field_call(
          receiver,
          label,
          span,
          receiver.location,
          access_span,
          context,
          env,
        ),
        merge(
          extract_from_expression(receiver, context, env),
          extract_from_arguments(arguments, context, env),
        ),
        span,
        classify_arguments(arguments, context, env, 0),
      )

    // Other call shapes: the callee is an expression that evaluates to a
    // function (an inline closure, a `case` of functions, a call returning a
    // function, a block whose tail is one of those, or an opaque computed
    // value). Classify and apply it so its latent effect isn't dropped.
    glance.Call(location: span, function: function_expression, arguments:) ->
      extract_expression_call(
        function_expression,
        arguments,
        span,
        context,
        env,
      )

    // Pipe: left |> right. The piped value becomes implicit argument 0
    // of the right-hand call; explicit arguments shift up by one.
    glance.BinaryOperator(name: glance.Pipe, left:, right:, ..) -> {
      let pipe_arg =
        CallArgument(
          position: 0,
          label: None,
          value: classify_expression(left, context, env),
          span: left.location,
        )
      merge(
        extract_from_expression(left, context, env),
        extract_pipe_target(right, context, env, [pipe_arg]),
      )
    }

    // Other binary operators
    glance.BinaryOperator(left:, right:, ..) ->
      merge(
        extract_from_expression(left, context, env),
        extract_from_expression(right, context, env),
      )

    // Closure: effects in body contribute to enclosing function. The closure's
    // own parameters are bound (as `BoundParam`) so calls to them aren't
    // mistaken for unresolved local calls.
    glance.Fn(arguments:, body: statements, ..) ->
      walk_scope(
        statements,
        context,
        bind_closure_params(env, arguments, statements),
      )

    // Block
    glance.Block(statements:, ..) -> walk_scope(statements, context, env)

    // Case expression
    glance.Case(subjects:, clauses:, ..) ->
      merge(
        fold_expressions(subjects, context, env),
        list.fold(clauses, empty(), fn(accumulated, clause) {
          merge(accumulated, extract_from_clause(clause, context, env))
        }),
      )

    // Tuple
    glance.Tuple(elements:, ..) -> fold_expressions(elements, context, env)

    // List
    glance.List(elements:, rest:, ..) ->
      merge_optional(
        fold_expressions(elements, context, env),
        rest,
        context,
        env,
      )

    // Negate
    glance.NegateInt(value:, ..) -> extract_from_expression(value, context, env)
    glance.NegateBool(value:, ..) ->
      extract_from_expression(value, context, env)

    // Record update: walk the base record and every updated field value
    // (a field item is absent only for shorthand `Rec(..base, field:)`).
    glance.RecordUpdate(
      location: span,
      module: module_alias,
      constructor:,
      record:,
      fields:,
    ) ->
      merge(
        update_construction(
          module_alias,
          constructor,
          fields,
          span,
          context,
          env,
        ),
        list.fold(
          fields,
          extract_from_expression(record, context, env),
          fn(accumulated, field) {
            merge_optional(accumulated, field.item, context, env)
          },
        ),
      )

    // Other field access (not a call — just traversing)
    glance.FieldAccess(container:, ..) ->
      extract_from_expression(container, context, env)

    // Tuple index
    glance.TupleIndex(tuple:, ..) ->
      extract_from_expression(tuple, context, env)

    // FnCapture: function reference with partial application
    glance.FnCapture(
      function: function_expression,
      arguments_before:,
      arguments_after:,
      ..,
    ) ->
      merge(
        extract_from_expression(function_expression, context, env),
        merge(
          extract_from_arguments(arguments_before, context, env),
          extract_from_arguments(arguments_after, context, env),
        ),
      )

    // Echo: a write to standard error, then the echoed value and the optional
    // `as` message.
    glance.Echo(location:, expression:, message:) ->
      ExtractResult(..empty(), echoes: [location])
      |> merge_optional(expression, context, env)
      |> merge_optional(message, context, env)

    // `panic`/`todo`: walk the optional `as` message expression.
    glance.Panic(message:, ..) -> merge_optional(empty(), message, context, env)
    glance.Todo(message:, ..) -> merge_optional(empty(), message, context, env)

    // Bit string: walk each segment's value and `size(…)` expressions.
    glance.BitString(segments:, ..) ->
      fold_expressions(segment_expressions(segments), context, env)

    // Leaf nodes (no sub-expressions that can carry effects)
    glance.Variable(..)
    | glance.Int(..)
    | glance.Float(..)
    | glance.String(..) -> empty()
  }
}

fn extract_pipe_target(
  expression: Expression,
  context: ImportContext,
  env: Env,
  pipe_args: List(CallArgument),
) -> ExtractResult {
  case expression {
    glance.FieldAccess(
      location: span,
      container: glance.Variable(receiver_span, alias),
      label: function_name,
    ) ->
      attach_pipe_args(
        resolve_qualified_call(
          CallSite(alias, function_name, span, span, receiver_span),
          context,
          env,
        ),
        span,
        pipe_args,
      )

    // A nested field access as a pipe target (`value |> o.inner.run`): the
    // receiver is a field-access chain or call result, not a bare variable, so
    // it resolves through its inferred type. The piped value is the sole
    // argument and the receiver is walked for its own effects.
    glance.FieldAccess(
      location: span,
      container: receiver,
      label: function_name,
    ) ->
      merge_with_args(
        resolve_nested_field_call(
          receiver,
          function_name,
          span,
          receiver.location,
          span,
          context,
          env,
        ),
        extract_from_expression(receiver, context, env),
        span,
        pipe_args,
      )

    glance.Variable(location: span, name:) ->
      attach_pipe_args(
        resolve_variable_call(name, span, span, context, env),
        span,
        pipe_args,
      )

    // `left |> right(args)` — the piped value is the first argument
    // and the explicit args shift up by one.
    glance.Call(
      location: span,
      function: glance.FieldAccess(
        location: access_span,
        container: glance.Variable(receiver_span, alias),
        label: function_name,
      ),
      arguments:,
    ) ->
      merge_with_args(
        resolve_qualified_call(
          CallSite(alias, function_name, access_span, span, receiver_span),
          context,
          env,
        ),
        extract_from_arguments(arguments, context, env),
        span,
        list.append(pipe_args, classify_arguments(arguments, context, env, 1)),
      )

    // `value |> o.inner.run(extra)` — nested field call with explicit args; the
    // piped value is the first argument and the explicit args shift up by one.
    glance.Call(
      location: span,
      function: glance.FieldAccess(
        location: access_span,
        container: receiver,
        label: function_name,
      ),
      arguments:,
    ) ->
      merge_with_args(
        resolve_nested_field_call(
          receiver,
          function_name,
          span,
          receiver.location,
          access_span,
          context,
          env,
        ),
        merge(
          extract_from_expression(receiver, context, env),
          extract_from_arguments(arguments, context, env),
        ),
        span,
        list.append(pipe_args, classify_arguments(arguments, context, env, 1)),
      )

    glance.Call(
      location: span,
      function: glance.Variable(location: at, name:),
      arguments:,
    ) ->
      merge_with_args(
        resolve_variable_call(name, at, span, context, env),
        extract_from_arguments(arguments, context, env),
        span,
        list.append(pipe_args, classify_arguments(arguments, context, env, 1)),
      )

    // A block pipe target (`x |> { let f = bar(); f }`): collect the block's
    // own statement effects and re-target the pipe at its tail expression, with
    // the block's `let`s in scope.
    glance.Block(statements:, ..) ->
      pipe_into_block(statements, context, env, pipe_args)

    // An inline closure or `case` of functions used as a pipe target
    // (`x |> fn(f) { f() }`, `x |> case c { _ -> a  _ -> b }`): the target is a
    // function applied to the piped value. Lift it to an operator and apply the
    // piped argument, rather than walking it as a value (which drops the body's
    // use of the piped value — an understatement).
    glance.Fn(location: span, ..) ->
      pipe_into_operator_value(expression, span, context, env, pipe_args)
    glance.Case(location: span, ..) ->
      pipe_into_operator_value(expression, span, context, env, pipe_args)

    // `value |> f(a, _, b)` — a function capture as the pipe target, which is
    // `f(a, value, b)`: the piped value takes the discard's position and the
    // explicit arguments keep theirs on either side of it.
    glance.FnCapture(
      location: span,
      label:,
      function: function_expression,
      arguments_before:,
      arguments_after:,
    ) -> {
      let discard = list.length(arguments_before)
      // The discard's own label rides with the piped value. Inserting it
      // unlabelled mis-binds a call site writing its labelled arguments in
      // another order than the callee declares them.
      let piped =
        list.map(pipe_args, fn(argument) {
          CallArgument(..argument, position: discard, label:)
        })
      let args =
        list.flatten([
          classify_arguments(arguments_before, context, env, 0),
          piped,
          classify_arguments(arguments_after, context, env, discard + 1),
        ])
      let arguments =
        merge(
          extract_from_arguments(arguments_before, context, env),
          extract_from_arguments(arguments_after, context, env),
        )
      piped_call(function_expression, span, context, env, arguments, args)
      |> result.lazy_unwrap(fn() {
        applied_expression(
          function_expression,
          arguments,
          args,
          span,
          context,
          env,
        )
      })
    }

    // `left |> callee(args)` with a callee no name or field access spells — a
    // producer's call, a block, a `case`. The compiler places the piped value
    // first where the callee takes one argument more than the call writes, and
    // otherwise applies the call's result to it. Which one is the callee's
    // type's to say: the call is applied as written, the application of its
    // result to the piped value is unresolved, and the arguments of the other
    // reading are kept beside them.
    glance.Call(location: span, function: callee, arguments:) ->
      merge(
        extract_expression_call(callee, arguments, span, context, env),
        ExtractResult(..empty(), unknown_apps: [span], piped_calls: [
          PipedCall(
            span:,
            callee: callee.location,
            function: case classify_expression(callee, context, env) {
              types.Closure(params:, ..) -> PipedClosure(list.length(params))
              LocalRef(name:, scope: types.ModuleDefinition) ->
                PipedFunction(name)
              FunctionRef(name:) -> PipedImport(name)
              LocalRef(scope: types.LexicalBinding(..), ..)
              | types.ReturnedOperator(..)
              | types.CallResult(..)
              | types.Choice(..)
              | ConstructorRef
              | types.ReceiverPath(..)
              | Constructed(..)
              | types.Updated(..)
              | types.Composite(..)
              | OtherExpression
              | types.Capture(..) -> PipedOther
            },
            written: list.length(arguments),
            inserted: list.append(
              pipe_args,
              classify_arguments(arguments, context, env, 1),
            ),
          ),
        ]),
      )

    // Any other shape — handle normally; no arg tracking.
    _ -> extract_from_expression(expression, context, env)
  }
}

// The callee half of a piped call, by the shape the target names: qualified
// (`x |> m.f(y)`), a nested field access (`x |> o.inner.run(y)`), or
// unqualified (`x |> f(y)`). `arguments` is the walk of the explicit
// arguments, and `args` the full argument list with the piped value already at
// its position — which is what differs between an ordinary pipe, where it
// leads, and a capture, where it takes the discard's place.
//
// `Error(Nil)` where the callee is none of the three, so each caller keeps its
// own fallback for a target that names nothing to key a call by.
fn piped_call(
  callee: Expression,
  span: glance.Span,
  context: ImportContext,
  env: Env,
  arguments: ExtractResult,
  args: List(CallArgument),
) -> Result(ExtractResult, Nil) {
  case callee {
    glance.FieldAccess(
      location: access_span,
      container: glance.Variable(receiver_span, alias),
      label: function_name,
    ) ->
      Ok(merge_with_args(
        resolve_qualified_call(
          CallSite(alias, function_name, access_span, span, receiver_span),
          context,
          env,
        ),
        arguments,
        span,
        args,
      ))

    glance.FieldAccess(
      location: access_span,
      container: receiver,
      label: function_name,
    ) ->
      Ok(merge_with_args(
        resolve_nested_field_call(
          receiver,
          function_name,
          span,
          receiver.location,
          access_span,
          context,
          env,
        ),
        merge(extract_from_expression(receiver, context, env), arguments),
        span,
        args,
      ))

    glance.Variable(location: at, name:) ->
      Ok(merge_with_args(
        resolve_variable_call(name, at, span, context, env),
        arguments,
        span,
        args,
      ))

    _ -> Error(Nil)
  }
}

// Pipe into a block: walk its leading statements (their effects + the `let`
// bindings they introduce), then re-dispatch the pipe at the block's tail
// expression. A block whose tail isn't a bare expression has no callee to
// attach the piped argument to, so it's walked without arg tracking.
fn pipe_into_block(
  statements: List(Statement),
  context: ImportContext,
  env: Env,
  pipe_args: List(CallArgument),
) -> ExtractResult {
  case list.reverse(statements) {
    [glance.Expression(tail), ..init_reversed] -> {
      let #(init_result, inner_env) =
        walk_scope_with_env(list.reverse(init_reversed), context, env)
      merge(
        init_result,
        extract_pipe_target(tail, context, inner_env, pipe_args),
      )
    }
    _ -> walk_scope(statements, context, env)
  }
}

// Pipe into an inline closure or `case`-of-functions. A closure target emits a
// `DirectPipeOp` so the checker lifts it to an operator and applies the piped
// value (recorded as argument 0 via `attach_pipe_args`). A `case` target is
// walked for its own effects — its subjects, a producer call in a branch — and
// each option makes the call its branch would make with the piped value. A
// target that isn't function-like (a `case` with a non-function branch) has
// nothing to apply, so it falls back to the normal value walk.
fn pipe_into_operator_value(
  expression: Expression,
  span: glance.Span,
  context: ImportContext,
  env: Env,
  pipe_args: List(CallArgument),
) -> ExtractResult {
  case classify_expression(expression, context, env) {
    types.Closure(params, captures, body) ->
      attach_pipe_args(
        closure_call(params, captures, body, span, CalledInPlace),
        span,
        pipe_args,
      )
    types.Choice(options) ->
      attach_pipe_args(
        merge(
          extract_from_expression(expression, context, env),
          called_options(
            option_calls(options, env),
            expression.location,
            span,
            CalledInPlace,
          ),
        ),
        span,
        pipe_args,
      )
    _ -> extract_from_expression(expression, context, env)
  }
}

// Apply an *expression-valued* callee — one that isn't a bare variable or a
// `module.fn` field access (those have dedicated branches above). The callee is
// always walked for its own effects (a `case` scrutinee, a block's leading
// statements, a producer call's body); since effects are sets, any overlap with
// the lifted application below is idempotent. The application itself is then
// modelled per the callee's classified shape so it isn't silently dropped:
//   - an inline closure is lifted to an operator and applied to the call's
//     arguments (`DirectPipeOp`);
//   - a `case`/`if` of functions makes, for each option, the call its branch
//     would make with the call's arguments;
//   - a call returning a function resolves the producer's returned operator and
//     applies it (`DirectOperatorCall`);
//   - a function/local reference reached through a block (`{ io.println }(x)`)
//     is a direct resolved/local call;
//   - a record constructor is pure (only the arguments matter);
//   - anything else is an opaque function value whose application is [Unknown].
fn extract_expression_call(
  callee: Expression,
  arguments: List(Field(Expression)),
  span: glance.Span,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  applied_expression(
    callee,
    extract_from_arguments(arguments, context, env),
    classify_arguments(arguments, context, env, 0),
    span,
    context,
    env,
  )
}

// `extract_expression_call` over arguments already walked (`arguments`) and
// classified (`call_args`), as a capture piped into places them.
fn applied_expression(
  callee: Expression,
  arguments: ExtractResult,
  call_args: List(CallArgument),
  span: glance.Span,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  let base = merge(extract_from_expression(callee, context, env), arguments)
  case classify_expression(callee, context, env) {
    types.Closure(params, captures, body) ->
      merge_with_args(
        base,
        closure_call(params, captures, body, span, CalledInPlace),
        span,
        call_args,
      )
    types.Choice(options) ->
      merge_with_args(
        base,
        called_options(
          option_calls(options, env),
          callee.location,
          span,
          CalledInPlace,
        ),
        span,
        call_args,
      )
    types.ReturnedOperator(producer, producer_args)
    | types.CallResult(producer, producer_args) ->
      merge_with_args(
        base,
        ExtractResult(..empty(), direct_ops: [
          types.DirectOperatorCall(
            producer,
            producer_args,
            span,
            callee.location,
          ),
        ]),
        span,
        call_args,
      )
    FunctionRef(name:) ->
      merge_with_args(
        base,
        ExtractResult(..empty(), resolved: [ResolvedCall(name, span)]),
        span,
        call_args,
      )
    LocalRef(name:, scope:) ->
      merge_with_args(
        base,
        ExtractResult(..empty(), local: [LocalCall(name, span, scope)]),
        span,
        call_args,
      )
    ConstructorRef -> base
    types.ReceiverPath(..)
    | Constructed(..)
    | types.Updated(..)
    | types.Composite(..)
    | OtherExpression
    | types.Capture(..) ->
      merge(base, ExtractResult(..empty(), unknown_apps: [span]))
  }
}

// A clause's names are bound by matching, not by an expression, so every one of
// them is opaque — and it is inserted before the body is walked, so a
// pattern-bound name shadows an enclosing parameter of the same name (`case r {
// Runner(..) as list -> list.map(..) }` names the clause's `list`, not the
// parameter). Left out, the body reads the outer binding and charges the field
// call against a value it does not name.
fn extract_from_clause(
  clause: Clause,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  let clause_env = clause_scope(clause, env)
  let body_result = extract_from_expression(clause.body, context, clause_env)
  case clause.guard {
    Some(guard) ->
      merge(body_result, extract_from_expression(guard, context, clause_env))
    None -> body_result
  }
}

// The scope a clause's guard and body are read in: `env` with every name its
// patterns bind, each opaque at its own pattern. Alternatives bind the same
// names; the last one's binder stands for them all.
fn clause_scope(clause: Clause, env: Env) -> Env {
  list.fold(clause.patterns, env, fn(acc, alternative) {
    list.fold(alternative, acc, fn(inner, pattern) {
      fold_pattern_names(pattern, inner, bind_opaque)
    })
  })
}

// Calling a `case` of functions
//
// A `case` whose options are all function-like, called with arguments, makes
// the call each option would make with the call written in its branch. The
// options are read in the scope of the `case`; the arguments are recorded once
// under the call's span, where every option's call reads them.

// Where a called closure's body is counted: at its `let`, so the call adds only
// what flows through its parameters, or at the call, which lifts it whole.
type ClosureCallSite {
  CalledAtLet
  CalledInPlace
}

// How calling each option reads, in the scope `env` of the `case` expression,
// each distinct call once. A choice holds no choice (see `alternatives`); one
// built elsewhere contributes its own options.
fn option_calls(options: List(ArgumentValue), env: Env) -> List(OptionCall) {
  list.flat_map(options, fn(option) {
    case option {
      LocalRef(name:, scope:) -> [local_option(name, scope, env)]
      FunctionRef(name:) -> [FunctionOption(name)]
      types.ReturnedOperator(callee, args) | types.CallResult(callee, args) -> [
        ProducerOption(callee, args),
      ]
      types.Closure(params, captures, body) -> [
        ClosureOption(params, captures, body),
      ]
      types.Choice(nested) -> option_calls(nested, env)
      ConstructorRef -> [SilentOption]
      types.ReceiverPath(..)
      | Constructed(..)
      | types.Updated(..)
      | types.Composite(..)
      | OtherExpression
      | types.Capture(..) -> [UnknownOption]
    }
  })
  |> distinct_calls
}

// `calls` with each call listed once, first occurrence kept, told apart by the
// written key of what it calls.
fn distinct_calls(calls: List(OptionCall)) -> List(OptionCall) {
  let #(kept, _seen) =
    list.fold(calls, #([], set.new()), fn(acc, call) {
      let #(kept, seen) = acc
      let key = call_key(call)
      case seen_key(seen, key) {
        True -> acc
        False -> #([call, ..kept], insert_key(seen, key))
      }
    })
  list.reverse(kept)
}

fn call_key(call: OptionCall) -> Result(List(KeyPart), Nil) {
  case call {
    LocalOption(name, scope) -> Ok([Tag(0), Name(name), scope_part(scope)])
    FunctionOption(name) -> Ok([Tag(1), Name(name.module), Name(name.function)])
    ProducerOption(callee, args) ->
      written_key(types.CallResult(callee, args))
      |> result.map(fn(key) { [Tag(2), ..key] })
    ClosureOption(params, captures, body) ->
      written_key(types.Closure(params, captures, body))
      |> result.map(fn(key) { [Tag(3), ..key] })
    SilentOption -> Ok([Tag(4)])
    UnknownOption -> Ok([Tag(5)])
  }
}

// A bare name in a branch, read as the branch named it: a parameter by its
// binder, a closure's own parameter called where the closure is walked inline
// silently (its application accounts for it), a name no binding covered by the
// module's own definitions.
fn local_option(name: String, scope: types.LocalScope, env: Env) -> OptionCall {
  case scope, env_get(env, name), env_binder(env, name) {
    types.LexicalBinding(binder:), Ok(BoundParam), Ok(current)
      if current == binder
    -> SilentOption
    types.LexicalBinding(..), _, _ | types.ModuleDefinition, _, _ ->
      LocalOption(name, scope)
  }
}

// The calls a call at `span` of a `case` of functions written at `at` makes,
// one per option.
fn called_options(
  calls: List(OptionCall),
  at: glance.Span,
  span: glance.Span,
  site: ClosureCallSite,
) -> ExtractResult {
  list.fold(calls, empty(), fn(accumulated, call) {
    merge(accumulated, called_option(call, at, span, site))
  })
}

fn called_option(
  call: OptionCall,
  at: glance.Span,
  span: glance.Span,
  site: ClosureCallSite,
) -> ExtractResult {
  case call {
    LocalOption(name:, scope:) ->
      ExtractResult(..empty(), local: [LocalCall(name, span, scope)])
    FunctionOption(name:) ->
      ExtractResult(..empty(), resolved: [ResolvedCall(name, span)])
    ProducerOption(callee:, args:) ->
      ExtractResult(..empty(), direct_ops: [
        types.DirectOperatorCall(callee, args, span, at),
      ])
    ClosureOption(params:, captures:, body:) ->
      closure_call(params, captures, body, span, site)
    SilentOption -> empty()
    UnknownOption -> ExtractResult(..empty(), unknown_apps: [span])
  }
}

// A closure called at `span`: a let-bound one adds what flows through its
// parameters, one called in place is lifted whole and applied.
fn closure_call(
  params: List(String),
  captures: List(types.Captured),
  body: List(glance.Statement),
  span: glance.Span,
  site: ClosureCallSite,
) -> ExtractResult {
  case site {
    CalledAtLet ->
      ExtractResult(..empty(), direct_closure_ops: [
        DirectClosureCall(params:, captures:, body:, span:),
      ])
    CalledInPlace ->
      ExtractResult(..empty(), direct_pipe_ops: [
        DirectPipeOp(params:, captures:, body:, span:),
      ])
  }
}

// Argument-value classification
//
// Classify an expression used as an argument or callee into an
// `ArgumentValue` shape (function ref, closure, choice, construction,
// receiver path), for operator lifting and call-site substitution.

// Build a CallArgument list from glance fields, starting at a given
// position offset (used by pipes to leave position 0 for the piped value).
fn classify_arguments(
  arguments: List(Field(Expression)),
  context: ImportContext,
  env: Env,
  position_offset: Int,
) -> List(CallArgument) {
  list.index_map(arguments, fn(field, i) {
    // A shorthand field (`f(resolver:)`) is sugar for `f(resolver: resolver)`,
    // so its value is the variable named by the label.
    let #(label, value, span) = case field {
      glance.LabelledField(label:, item:, ..) -> #(
        Some(label),
        classify_expression(item, context, env),
        item.location,
      )
      glance.ShorthandField(label:, location:) -> #(
        Some(label),
        classify_variable(label, context, env),
        location,
      )
      glance.UnlabelledField(item:) -> #(
        None,
        classify_expression(item, context, env),
        item.location,
      )
    }
    CallArgument(position: i + position_offset, label:, value:, span:)
  })
}

// What a capture calls: a binding in scope is code this module cannot name,
// so it is opaque; anything else classifies as an argument would.
fn capture_target(
  function: Expression,
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  case function {
    glance.Variable(_, name) ->
      case env_has(env, name) {
        True -> OtherExpression
        False -> classify_expression(function, context, env)
      }
    _ -> classify_expression(function, context, env)
  }
}

// Classify a bare variable reference by name: a constructor, then a lexical
// binding (scope wins over an unqualified import of the same name, so a
// parameter or `let` shadowing an import resolves to the binding), then an
// unqualified import, else an unresolved local reference.
fn classify_variable(
  name: String,
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  use <- bool.guard(when: is_constructor_name(name), return: ConstructorRef)
  case env_get(env, name), env_binder(env, name) {
    Ok(binding), Ok(binder) -> classify_local_binding(binding, name, binder)
    _, _ ->
      case dict.get(context.unqualified, name) {
        Ok(qualified_name) -> FunctionRef(name: qualified_name)
        Error(Nil) -> LocalRef(name:, scope: types.ModuleDefinition)
      }
  }
}

// Map a lexical binding to the argument value a bare reference to it denotes,
// `binder` the offset of the binding.
fn classify_local_binding(
  binding: LocalBinding,
  name: String,
  binder: Int,
) -> types.ArgumentValue {
  case binding {
    BoundFunctionRef(name: qualified) -> FunctionRef(name: qualified)
    // A let-bound closure resolves to the closure itself, so it can be lifted to
    // an operator at the use site.
    BoundClosure(params, captures, body) ->
      types.Closure(params, captures, body)
    // A let-bound branch resolves to its options, lifted and joined at the use
    // site.
    BoundChoice(options:, ..) -> types.Choice(options)
    // A let-bound producer call resolves to its returned operator at the use
    // site.
    BoundReturnedOperator(callee, args) -> types.ReturnedOperator(callee, args)
    // A let-bound construction/factory result resolves to its field wiring, so a
    // forwarded callee field var re-keys through it (`let o = make_options(r);
    // inner(o)` re-keys `o.resolver` onto `r`).
    BoundConstructor(fields:, components:, value_coverage:, ..) ->
      Constructed(fields:, components:, coverage: value_coverage)
    // A let-bound record-update overlay resolves to the overlay, so a later field
    // call or forwarding reads it field-selectively.
    BoundUpdated(base:, fields:, components:) ->
      types.Updated(base:, fields:, components:)
    // A let-bound literal resolves to its elements.
    BoundComposite(elements:) -> types.Composite(elements:)
    // A receiver-path or parameter alias resolves to its path, so a forwarded
    // field var re-keys onto the caller's receiver (`let o = config.options;
    // inner(o)` re-keys `o.resolver` onto `config.options.resolver`).
    BoundReceiverPath(path:, root:) ->
      types.ReceiverPath(path, types.LexicalBinding(root), None)
    // A parameter: a bare local reference to its binder, resolved against the
    // bound kept for that binder at the use site.
    BoundLocal | BoundParam ->
      LocalRef(name:, scope: types.LexicalBinding(binder))
    // An opaque value — a destructured, computed, or shadowed local. It is *not*
    // a bare `LocalRef`: a top-level function is never bound in the env, so a
    // `LocalRef` resolved by name would let an opaque local that happens to
    // shadow a same-module function borrow that function's effect (an
    // under-report). It stays untraceable.
    BoundOpaque -> OtherExpression
  }
}

// Reduce a record field's wired value to an opaque one when it is a closure's
// own parameter. Field resolution reads a `LocalRef` field value by name — as a
// same-module function when one shares the name, as the enclosing function's
// parameter otherwise — and a closure parameter is neither, so either reading
// borrows an effect the record does not store (an under-report). The closure's
// application site accounts for the parameter; the field itself stays
// untraceable.
fn field_value(value: ArgumentValue, env: Env) -> ArgumentValue {
  case value {
    LocalRef(name:, ..) ->
      case env_get(env, name) {
        Ok(BoundParam) -> OtherExpression
        Ok(BoundFunctionRef(..))
        | Ok(BoundConstructor(..))
        | Ok(BoundReceiverPath(..))
        | Ok(BoundLocal)
        | Ok(BoundClosure(..))
        | Ok(BoundChoice(..))
        | Ok(BoundReturnedOperator(..))
        | Ok(BoundUpdated(..))
        | Ok(BoundComposite(..))
        | Ok(BoundOpaque)
        | Error(Nil) -> value
      }
    FunctionRef(..)
    | ConstructorRef
    | types.Closure(..)
    | types.Choice(..)
    | types.ReturnedOperator(..)
    | types.CallResult(..)
    | types.ReceiverPath(..)
    | Constructed(..)
    | types.Updated(..)
    | types.Composite(..)
    | OtherExpression
    | types.Capture(..) -> value
  }
}

// Apply `field_value` to every field of a record wiring.
fn field_values(
  fields: Dict(String, ArgumentValue),
  env: Env,
) -> Dict(String, ArgumentValue) {
  dict.map_values(fields, fn(_label, value) { field_value(value, env) })
}

// Classify a single argument expression. Determines whether it's a
// function reference (qualified or unqualified import), a local
// identifier, a constructor (uppercase), or something else.
fn classify_expression(
  expression: Expression,
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  case expression {
    glance.FieldAccess(
      container: glance.Variable(_, alias),
      label: function_name,
      ..,
    ) ->
      case is_constructor_name(function_name), env_has(env, alias) {
        True, _ -> ConstructorRef
        // A binding in scope shadows the module alias it shares a name with,
        // as the compiler reads it.
        False, True -> receiver_path_value(expression, env)
        False, False ->
          case dict.get(context.aliases, alias) {
            Ok(module_path) ->
              FunctionRef(name: QualifiedName(module_path, function_name))
            // Not a module alias: a receiver path like `config.options`. Carried
            // as a path so the checker can forward field effects through it when
            // its root is a caller parameter.
            Error(Nil) -> receiver_path_value(expression, env)
          }
      }
    glance.Variable(_, name) -> classify_variable(name, context, env)
    // An inline closure argument: capture its parameter names and body so the
    // checker can lift it to an effect operator when it's passed to an operator
    // parameter. The bindings its body names are captured too, as they stand
    // here, so re-analysing the body resolves a captured name (`let suffix =
    // string.append`) to what it denotes here rather than `[Unknown]`.
    glance.Fn(arguments:, body:, ..) -> {
      let params =
        list.map(arguments, fn(parameter) {
          case parameter.name {
            glance.Named(name) -> name
            glance.Discarded(_) -> "_"
          }
        })
      types.Closure(
        params,
        captured_bindings(env, spelled_names(body), params),
        body,
      )
    }
    // A function capture `f(a, _, c)`: its target and the arguments it fixes.
    glance.FnCapture(
      location:,
      label:,
      function:,
      arguments_before:,
      arguments_after:,
    ) -> {
      let hole = list.length(arguments_before)
      let fixed =
        fixed_expressions(list.append(arguments_before, arguments_after))
      types.Capture(
        span: location,
        target: capture_target(function, context, env),
        hole:,
        label:,
        arguments: list.append(
          classify_arguments(arguments_before, context, env, 0),
          classify_arguments(arguments_after, context, env, hole + 1),
        ),
        evaluated: fixed,
        captures: captured_bindings(
          env,
          list.fold(fixed, set.new(), spelled_in),
          [],
        ),
      )
    }
    // A `case`/`if` whose every clause body is a bare function-like value is a
    // selection among known operators: capture them as a `Choice` so the checker
    // can lift and join them. Any non-function (or block) clause body, or no
    // clauses, makes the whole thing opaque.
    glance.Case(clauses:, ..) -> classify_case_options(clauses, context, env)
    // An inline constructor (`Options(resolver: resolver)`) or factory call
    // (`make_options(resolver)`) carries its field wiring so a callee
    // field-effect variable can forward through it.
    glance.Call(function: glance.Variable(_, name) as function, arguments:, ..) ->
      classify_constructor_or_factory(
        name,
        None,
        lookup_factory_bare(name, env, context),
        lookup_update_bare(name, env, context),
        function,
        arguments,
        context,
        env,
      )
    glance.Call(
      function: glance.FieldAccess(
        container: glance.Variable(_, alias),
        label: name,
        ..,
      ) as function,
      arguments:,
      ..,
    ) ->
      classify_constructor_or_factory(
        name,
        dict.get(context.aliases, alias) |> option.from_result,
        lookup_factory_qualified(alias, name, env, context),
        lookup_update_qualified(alias, name, env, context),
        function,
        arguments,
        context,
        env,
      )
    // A pipe desugars to a call with the piped value prepended; classify the
    // reconstructed call so a builder pipe (`default() |> with_resolver(r)`)
    // composes its overlay.
    glance.BinaryOperator(name: glance.Pipe, left:, right:, ..) ->
      case pipe_desugar(left, right) {
        Ok(call) -> classify_expression(call, context, env)
        Error(Nil) -> OtherExpression
      }
    // An inline record update (`Options(..base, resolver: r)`) is an overlay of
    // the base with the updated fields replaced.
    glance.RecordUpdate(record:, fields:, ..) ->
      classify_record_update(record, fields, context, env)
    // Any other call (not a constructor or known factory) is a *returned
    // operator* if that function returns a function — captured here, resolved at
    // the use site against the producer's inferred returned operator.
    glance.Call(function:, arguments:, ..) ->
      classify_call_producer(function, arguments, context, env)
    // A block evaluates to its tail expression: classify that, with the block's
    // own `let`s in scope. Lets `{ let f = io.println; f }` and a function/branch
    // body that ends in a block resolve instead of going opaque.
    glance.Block(statements:, ..) -> classify_block(statements, context, env)
    // A nested receiver path whose container is itself a field access
    // (`config.a.b`): carried as a path for field-effect forwarding.
    glance.FieldAccess(..) -> receiver_path_value(expression, env)
    // A list or tuple literal holds exactly its elements, and a list's spread
    // tail holds whatever that list holds.
    glance.List(elements:, rest:, ..) ->
      types.Composite(
        list.append(
          list.map(elements, expression_component(_, context, env)),
          case rest {
            Some(tail) -> [expression_component(tail, context, env)]
            None -> []
          },
        ),
      )
    glance.Tuple(elements:, ..) ->
      types.Composite(list.map(elements, expression_component(_, context, env)))
    // A scalar literal is a value with no component that could hold a function.
    glance.Int(..) | glance.Float(..) | glance.String(..) -> types.Composite([])
    _ -> OtherExpression
  }
}

// An inline call to a constructor or factory as an argument value. A
// constructor routes its arguments directly into the field wiring; a known
// factory routes them through its signature; anything else is a
// returned-operator producer. The wiring is carried as a `Constructed` so a
// callee field-effect variable can forward through it.
fn classify_constructor_or_factory(
  name: String,
  module: Option(String),
  factory: Result(FactorySignature, Nil),
  update: Result(UpdateSignature, Nil),
  function: Expression,
  arguments: List(Field(Expression)),
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  case is_constructor_name(name) {
    True -> constructed_value(name, module, arguments, context, env)
    False ->
      case factory, update {
        Ok(signature), _ ->
          factory_constructed_or_producer(
            signature,
            function,
            arguments,
            context,
            env,
          )
        // An update builder composes an `Updated` overlay of its base argument
        // with the wired fields replaced; falls back to the returned-operator
        // path when the base argument can't be routed.
        _, Ok(signature) ->
          update_constructed_or_producer(
            signature,
            function,
            arguments,
            context,
            env,
          )
        Error(Nil), Error(Nil) ->
          classify_call_producer(function, arguments, context, env)
      }
  }
}

// An update-builder call as an argument value: route the base argument and each
// updated field's argument through the signature into an `Updated` overlay.
// Falls back to the returned-operator path when the base argument is absent.
fn update_constructed_or_producer(
  signature: UpdateSignature,
  function: Expression,
  arguments: List(Field(Expression)),
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  let args = classify_arguments(arguments, context, env, 0)
  let by_argument = arguments_by_position(signature.param_labels, args)
  let by_position =
    dict.map_values(by_argument, fn(_position, arg) { arg.value })
  // Route the base and *every* updated field. If any position the signature
  // names doesn't match an argument of this call — an arity mismatch from a
  // signature that has skewed from the callee's source — widen to the plain-call
  // path rather than build a partial overlay whose missing updated field would
  // silently fall through to the base and under-report. A builder that writes a
  // field from a fixed value states no overlay for the same reason.
  let routed = {
    use <- bool.guard(
      when: signature.coverage == types.SomeFieldsFixed,
      return: Error(Nil),
    )
    use base <- result.try(dict.get(by_position, signature.base_param))
    use fields <- result.map(
      signature.fields
      |> dict.to_list()
      |> list.try_map(fn(entry) {
        let #(label, position) = entry
        dict.get(by_position, position)
        |> result.map(fn(value) { #(label, field_value(value, env)) })
      }),
    )
    let routed_positions = [
      signature.base_param,
      ..dict.values(signature.fields)
    ]
    types.Updated(
      base:,
      fields: dict.from_list(fields),
      components: by_argument
        |> dict.filter(fn(position, _arg) {
          list.contains(routed_positions, position)
        })
        |> dict.values
        |> argument_components(env),
    )
  }
  case routed {
    Ok(value) -> value
    Error(Nil) -> classify_call_producer(function, arguments, context, env)
  }
}

// Index a call's arguments by parameter position, resolving a labeled argument's
// position through the callee's parameter labels. Shared by factory and update
// routing.
fn args_by_position(
  param_labels: Dict(String, Int),
  args: List(CallArgument),
) -> Dict(Int, ArgumentValue) {
  arguments_by_position(param_labels, args)
  |> dict.map_values(fn(_position, arg) { arg.value })
}

// A call's arguments by parameter position, each kept whole.
fn arguments_by_position(
  param_labels: Dict(String, Int),
  args: List(CallArgument),
) -> Dict(Int, CallArgument) {
  list.fold(args, dict.new(), fn(acc, arg) {
    case arg.label {
      None -> dict.insert(acc, arg.position, arg)
      Some(label) ->
        case dict.get(param_labels, label) {
          Ok(position) -> dict.insert(acc, position, arg)
          Error(Nil) -> acc
        }
    }
  })
}

// Reconstruct the call a pipe desugars to: `left |> right` is `right(left, ..)`
// with `left` prepended as the first argument. `Error` when the right side isn't
// a call or a bare function reference (an `fn`-capture or other shape).
fn pipe_desugar(
  left: Expression,
  right: Expression,
) -> Result(Expression, Nil) {
  case right {
    glance.Call(location:, function:, arguments:) ->
      Ok(
        glance.Call(location, function, [
          glance.UnlabelledField(left),
          ..arguments
        ]),
      )
    glance.Variable(location:, ..) | glance.FieldAccess(location:, ..) ->
      Ok(glance.Call(location, right, [glance.UnlabelledField(left)]))
    _ -> Error(Nil)
  }
}

// The module a constructor named at a call site is defined in, resolved
// through the import context and never by name matching: an alias's target,
// this module's own custom types, or an unqualified import. `Error(Nil)` where
// the context places it nowhere — such a constructor names no type any check
// could own.
fn constructor_module(
  alias: Option(String),
  variant: String,
  context: ImportContext,
) -> Result(String, Nil) {
  case alias {
    Some(alias) -> dict.get(context.aliases, alias)
    None ->
      case defines_constructor(context, variant) {
        True -> Ok(context.module_path)
        False ->
          dict.get(context.unqualified, variant)
          |> result.map(fn(imported) { imported.module })
      }
  }
}

// The constructor `module` defines as `name`, as the definition built on the
// targets the body being read is built on states it.
fn declared_constructor(
  context: ImportContext,
  module: String,
  name: String,
) -> Result(types.Constructor, Nil) {
  types.constructor_on(context.constructors, module, name, context.targets)
}

// The constructor a body names `name`, through `alias` where it is
// qualified, resolved through the imports and the definition built on the
// body's targets.
pub fn resolved_constructor(
  context: ImportContext,
  alias: Option(String),
  name: String,
) -> Result(types.Constructor, Nil) {
  use module <- result.try(constructor_module(alias, name, context))
  declared_constructor(context, module, name)
}

// Whether the module being read defines a constructor named `name`.
fn defines_constructor(context: ImportContext, name: String) -> Bool {
  result.is_ok(declared_constructor(context, context.module_path, name))
}

// Construction sites
//
// Where the walked body builds a value of a custom type. The constructor is
// resolved to its defining module through the import context — never by name
// matching — because a field `check` names the module the type is defined in
// and a site that resolves to no module belongs to no check.

// A qualified construction (`handler.Handler(run: f)`). Not a constructor, or
// an alias the import context does not know, records nothing.
fn qualified_construction(
  alias: String,
  variant: String,
  arguments: List(Field(Expression)),
  span: glance.Span,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  use <- bool.guard(when: !is_constructor_name(variant), return: empty())
  case constructor_module(Some(alias), variant, context) {
    Ok(module) ->
      construction_result(
        module,
        variant,
        classify_constructor(variant, Some(module), arguments, context, env),
        span,
      )
    Error(Nil) -> empty()
  }
}

// An unqualified construction (`Handler(run: f)`), from this module's own
// custom types or from an unqualified import. A same-module constructor keeps
// its declared labels, so positional arguments route to their fields.
fn unqualified_construction(
  variant: String,
  arguments: List(Field(Expression)),
  span: glance.Span,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  use <- bool.guard(when: !is_constructor_name(variant), return: empty())
  case constructor_module(None, variant, context) {
    Ok(module) ->
      construction_result(
        module,
        variant,
        classify_constructor(variant, Some(module), arguments, context, env),
        span,
      )
    Error(Nil) -> empty()
  }
}

// A record update (`Handler(..base, run: g)`), qualified or not. Only the
// fields it writes are recorded.
fn update_construction(
  module_alias: Option(String),
  variant: String,
  fields: List(glance.RecordUpdateField(Expression)),
  span: glance.Span,
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  case constructor_module(module_alias, variant, context) {
    Error(Nil) -> empty()
    Ok(module) -> {
      let classified = classify_update_fields(fields, context, env)
      construction_result(
        module,
        variant,
        BoundConstructor(
          fields: update_wiring(classified),
          coverage: PartialConstruction,
          components: update_components(classified, env),
          value_coverage: types.PartialValue,
        ),
        span,
      )
    }
  }
}

// One construction record, from a constructor classification that routed at
// least one field. A construction routing none is not recorded: it wires
// nothing a field check could weigh.
fn construction_result(
  module: String,
  variant: String,
  classified: LocalBinding,
  span: glance.Span,
) -> ExtractResult {
  case classified {
    BoundConstructor(fields:, ..) ->
      case dict.is_empty(fields) {
        True -> empty()
        False ->
          ExtractResult(..empty(), constructions: [
            types.Construction(
              constructor: types.BuiltConstructor(module:, variant:),
              fields:,
              span:,
            ),
          ])
      }
    _ -> empty()
  }
}

// An inline record update (`Options(..base, resolver: r)`) as an argument value:
// classify the base and each updated field into an `Updated` overlay. A
// shorthand field (`resolver:`) is the variable named by the label. With no
// updated fields, the value is just the base.
fn classify_record_update(
  record: Expression,
  fields: List(glance.RecordUpdateField(Expression)),
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  let base = classify_expression(record, context, env)
  let classified = classify_update_fields(fields, context, env)
  let updated = update_wiring(classified)
  case dict.is_empty(updated) {
    True -> base
    False ->
      types.Updated(base:, fields: field_values(updated, env), components: [
        types.Component(span: record.location, value: field_value(base, env)),
        ..update_components(classified, env)
      ])
  }
}

// A span no expression is written at: a type lookup there finds nothing, and
// no reader takes it for a site — every value given it is a different one.
pub const no_site = glance.Span(start: -1, end: -1)

// Each field a record update writes, classified once, with where it is
// written. The shorthand form names a variable, written where the label is;
// the field carries no span of its own, so it takes `no_site`.
fn classify_update_fields(
  fields: List(glance.RecordUpdateField(Expression)),
  context: ImportContext,
  env: Env,
) -> List(#(String, ArgumentValue, glance.Span)) {
  list.map(fields, fn(field) {
    let span = case field.item {
      Some(item) -> item.location
      None -> no_site
    }
    #(field.label, record_update_field_value(field, context, env), span)
  })
}

// The fields a record update writes, by label.
fn update_wiring(
  classified: List(#(String, ArgumentValue, glance.Span)),
) -> Dict(String, ArgumentValue) {
  list.fold(classified, dict.new(), fn(acc, field) {
    dict.insert(acc, field.0, field.1)
  })
}

// The fields a record update writes, as components of the updated value.
fn update_components(
  classified: List(#(String, ArgumentValue, glance.Span)),
  env: Env,
) -> List(types.Component) {
  list.map(classified, fn(field) {
    types.Component(span: field.2, value: field_value(field.1, env))
  })
}

// The value a record-update field wires: its expression, or — for the shorthand
// form (`resolver:`) — the variable the label names.
fn record_update_field_value(
  field: glance.RecordUpdateField(Expression),
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  case field.item {
    Some(item) -> classify_expression(item, context, env)
    None -> classify_variable(field.label, context, env)
  }
}

// An inline constructor call as an argument value: reuse the constructor
// field-routing (labeled, positional, and cross-module declared labels) and
// carry the wiring as a `Constructed`. Opaque if no field could be routed.
fn constructed_value(
  type_name: String,
  module: Option(String),
  arguments: List(Field(Expression)),
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  case classify_constructor(type_name, module, arguments, context, env) {
    BoundConstructor(fields:, components:, value_coverage:, ..) ->
      Constructed(fields:, components:, coverage: value_coverage)
    _ -> OtherExpression
  }
}

// A factory call as an argument value: route its arguments through the factory
// signature into the constructed field wiring, carried as a `Constructed`. Falls
// back to the returned-operator path when no field could be routed.
fn factory_constructed_or_producer(
  signature: FactorySignature,
  function: Expression,
  arguments: List(Field(Expression)),
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  let args = classify_arguments(arguments, context, env, 0)
  let fields = route_factory_fields(signature, args, env)
  case dict.is_empty(fields) {
    True -> classify_call_producer(function, arguments, context, env)
    False ->
      Constructed(
        fields:,
        components: argument_components(args, env),
        coverage: signature.coverage,
      )
  }
}

// A field-access expression rooted at a bare identifier becomes a
// `ReceiverPath`; anything else (a computed receiver such as `make().field`)
// stays opaque, since `receiver_path` only bottoms out at a `Variable`.
fn receiver_path_value(
  expression: Expression,
  env: Env,
) -> types.ArgumentValue {
  case receiver_path(expression) {
    Some(path) ->
      types.ReceiverPath(
        path,
        local_scope(split_root(path).0, env),
        traced_field(path, env),
      )
    None -> OtherExpression
  }
}

// The value a receiver path selects, where its root is a let-bound
// construction or update that wired every field on the path.
fn traced_field(path: String, env: Env) -> Option(ArgumentValue) {
  case string.split(path, ".") {
    [root, field, ..rest] ->
      case env_get(env, root) {
        Ok(BoundConstructor(fields:, ..)) | Ok(BoundUpdated(fields:, ..)) ->
          dict.get(fields, field)
          |> option.from_result
          |> option.then(select_fields(_, rest))
        Ok(_) | Error(Nil) -> None
      }
    [_] | [] -> None
  }
}

fn select_fields(
  value: ArgumentValue,
  path: List(String),
) -> Option(ArgumentValue) {
  case path, value {
    [], _ -> Some(value)
    [field, ..rest], Constructed(fields:, ..)
    | [field, ..rest], types.Updated(fields:, ..)
    ->
      dict.get(fields, field)
      |> option.from_result
      |> option.then(select_fields(_, rest))
    [_, ..], _ -> None
  }
}

// Classify the value a block evaluates to — its tail expression, with the
// block's preceding `let`/`use` bindings threaded into scope. A block whose
// tail isn't a bare expression is opaque.
fn classify_block(
  statements: List(glance.Statement),
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  case block_tail(statements, context, env) {
    Some(#(tail, inner_env)) -> classify_expression(tail, context, inner_env)
    None -> OtherExpression
  }
}

// Classify a call's *callee* as the producer of a returned operator. When the
// callee is a function reference (cross-module) or a same-module bare name, the
// call is a `ReturnedOperator`; a constructor call or anything else is opaque.
fn classify_call_producer(
  function: glance.Expression,
  arguments: List(Field(Expression)),
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  let args = classify_arguments(arguments, context, env, 0)
  case classify_expression(function, context, env) {
    FunctionRef(name: callee) -> types.CallResult(callee, args)
    // A name no binding covers: `""` module is the resolved-on-demand sentinel
    // for the module's own function.
    LocalRef(name:, scope: types.ModuleDefinition) ->
      types.CallResult(QualifiedName("", name), args)
    LocalRef(scope: types.LexicalBinding(..), ..)
    | ConstructorRef
    | types.Closure(..)
    | types.Choice(..)
    | types.ReturnedOperator(..)
    | types.CallResult(..)
    | types.ReceiverPath(..)
    | Constructed(..)
    | types.Updated(..)
    | types.Composite(..)
    | OtherExpression
    | types.Capture(..) -> OtherExpression
  }
}

// Classify the clause bodies of a `case` as a `Choice` of function-like
// options, or `OtherExpression` if any body isn't a bare function/closure/
// branch (or there are no clauses).
fn classify_case_options(
  clauses: List(glance.Clause),
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  // Each branch beside the binding its body names, where it is a bare name a
  // binding covers: two branches naming one binding denote one value.
  let named =
    list.map(clauses, fn(clause) {
      let scope = clause_scope(clause, env)
      // A name beside its binder: a function's parameters share one binder,
      // and distinct bindings of one name never do.
      let binder = case clause.body {
        glance.Variable(name:, ..) ->
          env_binder(scope, name)
          |> result.map(fn(binder) { #(name, binder) })
          |> option.from_result
        _ -> None
      }
      #(binder, classify_expression(clause.body, context, scope))
    })
  let options = list.map(named, fn(option) { option.1 })
  // `LocalRef` is admitted: a same-module function resolves via the function
  // map at the use site, and a genuinely opaque local just lifts to `[Unknown]`
  // (sound). Only constructors and unclassifiable expressions disqualify a branch.
  let all_function_like =
    options != []
    && list.all(options, fn(option) {
      case option {
        FunctionRef(..)
        | LocalRef(..)
        | types.Closure(..)
        | types.Choice(..)
        | types.ReturnedOperator(..)
        | types.CallResult(..) -> True
        ConstructorRef
        | types.ReceiverPath(..)
        | Constructed(..)
        | types.Updated(..)
        | types.Composite(..)
        | OtherExpression
        | types.Capture(..) -> False
      }
    })
  case all_function_like {
    True -> types.Choice(alternatives(named))
    False -> OtherExpression
  }
}

// How many alternatives one choice keeps before what is left is an
// untraceable value.
const choice_budget = 1000

// The distinct alternatives of a `case`'s branches, first occurrence kept: a
// branch that is itself a choice contributes its alternatives, which are
// distinct already, so a choice never holds another and each alternative is
// listed once however many branches reach it. An alternative past the first
// `choice_budget` distinct ones makes the rest one untraceable value; one
// already kept is just kept.
fn alternatives(
  options: List(#(Option(#(String, Int)), ArgumentValue)),
) -> List(ArgumentValue) {
  let #(#(kept, _seen, _count), _binders) =
    list.fold(options, #(#([], set.new(), 0), set.new()), fn(acc, entry) {
      let #(acc, binders) = acc
      case entry {
        // A branch naming a binding an earlier branch named adds nothing,
        // however long the value's written key runs.
        #(Some(binder), option) ->
          case set.contains(binders, binder) {
            True -> #(acc, binders)
            False -> #(keep_branch(acc, option), set.insert(binders, binder))
          }
        #(None, option) -> #(keep_branch(acc, option), binders)
      }
    })
  list.reverse(kept)
}

fn keep_branch(
  acc: #(List(ArgumentValue), Set(List(KeyPart)), Int),
  option: ArgumentValue,
) -> #(List(ArgumentValue), Set(List(KeyPart)), Int) {
  case option {
    types.Choice(nested) -> list.fold(nested, acc, keep_alternative)
    _ -> keep_alternative(acc, option)
  }
}

// `leaf` beside the alternatives kept so far, where none of them is it; past
// `choice_budget` of them, one untraceable value in its place.
fn keep_alternative(
  acc: #(List(ArgumentValue), Set(List(KeyPart)), Int),
  leaf: ArgumentValue,
) -> #(List(ArgumentValue), Set(List(KeyPart)), Int) {
  let #(kept, seen, count) = acc
  let key = written_key(leaf)
  use <- bool.guard(when: seen_key(seen, key), return: acc)
  case count >= choice_budget {
    False -> #([leaf, ..kept], insert_key(seen, key), count + 1)
    True -> {
      let other = written_key(OtherExpression)
      use <- bool.guard(when: seen_key(seen, other), return: acc)
      #([OtherExpression, ..kept], insert_key(seen, other), count)
    }
  }
}

// What tells one value from another as it is written: each composite by the
// spans it was written at, each closure by its parameters, the start of its
// body and the binders it captures, and every value one holds by the same key.
// `Error` where the key would run past `key_budget` parts: such a value is
// told apart from every other.
type KeyPart {
  Tag(Int)
  Name(String)
  Offset(Int)
}

const key_budget = 256

fn written_key(value: ArgumentValue) -> Result(List(KeyPart), Nil) {
  value_parts(#([], key_budget), value)
  |> result.map(fn(acc) { list.reverse(acc.0) })
}

fn seen_key(seen: Set(List(KeyPart)), key: Result(List(KeyPart), Nil)) -> Bool {
  case key {
    Ok(key) -> set.contains(seen, key)
    Error(Nil) -> False
  }
}

fn insert_key(
  seen: Set(List(KeyPart)),
  key: Result(List(KeyPart), Nil),
) -> Set(List(KeyPart)) {
  case key {
    Ok(key) -> set.insert(seen, key)
    Error(Nil) -> seen
  }
}

fn emit(
  acc: #(List(KeyPart), Int),
  part: KeyPart,
) -> Result(#(List(KeyPart), Int), Nil) {
  case acc.1 {
    0 -> Error(Nil)
    left -> Ok(#([part, ..acc.0], left - 1))
  }
}

fn emit_all(
  acc: #(List(KeyPart), Int),
  parts: List(KeyPart),
) -> Result(#(List(KeyPart), Int), Nil) {
  list.try_fold(parts, acc, emit)
}

// Each of `items` after its count, by `parts_of`.
fn each_parts(
  acc: #(List(KeyPart), Int),
  items: List(a),
  parts_of: fn(#(List(KeyPart), Int), a) -> Result(#(List(KeyPart), Int), Nil),
) -> Result(#(List(KeyPart), Int), Nil) {
  use acc <- result.try(emit(acc, Offset(list.length(items))))
  list.try_fold(items, acc, parts_of)
}

fn value_parts(
  acc: #(List(KeyPart), Int),
  value: ArgumentValue,
) -> Result(#(List(KeyPart), Int), Nil) {
  case value {
    FunctionRef(name:) ->
      emit_all(acc, [Tag(0), Name(name.module), Name(name.function)])
    LocalRef(name:, scope:) ->
      emit_all(acc, [Tag(1), Name(name), scope_part(scope)])
    ConstructorRef -> emit(acc, Tag(2))
    types.Closure(params:, captures:, body:) -> {
      use acc <- result.try(emit_all(acc, [Tag(3), Offset(closure_site(body))]))
      use acc <- result.try(
        each_parts(acc, params, fn(acc, param) { emit(acc, Name(param)) }),
      )
      each_parts(acc, captures, captured_parts)
    }
    types.Choice(options:) -> {
      use acc <- result.try(emit(acc, Tag(4)))
      each_parts(acc, options, value_parts)
    }
    types.Capture(span:, target:, hole:, label:, arguments:, captures:, ..) -> {
      use acc <- result.try(
        emit_all(acc, [
          Tag(5),
          Offset(span.start),
          Offset(span.end),
          Offset(hole),
        ]),
      )
      use acc <- result.try(emit(acc, label_part(label)))
      use acc <- result.try(value_parts(acc, target))
      use acc <- result.try(each_parts(acc, arguments, argument_parts))
      each_parts(acc, captures, captured_parts)
    }
    types.ReturnedOperator(callee:, args:) -> {
      use acc <- result.try(
        emit_all(acc, [Tag(6), Name(callee.module), Name(callee.function)]),
      )
      each_parts(acc, args, argument_parts)
    }
    types.CallResult(callee:, args:) -> {
      use acc <- result.try(
        emit_all(acc, [Tag(7), Name(callee.module), Name(callee.function)]),
      )
      each_parts(acc, args, argument_parts)
    }
    types.ReceiverPath(path:, root:, wired:) -> {
      use acc <- result.try(
        emit_all(acc, [Tag(8), Name(path), scope_part(root)]),
      )
      case wired {
        Some(wired) -> {
          use acc <- result.try(emit(acc, Tag(1)))
          value_parts(acc, wired)
        }
        None -> emit(acc, Tag(0))
      }
    }
    Constructed(fields:, components:, coverage:) -> {
      use acc <- result.try(
        emit_all(acc, [
          Tag(9),
          Tag(case coverage {
            types.WholeValue -> 0
            types.PartialValue -> 1
          }),
        ]),
      )
      use acc <- result.try(fields_parts(acc, fields))
      each_parts(acc, components, component_parts)
    }
    types.Updated(base:, fields:, components:) -> {
      use acc <- result.try(emit(acc, Tag(10)))
      use acc <- result.try(value_parts(acc, base))
      use acc <- result.try(fields_parts(acc, fields))
      each_parts(acc, components, component_parts)
    }
    types.Composite(elements:) -> {
      use acc <- result.try(emit(acc, Tag(11)))
      each_parts(acc, elements, component_parts)
    }
    OtherExpression -> emit(acc, Tag(12))
  }
}

fn scope_part(scope: types.LocalScope) -> KeyPart {
  case scope {
    types.LexicalBinding(binder:) -> Offset(binder)
    types.ModuleDefinition -> Tag(-1)
  }
}

fn label_part(label: Option(String)) -> KeyPart {
  case label {
    Some(label) -> Name(label)
    None -> Tag(-1)
  }
}

fn captured_parts(
  acc: #(List(KeyPart), Int),
  captured: types.Captured,
) -> Result(#(List(KeyPart), Int), Nil) {
  use acc <- result.try(
    emit_all(acc, [Name(captured.name), Offset(captured.binder)]),
  )
  value_parts(acc, captured.value)
}

fn argument_parts(
  acc: #(List(KeyPart), Int),
  argument: types.CallArgument,
) -> Result(#(List(KeyPart), Int), Nil) {
  use acc <- result.try(
    emit_all(acc, [
      Offset(argument.position),
      label_part(argument.label),
      Offset(argument.span.start),
      Offset(argument.span.end),
    ]),
  )
  value_parts(acc, argument.value)
}

fn component_parts(
  acc: #(List(KeyPart), Int),
  component: types.Component,
) -> Result(#(List(KeyPart), Int), Nil) {
  use acc <- result.try(
    emit_all(acc, [Offset(component.span.start), Offset(component.span.end)]),
  )
  value_parts(acc, component.value)
}

fn fields_parts(
  acc: #(List(KeyPart), Int),
  fields: Dict(String, ArgumentValue),
) -> Result(#(List(KeyPart), Int), Nil) {
  dict.to_list(fields)
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> each_parts(acc, _, fn(acc, field) {
    use acc <- result.try(emit(acc, Name(field.0)))
    value_parts(acc, field.1)
  })
}

// Return provenance
//
// Trace what a function returns back to its parameters — passthroughs,
// parameter-rooted paths, constructors rebuilt from parameters, joins over
// branches — with a fixpoint for direct self-recursion.

// The value a function evaluates to, for returned-operator inference: the tail
// expression classified in the scope in effect at it — the parameters and the
// body's prior bindings — so a returned closure or capture reaches what its
// body names. `Error` when the body's tail isn't a bare expression.
pub fn return_value(
  function: glance.Function,
  context: ImportContext,
) -> Result(ArgumentValue, Nil) {
  case list.reverse(function.body) {
    [glance.Expression(tail), ..init_reversed] -> {
      let env = pre_tail_env(list.reverse(init_reversed), function, context)
      Ok(classify_expression(tail, context, env))
    }
    _ -> Error(Nil)
  }
}

// The return-value provenance of a function: resolve its tail expression with
// parameters and prior `let`s in scope, then match the result's root against the
// parameter list and fold it into a `ReturnProvenance`. Multi-statement bodies
// are walked for their `let`s so a `let x = config.options  x` body resolves like
// the inline form. Anything not a direct parameter-rooted tail shape is `Opaque`.
pub fn return_provenance(
  function: glance.Function,
  context: ImportContext,
) -> types.ReturnProvenance {
  let positions = param_position_map(function)
  let scope =
    ModuleScope(module: context.module_path, functions: context.functions)
  case return_tail_value(function, context) {
    Ok(value) ->
      case contains_self_call(value, function.name) {
        True -> recursive_provenance(value, function.name, positions, scope)
        False -> provenance_of_value(value, positions, scope)
      }
    Error(Nil) -> types.Opaque
  }
}

// The function body's tail value, resolved with its parameters seeded and its
// prior `let`s threaded. `Error` when the body's tail isn't a bare expression.
fn return_tail_value(
  function: glance.Function,
  context: ImportContext,
) -> Result(ArgumentValue, Nil) {
  case list.reverse(function.body) {
    [glance.Expression(tail), ..init_reversed] -> {
      let env = pre_tail_env(list.reverse(init_reversed), function, context)
      Ok(classify_return_tail(tail, context, env))
    }
    _ -> Error(Nil)
  }
}

// Classify a return tail. Mirrors `classify_expression` except a `case` folds
// into a `Choice` over every branch's classification — including parameter-rooted
// paths and rebuilt constructors — because `provenance_of_value` traces those
// branch shapes. `classify_case_options` gates them out for the *called*
// computed-receiver path (a path or a record isn't callable), so return
// provenance folds the branches itself. Nested branch cases fold the same way.
fn classify_return_tail(
  tail: Expression,
  context: ImportContext,
  env: Env,
) -> types.ArgumentValue {
  case tail {
    glance.Case(clauses:, ..) ->
      types.Choice(
        list.map(clauses, fn(clause) {
          classify_return_tail(clause.body, context, clause_scope(clause, env))
        }),
      )
    _ -> classify_expression(tail, context, env)
  }
}

// The module a provenance is being folded in: its path plus its top-level
// function names. A summary outlives the module it was folded in — a consumer
// reads it from the knowledge base while checking its *own* module — so a
// same-module function wired into a field is qualified with `module` at fold
// time rather than kept as a bare name the consumer would re-resolve against
// itself.
type ModuleScope {
  ModuleScope(module: String, functions: Set(String))
}

// Fold a classified tail value into a `ReturnProvenance` by matching its root
// against the parameter positions. Only a bare parameter, a parameter-rooted
// receiver path, or a constructor rebuilt entirely from parameter-rooted fields
// is traceable; every other shape is `Opaque`.
fn provenance_of_value(
  value: ArgumentValue,
  positions: Dict(#(String, Int), Int),
  scope: ModuleScope,
) -> types.ReturnProvenance {
  case value {
    Constructed(fields:, ..) -> build_provenance(fields, positions, scope)
    LocalRef(..) | types.ReceiverPath(..) ->
      case param_rooted(value, positions) {
        Ok(#(position, Some(tail))) -> types.Path(position, tail)
        Ok(#(position, None)) -> types.Passthrough(position)
        Error(Nil) -> types.Opaque
      }
    // A `case`/`if` whose branches are all function-like values is a `Choice`;
    // fold each branch to a provenance and join them. Any untraceable branch
    // (its provenance `Opaque`) widens the whole join to `Opaque`.
    types.Choice(options) -> join_provenance(options, positions, scope)
    // A record-update tail is captured at the call site as an overlay via the
    // function's update signature, not through return provenance, so folding it
    // here would be redundant — it stays `Opaque`.
    FunctionRef(..)
    | ConstructorRef
    | types.Closure(..)
    | types.ReturnedOperator(..)
    | types.CallResult(..)
    | types.Updated(..)
    | types.Composite(..)
    | OtherExpression
    | types.Capture(..) -> types.Opaque
  }
}

// Fold a `Choice`'s branch values into a `Join` provenance. An empty choice, or
// any branch that is untraceable (`Opaque`), makes the whole join `Opaque`.
fn join_provenance(
  options: List(ArgumentValue),
  positions: Dict(#(String, Int), Int),
  scope: ModuleScope,
) -> types.ReturnProvenance {
  let branches = list.map(options, provenance_of_value(_, positions, scope))
  normalize_provenance(types.Join(branches))
}

// A direct self-call widens naively (a return that is itself a call is `Opaque`),
// so a function whose tail recurses through a parameter would lose the passthrough.
// The recursion fixpoint recovers it: start the recursive call at bottom (an
// unreached branch, dropped from a join), then re-fold the tail, grounding each
// self-call through the current provenance estimate until it stabilises. A
// tail-recursive passthrough converges to `Passthrough`; anything that fails to
// converge inside the fuel bound widens to `Opaque`, so an unmodelled cycle stays
// sound. Only *direct* self-recursion is traced; mutual recursion is a foreign
// call and stays `Opaque`.
const recursion_fuel = 6

// Whether a return value is, or (through a `Choice`) contains, a direct call to
// the enclosing function — the `""` module is the same-module sentinel.
fn contains_self_call(value: ArgumentValue, self_name: String) -> Bool {
  case value {
    types.CallResult(callee, _) ->
      callee.module == "" && callee.function == self_name
    types.Choice(options) -> list.any(options, contains_self_call(_, self_name))
    _ -> False
  }
}

fn recursive_provenance(
  value: ArgumentValue,
  self_name: String,
  positions: Dict(#(String, Int), Int),
  scope: ModuleScope,
) -> types.ReturnProvenance {
  recursion_fixpoint(value, self_name, positions, scope, None, recursion_fuel)
}

// Kleene iteration from bottom (`None`). Each step re-folds the tail against the
// current estimate; a fixed point is the provenance, exhausted fuel widens to
// `Opaque`.
fn recursion_fixpoint(
  value: ArgumentValue,
  self_name: String,
  positions: Dict(#(String, Int), Int),
  scope: ModuleScope,
  current: Option(types.ReturnProvenance),
  fuel: Int,
) -> types.ReturnProvenance {
  case fuel <= 0 {
    True -> types.Opaque
    False -> {
      let next = eval_recursive(value, self_name, positions, scope, current)
      case next == current {
        True -> option.unwrap(current, types.Opaque)
        False ->
          recursion_fixpoint(value, self_name, positions, scope, next, fuel - 1)
      }
    }
  }
}

// Fold a tail value into a provenance estimate: a self-call grounds the current
// estimate through its arguments (bottom while the estimate is `None`), a
// `Choice` joins its reached branches (dropping bottom ones), and any other value
// folds directly. `None` is bottom — an unreached branch.
fn eval_recursive(
  value: ArgumentValue,
  self_name: String,
  positions: Dict(#(String, Int), Int),
  scope: ModuleScope,
  current: Option(types.ReturnProvenance),
) -> Option(types.ReturnProvenance) {
  case value {
    types.CallResult(callee, args) ->
      case callee.module == "" && callee.function == self_name {
        True -> option.map(current, ground_recursive(_, args, positions, scope))
        False -> Some(provenance_of_value(value, positions, scope))
      }
    types.Choice(options) -> {
      let reached =
        list.filter_map(options, fn(option) {
          eval_recursive(option, self_name, positions, scope, current)
          |> option.to_result(Nil)
        })
      case reached {
        [] -> None
        _ -> Some(normalize_provenance(types.Join(reached)))
      }
    }
    _ -> Some(provenance_of_value(value, positions, scope))
  }
}

// Ground a candidate provenance through a self-call's arguments, yielding the
// provenance in the caller's own parameter frame: a `Passthrough` folds the
// argument at that position, a `Path` folds it extended by the tail, a `Join`
// grounds every branch. A `Build` through recursion isn't modelled, so it widens.
fn ground_recursive(
  provenance: types.ReturnProvenance,
  args: List(CallArgument),
  positions: Dict(#(String, Int), Int),
  scope: ModuleScope,
) -> types.ReturnProvenance {
  case provenance {
    types.Passthrough(position) ->
      case arg_value_at_position(args, position) {
        Ok(value) -> provenance_of_value(value, positions, scope)
        Error(Nil) -> types.Opaque
      }
    types.Path(position, tail) ->
      case arg_value_at_position(args, position) {
        Ok(value) ->
          provenance_of_value(extend_path(value, tail), positions, scope)
        Error(Nil) -> types.Opaque
      }
    types.Join(branches) ->
      normalize_provenance(
        types.Join(
          list.map(branches, ground_recursive(_, args, positions, scope)),
        ),
      )
    types.Build(_) -> types.Opaque
    types.Opaque -> types.Opaque
  }
}

// Flatten and dedupe a `Join`: nested joins are spliced in, an `Opaque` branch
// widens the whole join, and a join of one distinct branch collapses to it. Keeps
// the fixpoint from growing an ever-deeper join and never converging.
fn normalize_provenance(
  provenance: types.ReturnProvenance,
) -> types.ReturnProvenance {
  case provenance {
    types.Join(branches) -> {
      let flat =
        list.flat_map(branches, fn(branch) {
          case normalize_provenance(branch) {
            types.Join(inner) -> inner
            other -> [other]
          }
        })
      case list.any(flat, fn(branch) { branch == types.Opaque }) {
        True -> types.Opaque
        False ->
          case list.unique(flat) {
            [] -> types.Opaque
            [single] -> single
            unique -> types.Join(unique)
          }
      }
    }
    _ -> provenance
  }
}

// The value of the positional argument at `position`, or `Error` when absent (a
// labelled or missing argument isn't grounded here).
fn arg_value_at_position(
  args: List(CallArgument),
  position: Int,
) -> Result(ArgumentValue, Nil) {
  list.find(args, fn(arg) { arg.position == position && arg.label == None })
  |> result.map(fn(arg) { arg.value })
}

// Extend a parameter-rooted value by a dotted field tail, so a `Path` grounds a
// receiver path onto the argument. Any non-path value can't be extended.
fn extend_path(value: ArgumentValue, tail: String) -> ArgumentValue {
  case value {
    LocalRef(name:, scope:) ->
      types.ReceiverPath(name <> "." <> tail, scope, None)
    types.ReceiverPath(path:, root:, ..) ->
      types.ReceiverPath(path <> "." <> tail, root, None)
    _ -> OtherExpression
  }
}

// The parameter position a value is rooted at, with any receiver-path tail: a
// bare parameter reference is `#(i, None)`, a parameter-rooted receiver path
// `#(i, Some(tail))`. `Error` for any other shape or a root that isn't a
// parameter.
fn param_rooted(
  value: ArgumentValue,
  positions: Dict(#(String, Int), Int),
) -> Result(#(Int, Option(String)), Nil) {
  case value {
    LocalRef(name:, scope: types.LexicalBinding(binder:)) ->
      dict.get(positions, #(name, binder))
      |> result.map(fn(position) { #(position, None) })
    types.ReceiverPath(path:, root: types.LexicalBinding(binder:), ..) -> {
      let #(root, tail) = split_root(path)
      dict.get(positions, #(root, binder))
      |> result.map(fn(position) { #(position, tail) })
    }
    LocalRef(scope: types.ModuleDefinition, ..)
    | types.ReceiverPath(root: types.ModuleDefinition, ..)
    | FunctionRef(..)
    | ConstructorRef
    | types.Closure(..)
    | types.Choice(..)
    | types.ReturnedOperator(..)
    | types.CallResult(..)
    | Constructed(..)
    | types.Updated(..)
    | types.Composite(..)
    | OtherExpression
    | types.Capture(..) -> Error(Nil)
  }
}

// Fold a constructor's field wiring into a `Build` provenance, keeping every
// parameter-rooted field and dropping the rest. A field wired to something
// untraceable (a literal default, a computed value) is simply absent from the
// summary — forwarding a field that isn't there fails to re-key and widens that
// field to `[Unknown]`, so dropping it never under-reports, while a smart
// constructor's fn-typed field still forwards alongside its literal defaults. The
// whole summary is `Opaque` only when no field is parameter-rooted.
fn build_provenance(
  fields: Dict(String, ArgumentValue),
  positions: Dict(#(String, Int), Int),
  scope: ModuleScope,
) -> types.ReturnProvenance {
  let built =
    dict.fold(fields, dict.new(), fn(accumulator, label, value) {
      case field_provenance_of_value(value, positions, scope) {
        types.FieldOpaque -> accumulator
        provenance -> dict.insert(accumulator, label, provenance)
      }
    })
  case dict.is_empty(built) {
    True -> types.Opaque
    False -> types.Build(built)
  }
}

// Fold a single constructor field's wired value into a `FieldProvenance`. A
// parameter-rooted value is a `FieldParam`/`FieldPath`; a concrete value wired
// at the construction site (a function reference, same-module function, closure,
// or nested construction/call) is a `FieldValue`, so a later field call on the
// returned record resolves it per receiver; anything else is `FieldOpaque`.
fn field_provenance_of_value(
  value: ArgumentValue,
  positions: Dict(#(String, Int), Int),
  scope: ModuleScope,
) -> types.FieldProvenance {
  case param_rooted(value, positions) {
    Ok(#(position, Some(tail))) -> types.FieldPath(position, tail)
    Ok(#(position, None)) -> types.FieldParam(position)
    Error(Nil) ->
      case value {
        FunctionRef(..)
        | types.Closure(..)
        | types.ReturnedOperator(..)
        | types.CallResult(..)
        | Constructed(..) -> types.FieldValue(value)
        // A bare identifier is traceable only when it names a same-module
        // function (`Logger(emit: my_logger)`); a destructured or otherwise
        // opaque local of the same shape stays `FieldOpaque`. The name is
        // qualified with the defining module so a consumer reading this summary
        // resolves the producer's function, not a same-named one of its own.
        LocalRef(name:, scope: types.ModuleDefinition) ->
          case set.contains(scope.functions, name) {
            True ->
              types.FieldValue(qualified_field_function(scope.module, name))
            False -> types.FieldOpaque
          }
        LocalRef(scope: types.LexicalBinding(..), ..) -> types.FieldOpaque
        ConstructorRef
        | types.Choice(..)
        | types.ReceiverPath(..)
        | types.Updated(..)
        | types.Composite(..)
        | OtherExpression
        | types.Capture(..) -> types.FieldOpaque
      }
  }
}

// A same-module function captured into a constructor field, qualified with the
// module that defines it so the reference survives being read from another
// module. An empty module path (a synthetic test module) has nothing to qualify
// with, so the bare reference is kept and resolves module-locally as before.
fn qualified_field_function(module: String, name: String) -> ArgumentValue {
  case module {
    "" -> LocalRef(name, types.ModuleDefinition)
    _ -> FunctionRef(types.QualifiedName(module:, function: name))
  }
}

// Summaries other modules read

// How many values one exported field value keeps before what is left is
// opaque.
const export_budget = 1000

// A provenance as another module reads it. Every value it keeps holds only
// what that module can resolve without this one's scope: a name no binding
// covered is this module's function, qualified; a binding's name, a closure or
// capture body, a receiver path, a literal and an update are opaque; a
// construction keeps its field wiring but not its components, whose spans are
// this module's; a call keeps its callee, qualified, and its arguments' values
// at a span no expression is written at.
pub fn exported_provenance(
  provenance: types.ReturnProvenance,
  context: ImportContext,
) -> types.ReturnProvenance {
  let scope =
    ModuleScope(module: context.module_path, functions: context.functions)
  case provenance {
    types.Build(fields) ->
      types.Build(
        dict.map_values(fields, fn(_label, field) {
          case field {
            types.FieldValue(value) ->
              types.FieldValue(exported_value(value, scope, export_budget).0)
            types.FieldParam(..) | types.FieldPath(..) | types.FieldOpaque ->
              field
          }
        }),
      )
    types.Join(branches) ->
      types.Join(list.map(branches, exported_provenance(_, context)))
    types.Passthrough(..) | types.Path(..) | types.Opaque -> provenance
  }
}

// `value` as another module reads it, and the budget left after it. A value
// past the budget is opaque.
fn exported_value(
  value: ArgumentValue,
  scope: ModuleScope,
  budget: Int,
) -> #(ArgumentValue, Int) {
  use <- bool.guard(when: budget <= 0, return: #(OtherExpression, budget))
  let budget = budget - 1
  case value {
    FunctionRef(..) | ConstructorRef | OtherExpression -> #(value, budget)
    LocalRef(name:, scope: types.ModuleDefinition) ->
      case set.contains(scope.functions, name) {
        True -> #(qualified_field_function(scope.module, name), budget)
        False -> #(OtherExpression, budget)
      }
    LocalRef(scope: types.LexicalBinding(..), ..)
    | types.Closure(..)
    | types.Capture(..)
    | types.ReceiverPath(wired: None, ..)
    | types.Updated(..)
    | types.Composite(..) -> #(OtherExpression, budget)
    types.ReceiverPath(wired: Some(traced), ..) ->
      exported_value(traced, scope, budget)
    types.Choice(options) -> {
      let #(budget, options) =
        list.map_fold(options, budget, fn(budget, option) {
          let #(exported, budget) = exported_value(option, scope, budget)
          #(budget, exported)
        })
      #(types.Choice(options), budget)
    }
    types.CallResult(callee, args) -> {
      let #(args, budget) = exported_arguments(args, scope, budget)
      #(types.CallResult(exported_callee(callee, scope), args), budget)
    }
    types.ReturnedOperator(callee, args) -> {
      let #(args, budget) = exported_arguments(args, scope, budget)
      #(types.ReturnedOperator(exported_callee(callee, scope), args), budget)
    }
    Constructed(fields:, ..) -> {
      let #(budget, fields) =
        dict.fold(fields, #(budget, dict.new()), fn(acc, label, field) {
          let #(budget, fields) = acc
          let #(exported, budget) = exported_value(field, scope, budget)
          #(budget, dict.insert(fields, label, exported))
        })
      #(
        Constructed(fields:, components: [], coverage: types.PartialValue),
        budget,
      )
    }
  }
}

fn exported_arguments(
  args: List(CallArgument),
  scope: ModuleScope,
  budget: Int,
) -> #(List(CallArgument), Int) {
  let #(budget, args) =
    list.map_fold(args, budget, fn(budget, arg) {
      let #(value, budget) = exported_value(arg.value, scope, budget)
      #(budget, CallArgument(..arg, value:, span: no_site))
    })
  #(args, budget)
}

// A producer named by a call, as another module names it: this module's own
// function qualified with the module.
fn exported_callee(callee: QualifiedName, scope: ModuleScope) -> QualifiedName {
  case callee.module, scope.module {
    "", "" -> callee
    "", module -> QualifiedName(module:, function: callee.function)
    _, _ -> callee
  }
}

// Split a dotted path into its root segment and the remaining tail (`None` when
// the path is a single segment).
fn split_root(path: String) -> #(String, Option(String)) {
  case string.split_once(path, ".") {
    Ok(#(root, rest)) -> #(root, Some(rest))
    Error(Nil) -> #(path, None)
  }
}

// Result assembly
//
// Build and combine `ExtractResult`s: span-keyed call-argument recording,
// sub-expression folds, and the empty/merge pair every walk reduces through.

// The `call_args` key for a call: its full `#(span start, span end)`. The full
// span — not just the start — is the key because an immediate application
// (`make(io.println)()`) nests two calls that share a start but differ in end.
// Readers (the checker) must derive the key the same way, so both go through
// this one function.
pub fn span_key(span: glance.Span) -> #(Int, Int) {
  #(span.start, span.end)
}

// Record a pipe target's argument list against its call span. Used
// by the two pipe-target shapes (`|> foo.bar` and `|> bar`) that
// don't go through `merge_with_args`.
fn attach_pipe_args(
  base: ExtractResult,
  span: glance.Span,
  pipe_args: List(CallArgument),
) -> ExtractResult {
  ExtractResult(
    ..base,
    call_args: dict.insert(base.call_args, span_key(span), pipe_args),
  )
}

// Merge an extraction result with a call's sub-expression walk, and
// record the call's argument list keyed by its full span.
fn merge_with_args(
  call_result: ExtractResult,
  inner: ExtractResult,
  span: glance.Span,
  args: List(CallArgument),
) -> ExtractResult {
  let merged = merge(call_result, inner)
  ExtractResult(
    ..merged,
    call_args: dict.insert(merged.call_args, span_key(span), args),
  )
}

fn extract_from_arguments(
  arguments: List(Field(Expression)),
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  list.fold(arguments, empty(), fn(accumulated, field) {
    let expression = case field {
      glance.LabelledField(item:, ..) -> Some(item)
      glance.ShorthandField(..) -> None
      glance.UnlabelledField(item:) -> Some(item)
    }
    case expression {
      Some(inner) ->
        merge(accumulated, extract_from_expression(inner, context, env))
      None -> accumulated
    }
  })
}

fn fold_expressions(
  expressions: List(Expression),
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  list.fold(expressions, empty(), fn(accumulated, expression) {
    merge(accumulated, extract_from_expression(expression, context, env))
  })
}

fn merge_optional(
  base: ExtractResult,
  optional_expression: Option(Expression),
  context: ImportContext,
  env: Env,
) -> ExtractResult {
  case optional_expression {
    Some(expression) ->
      merge(base, extract_from_expression(expression, context, env))
    None -> base
  }
}

fn empty() -> ExtractResult {
  ExtractResult(
    resolved: [],
    local: [],
    field: [],
    direct_ops: [],
    direct_pipe_ops: [],
    direct_closure_ops: [],
    unknown_apps: [],
    echoes: [],
    piped_calls: [],
    call_args: dict.new(),
    constructions: [],
    ambiguous: [],
  )
}

fn merge(left: ExtractResult, right: ExtractResult) -> ExtractResult {
  ExtractResult(
    resolved: list.append(left.resolved, right.resolved),
    local: list.append(left.local, right.local),
    field: list.append(left.field, right.field),
    direct_ops: list.append(left.direct_ops, right.direct_ops),
    direct_pipe_ops: list.append(left.direct_pipe_ops, right.direct_pipe_ops),
    direct_closure_ops: list.append(
      left.direct_closure_ops,
      right.direct_closure_ops,
    ),
    unknown_apps: list.append(left.unknown_apps, right.unknown_apps),
    echoes: list.append(left.echoes, right.echoes),
    piped_calls: list.append(left.piped_calls, right.piped_calls),
    call_args: dict.merge(left.call_args, right.call_args),
    constructions: list.append(left.constructions, right.constructions),
    ambiguous: list.append(left.ambiguous, right.ambiguous),
  )
}
