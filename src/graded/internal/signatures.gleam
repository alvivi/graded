// Glance-backed signature registry.
//
// Parses Gleam source with glance to learn which function parameters
// are themselves function-typed. This powers call-site effect
// substitution and auto-inference of polymorphic signatures: knowing a
// parameter's type is `fn(...) -> ...` lets graded bind an effect
// variable at the definition site and substitute the caller's
// concrete argument at each call site.
//
// Project modules are parsed during `run_infer` / `run`; dependency
// modules are parsed from `build/packages/<dep>/src/` on demand.

import glance.{type Definition, type Function, type Module, FunctionType}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import graded/internal/config
import graded/internal/extract
import graded/internal/typedefs
import graded/internal/types.{type QualifiedName, QualifiedName}
import simplifile

// Registry
//
// The registry itself: what a ParameterInfo records, and the queries the
// checker runs against it — which of a callee's parameters are fn-typed or
// operators, in what order, and where their callbacks sit.

// One parameter of a function's signature.
//
// `label` is the Gleam argument label (e.g. `by` in `fn foo(by name: X)`).
// `name` is the in-body parameter name when we have source access via
// glance (`None` when the info was loaded from `gleam export
// package-interface` JSON, which doesn't expose in-body names).
//
// Auto-inferred param bounds key off the in-body name (because it's
// what appears at call sites in the body), so matching at a call site
// tries `name` before `label`.
pub type ParameterInfo {
  ParameterInfo(
    position: Int,
    label: Option(String),
    name: Option(String),
    is_fn_typed: Bool,
    // Whether the parameter carries a type annotation at all. An unannotated
    // one is the girard-typed case — nothing in the source says what it is, so
    // a bound naming it is the only evidence it is a callback. An annotated
    // parameter that is not `fn(..)` plainly is not one.
    is_annotated: Bool,
    // True when the parameter is *second-order* — its own type takes a
    // function (`fn(fn(..) -> _) -> _`). Calls to it are effect-operator
    // applications, and arguments bound to it are lifted to operators.
    // Equivalent to `callback_positions != []`.
    is_operator: Bool,
    // For an operator parameter, the argument indices (within its own type's
    // argument list) that are themselves function-typed — its callbacks, in
    // order. Empty for first-order parameters. Lets the call site curry an
    // argument's abstraction over exactly the right positions.
    callback_positions: List(Int),
    // The declared type, resolved in the defining module's scope, where the
    // signature was read from source with one. What tells a parameter that
    // holds functions from one that is a function, through any alias.
    annotation: Option(types.TypeExpr),
  )
}

// Maps qualified function names to their parameter signatures.
//
// Only populated for functions whose signatures are known — anything
// parsed successfully from project or dependency source. Functions
// absent from the registry fall back to glance-AST inspection at the
// definition site, or are treated as opaque at call sites.
pub type SignatureRegistry {
  SignatureRegistry(
    signatures: Dict(QualifiedName, List(ParameterInfo)),
    // Signatures held only for which of a function's parameters are
    // callbacks: what a declaration without bounds charges a callback
    // argument through. No other lookup reads them.
    callback_signatures: Dict(QualifiedName, List(ParameterInfo)),
    // What each function's written return type says of the function it
    // returns, where it is one.
    returns: Dict(QualifiedName, Returned),
    // Every custom type and alias of the run, for the questions a signature's
    // declared types are asked: is it a function, can it hold one.
    types: typedefs.TypeRegistry,
    // Whether each of those types is a function, solved once for them.
    kinds: typedefs.Kinds,
    // What each of those types can hold, solved once for the run's container
    // policy.
    shapes: typedefs.Shapes,
  )
}

// What a written type says of where a function's callbacks sit.
pub type Placement {
  // Every argument's type decided: the positions of the functions.
  Placed(positions: List(Int))
  // An argument whose type the module's own definitions cannot decide, or
  // two `@target` variants that disagree.
  Undecided
}

// What a written return type says of the function it returns: where its
// callbacks sit, how many parameters it takes and their types, read in the
// module's scope on the targets the function is built on, where every variant
// says the same.
pub type Returned {
  Returned(
    placement: Placement,
    arity: Option(Int),
    parameters: Option(List(types.TypeExpr)),
  )
}

// The registry with the run's type definitions beside its signatures, their
// shapes not yet solved.
pub fn with_types(
  registry: SignatureRegistry,
  types: typedefs.TypeRegistry,
) -> SignatureRegistry {
  SignatureRegistry(
    ..registry,
    types:,
    kinds: typedefs.kinds(types),
    shapes: typedefs.no_shapes(),
  )
}

// The registry with what each of its types can hold, solved once under the
// run's container policy.
pub fn with_shapes(
  registry: SignatureRegistry,
  containers: typedefs.Containers,
) -> SignatureRegistry {
  SignatureRegistry(
    ..registry,
    shapes: typedefs.shapes(registry.types, containers),
  )
}

// An empty registry — nothing known about any function's parameters.
pub fn empty() -> SignatureRegistry {
  SignatureRegistry(
    signatures: dict.new(),
    callback_signatures: dict.new(),
    returns: dict.new(),
    types: typedefs.empty(),
    kinds: typedefs.no_kinds(),
    shapes: typedefs.no_shapes(),
  )
}

// The registry with the signatures of the functions `modules` define held
// only for their callback parameters.
pub fn without_modules(
  registry: SignatureRegistry,
  modules: Set(String),
) -> SignatureRegistry {
  use <- bool.guard(when: set.is_empty(modules), return: registry)
  let #(held, kept) =
    dict.to_list(registry.signatures)
    |> list.partition(fn(entry) { set.contains(modules, { entry.0 }.module) })
  SignatureRegistry(
    ..registry,
    signatures: dict.from_list(kept),
    callback_signatures: dict.merge(
      registry.callback_signatures,
      dict.from_list(held),
    ),
    returns: dict.filter(registry.returns, fn(name, _) {
      !set.contains(modules, name.module)
    }),
  )
}

// Merge two registries. On key conflict, `b` wins (so later-loaded
// interfaces override earlier ones — useful when the project's own
// interface is loaded after dependency interfaces).
pub fn merge(a: SignatureRegistry, b: SignatureRegistry) -> SignatureRegistry {
  let types = typedefs.merge(a.types, b.types)
  SignatureRegistry(
    signatures: dict.merge(a.signatures, b.signatures),
    callback_signatures: dict.merge(
      a.callback_signatures,
      b.callback_signatures,
    ),
    returns: dict.merge(a.returns, b.returns),
    types:,
    // Solved for `a`'s types, they still answer when `b` brings none.
    kinds: case typedefs.is_empty(b.types) {
      True -> a.kinds
      False -> typedefs.kinds(types)
    },
    shapes: case typedefs.is_empty(b.types) {
      True -> a.shapes
      False -> typedefs.no_shapes()
    },
  )
}

// A function's parameter signatures for the charge a declaration without
// bounds levies on its callback arguments: those held for that alone
// included.
pub fn lookup_callbacks(
  registry: SignatureRegistry,
  name: QualifiedName,
) -> Option(List(ParameterInfo)) {
  case lookup(registry, name) {
    Some(params) -> Some(params)
    None -> option.from_result(dict.get(registry.callback_signatures, name))
  }
}

// What a function's written return type says of the callback positions of
// the function it returns; `None` where no return type is written or it is
// not a function.
pub fn lookup_returned(
  registry: SignatureRegistry,
  name: QualifiedName,
) -> Option(Placement) {
  dict.get(registry.returns, name)
  |> option.from_result
  |> option.map(fn(returned) { returned.placement })
}

// How many parameters the function a function's written return type names
// takes; `None` where no return type says.
pub fn lookup_returned_arity(
  registry: SignatureRegistry,
  name: QualifiedName,
) -> Option(Int) {
  dict.get(registry.returns, name)
  |> option.from_result
  |> option.then(fn(returned) { returned.arity })
}

// The positions of the function `name` returns whose written type reads as a
// function, the aliases it names followed wherever they are defined.
pub fn returned_function_positions(
  registry: SignatureRegistry,
  name: QualifiedName,
) -> List(Int) {
  case dict.get(registry.returns, name) {
    Ok(Returned(parameters: Some(parameters), ..)) ->
      list.index_map(parameters, fn(parameter, index) { #(parameter, index) })
      |> list.filter_map(fn(entry) {
        case typedefs.function_kind(entry.0, registry.kinds) {
          typedefs.IsFunction(..) -> Ok(entry.1)
          typedefs.NotFunction | typedefs.UnresolvedFunctionKind -> Error(Nil)
        }
      })
    Ok(Returned(parameters: None, ..)) | Error(Nil) -> []
  }
}

// Look up a function's parameter signatures.
pub fn lookup(
  registry: SignatureRegistry,
  name: QualifiedName,
) -> Option(List(ParameterInfo)) {
  case dict.get(registry.signatures, name) {
    Ok(params) -> Some(params)
    Error(Nil) -> None
  }
}

// The parameter of a known signature a bound's name names: by in-body name,
// then by label.
pub fn parameter_named(
  params: List(ParameterInfo),
  param_name: String,
) -> Option(ParameterInfo) {
  let by_name =
    list.find(params, fn(p) { p.name == Some(param_name) })
    |> option.from_result
  use <- option.lazy_or(by_name)
  list.find(params, fn(p) { p.label == Some(param_name) })
  |> option.from_result
}

// Names of a function's fn-typed parameters. Returns an empty set if
// the function isn't in the registry (conservative: "we don't know").
// Prefers the argument label (canonical for cross-module calls), falling
// back to the in-body name when no label is declared. `param_info`
// matches by either, so both forms round-trip.
pub fn fn_typed_param_names(
  registry: SignatureRegistry,
  name: QualifiedName,
) -> Set(String) {
  case lookup(registry, name) {
    None -> set.new()
    Some(params) ->
      params
      |> list.filter(fn(p) { p.is_fn_typed })
      |> list.filter_map(fn(p) {
        option.to_result(option.or(p.label, p.name), Nil)
      })
      |> set.from_list()
  }
}

// One callback parameter position of a function, as a lifted operator binds it.
// `position` is the parameter's index in the function's own parameter list.
pub type CallbackSlot {
  // A callback the canonical readers name; its binder is that name.
  NamedSlot(position: Int, name: String)
  // A callback whose annotation is provably a function but which the canonical
  // readers give no name — a discarded parameter, and on the registry's side an
  // unlabelled one. Only a binder is ever built from it: never a bound, never a
  // seeded variable.
  NamelessSlot(position: Int)
}

// The slots a use site binds when it supplies callback arguments at
// `positions`: every named slot, and a nameless one only where the use site
// supplies an argument at its position. The body never reads a nameless
// binder, so one the use site does not supply would only take the argument
// meant for the next binder, or stay unapplied.
pub fn supplied_slots(
  slots: List(CallbackSlot),
  positions: List(Int),
) -> List(CallbackSlot) {
  list.filter(slots, fn(slot) {
    case slot {
      NamedSlot(..) -> True
      NamelessSlot(position:) -> list.contains(positions, position)
    }
  })
}

// The names of the named slots, in order: the canonical callback set.
pub fn slot_names(slots: List(CallbackSlot)) -> List(String) {
  list.filter_map(slots, fn(slot) {
    case slot {
      NamedSlot(name:, ..) -> Ok(name)
      NamelessSlot(..) -> Error(Nil)
    }
  })
}

// A callee's callback slots from the registry, **in declaration order** —
// needed to curry an operator argument's abstraction so its binders line up
// with the application spine. A fn-typed parameter is named by its label, then
// its in-body name, and is nameless with neither. A parameter named in
// `bound_names` counts as fn-typed too — a running fallback's girard-typed
// callback carries no `fn(...)` annotation for the registry to see, and exists
// only as the bound recorded beside its settled summary — and any parameter a
// bound names is named by the matched bound name (in-body name preferred),
// since that is the variable the recorded term holds free — a labeled fallback
// callback included, whose label would otherwise name the binder. Empty when
// the callee isn't in the registry.
pub fn callback_slots(
  registry: SignatureRegistry,
  name: QualifiedName,
  bound_names: Set(String),
) -> List(CallbackSlot) {
  case lookup(registry, name) {
    None -> []
    Some(params) ->
      params
      |> by_position()
      |> list.filter_map(fn(p) {
        // The bound-name match wins for a syntactically fn-typed parameter
        // too: a labeled fallback callback (`with action:`) records its bound
        // — and states its settled term — over the in-body name, so a binder
        // named after the label would leave the term's variable free.
        let bound =
          [p.name, p.label]
          |> list.filter_map(option.to_result(_, Nil))
          |> list.find(set.contains(bound_names, _))
        // And only where the parameter could be a callback at all: fn-typed,
        // or unannotated, which is the girard-typed case the registry never
        // sees a type for. A bound that merely shares a name with an annotated
        // non-function parameter is a coincidence, and binding it would give
        // the operator one binder too many — an arity the application spine
        // cannot match, which goes stuck and collapses to `[Unknown]`.
        let could_be_callback = p.is_fn_typed || !p.is_annotated
        let own_name = option.or(p.label, p.name)
        case bound, could_be_callback, p.is_fn_typed {
          Ok(name), True, _ -> Ok(NamedSlot(p.position, name))
          Ok(_), False, _ -> Error(Nil)
          Error(Nil), _, True ->
            case own_name {
              Some(name) -> Ok(NamedSlot(p.position, name))
              None -> Ok(NamelessSlot(p.position))
            }
          Error(Nil), _, False -> Error(Nil)
        }
      })
  }
}

// Every registry entry's fn-typed parameter names, in position order, keyed by
// the function they belong to. Entries with no fn-typed parameter are dropped,
// so a key here is a function that takes a callback.
//
// The in-body name leads and the label is the fallback — the reverse of
// `fn_typed_param_names`' preference, and deliberately so. These names are
// synthesized into the callback share a boundless declaration charges, and the
// bounds recorded beside it; a recorded fallback summary states its own bounds
// over in-body names, and `ordered_callback_param_names` binds over them too.
// Naming the label instead would leave one channel's variable free of the
// other's binder for every labeled callback.
//
// Strictly `is_fn_typed`, where `callback_slots` also counts an unannotated
// parameter its bound list names. That function is *binding* an
// operator whose term already holds the variable; this one is deciding whether
// to put a variable there at all, and an unannotated parameter is no evidence
// of a callback — synthesizing one per girard-typed parameter would charge a
// share for every argument a declared function takes.
pub fn callback_param_names(
  registry: SignatureRegistry,
) -> Dict(QualifiedName, List(String)) {
  use acc, name, params <- dict.fold(registry.signatures, dict.new())
  let callbacks =
    params
    |> list.filter(fn(p) { p.is_fn_typed })
    |> by_position()
    |> list.filter_map(fn(p) {
      option.to_result(option.or(p.name, p.label), Nil)
    })
  case callbacks {
    [] -> acc
    _ -> dict.insert(acc, name, callbacks)
  }
}

// A parameter list in declaration order. `from_glance_module` already builds
// one that way, so this is a defence rather than a repair — but every reader
// that depends on the order states that dependence through this one function,
// so two of them cannot come to different orders.
fn by_position(params: List(ParameterInfo)) -> List(ParameterInfo) {
  list.sort(params, fn(a, b) { int.compare(a.position, b.position) })
}

// Glance AST to SignatureRegistry
//
// Builds registry entries from parsed modules, so both project and dependency
// signatures come from one construction path.

// A source file read and parsed.
pub fn parse_source_file(gleam_path: String) -> Result(Module, Nil) {
  use source <- result.try(result.replace_error(
    simplifile.read(gleam_path),
    Nil,
  ))
  result.replace_error(glance.module(source), Nil)
}

// Build a SignatureRegistry from a parsed project module. Used during
// `run_infer` / `run` to give the checker position information for
// every function in the project — which powers positional argument
// matching at polymorphic call sites.
//
// Parameter types are read through the module's own type aliases, so
// `run: Action` with `type Action = fn() -> Nil` registers as the callback it
// is.
pub fn from_glance_module(
  module_path: String,
  module: Module,
) -> SignatureRegistry {
  from_glance_module_on(module_path, module, types.every_target())
}

// `from_glance_module` for a module read on `targets`: a type written through a
// name its imports bind once per target is read through the import built on the
// targets the function is built on.
pub fn from_glance_module_on(
  module_path: String,
  module: Module,
  targets: Set(String),
) -> SignatureRegistry {
  let alias_map = typedefs.type_alias_map(module.type_aliases)
  let scope = case extract.binds_an_import_name_per_target(module) {
    False -> {
      let scope = typedefs.module_scope_on(module_path, module, targets)
      fn(_definition) { scope }
    }
    True -> fn(definition) {
      typedefs.module_scope_on(
        module_path,
        module,
        extract.compiled_targets(definition, targets),
      )
    }
  }
  let shared = local_types_on(module, targets)
  let returns =
    list.fold(module.functions, dict.new(), fn(acc, definition) {
      let name =
        QualifiedName(module: module_path, function: definition.definition.name)
      let built = extract.compiled_targets(definition, targets)
      let local = case built == targets {
        True -> shared
        False -> local_types_on(module, built)
      }
      case
        option.then(definition.definition.return, written_return(
          _,
          local,
          scope(definition),
        ))
      {
        Some(returned) ->
          dict.upsert(acc, name, fn(existing) {
            case existing {
              Some(earlier) -> agreed_returns(earlier, returned)
              None -> returned
            }
          })
        None -> acc
      }
    })
  let signatures =
    list.fold(module.functions, dict.new(), fn(acc, definition) {
      let parameters =
        parameter_infos(
          definition.definition,
          alias_map,
          Some(scope(definition)),
        )
      dict.upsert(
        acc,
        QualifiedName(module: module_path, function: definition.definition.name),
        fn(existing) {
          case existing {
            Some(earlier) -> agreed_parameters(earlier, parameters)
            None -> parameters
          }
        },
      )
    })
  SignatureRegistry(
    signatures:,
    callback_signatures: dict.new(),
    returns:,
    types: typedefs.empty(),
    kinds: typedefs.no_kinds(),
    shapes: typedefs.no_shapes(),
  )
}

// A module's own type names as `targets` build them: each alias by what it
// spells, and the custom types.
type LocalTypes {
  LocalTypes(
    aliases: Dict(String, glance.Type),
    // Each alias's generic parameters, where every definition built here
    // names the same ones.
    parameters: Dict(String, List(String)),
    customs: Set(String),
  )
}

fn local_types_on(module: Module, targets: Set(String)) -> LocalTypes {
  let built = fn(definition: Definition(a)) {
    !set.is_empty(extract.compiled_targets(definition, targets))
  }
  let aliases = list.filter(module.type_aliases, built)
  LocalTypes(
    aliases: typedefs.type_alias_map(aliases),
    parameters: list.fold(aliases, dict.new(), fn(acc, definition) {
      let glance.TypeAlias(name:, parameters:, ..) = definition.definition
      case dict.get(acc, name) {
        Ok(earlier) if earlier != parameters -> dict.insert(acc, name, [])
        Ok(_) | Error(Nil) -> dict.insert(acc, name, parameters)
      }
    }),
    customs: list.filter(module.custom_types, built)
      |> list.map(fn(definition) { definition.definition.name })
      |> set.from_list,
  )
}

// What two `@target` variants' return types say together: each part where
// both say the same, else an undecided placement and no arity.
fn agreed_returns(earlier: Returned, later: Returned) -> Returned {
  Returned(
    placement: case earlier.placement == later.placement {
      True -> later.placement
      False -> Undecided
    },
    arity: case earlier.arity == later.arity {
      True -> later.arity
      False -> None
    },
    parameters: case earlier.parameters == later.parameters {
      True -> later.parameters
      False -> None
    },
  )
}

// What a written return type says of the function it returns, its names read
// through `local` and its parameters' types resolved in `scope`; `None` where
// it is not a function.
fn written_return(
  type_: glance.Type,
  local: LocalTypes,
  scope: typedefs.ModuleScope,
) -> Option(Returned) {
  case written_kind(type_, local, set.new()) {
    WrittenFunction(parameters:, seen:) ->
      list.index_map(parameters, fn(parameter, index) {
        case written_kind(parameter, local, seen) {
          WrittenFunction(..) -> Ok(Some(index))
          WrittenValue -> Ok(None)
          WrittenUndecided -> Error(Nil)
        }
      })
      |> result.all
      |> result.map(fn(positions) { Placed(option.values(positions)) })
      |> result.unwrap(Undecided)
      |> Returned(
        arity: Some(list.length(parameters)),
        parameters: Some(list.map(parameters, typedefs.resolve_in(scope, _))),
      )
      |> Some
    WrittenValue -> None
    WrittenUndecided ->
      Some(Returned(placement: Undecided, arity: None, parameters: None))
  }
}

// A written type as the module's own definitions read it.
type WrittenKind {
  // A function type, and the aliases followed to reach it.
  WrittenFunction(parameters: List(glance.Type), seen: Set(String))
  // A tuple, a prelude type, or a custom type the module builds.
  WrittenValue
  // A type variable, a hole, an imported name, or one no definition built
  // here places.
  WrittenUndecided
}

// A written type as `local` reads it, past the aliases `seen` already
// followed.
fn written_kind(
  type_: glance.Type,
  local: LocalTypes,
  seen: Set(String),
) -> WrittenKind {
  let #(type_, seen) = written_alias(type_, local, seen)
  case type_ {
    glance.FunctionType(parameters:, ..) -> WrittenFunction(parameters:, seen:)
    glance.TupleType(..) -> WrittenValue
    glance.NamedType(name:, module: None, ..) ->
      case set.contains(local.customs, name) || typedefs.is_prelude_type(name) {
        True -> WrittenValue
        False -> WrittenUndecided
      }
    glance.NamedType(module: Some(_), ..)
    | glance.VariableType(..)
    | glance.HoleType(..) -> WrittenUndecided
  }
}

// A written type with module-local aliases followed as far as they go, each
// alias's generic parameters read as the arguments it is written with, and
// the aliases followed. An alias a cycle closes on, or one written with more
// or fewer arguments than it has parameters, is its own answer.
fn written_alias(
  type_: glance.Type,
  local: LocalTypes,
  seen: Set(String),
) -> #(glance.Type, Set(String)) {
  case type_ {
    glance.NamedType(name:, module: None, parameters: arguments, ..) ->
      case set.contains(seen, name), dict.get(local.aliases, name) {
        False, Ok(aliased) ->
          case
            dict.get(local.parameters, name)
            |> result.unwrap([])
            |> list.strict_zip(arguments)
          {
            Ok(bound) ->
              written_alias(
                written_substituted(aliased, dict.from_list(bound)),
                local,
                set.insert(seen, name),
              )
            Error(Nil) -> #(type_, seen)
          }
        True, _ | False, Error(Nil) -> #(type_, seen)
      }
    glance.NamedType(..)
    | glance.TupleType(..)
    | glance.FunctionType(..)
    | glance.VariableType(..)
    | glance.HoleType(..) -> #(type_, seen)
  }
}

// A written type with each variable `bound` names read as its type.
fn written_substituted(
  type_: glance.Type,
  bound: Dict(String, glance.Type),
) -> glance.Type {
  let each = list.map(_, written_substituted(_, bound))
  case type_ {
    glance.VariableType(name:, ..) ->
      dict.get(bound, name) |> result.unwrap(type_)
    glance.NamedType(location:, name:, module:, parameters:) ->
      glance.NamedType(location:, name:, module:, parameters: each(parameters))
    glance.TupleType(location:, elements:) ->
      glance.TupleType(location:, elements: each(elements))
    glance.FunctionType(location:, parameters:, return:) ->
      glance.FunctionType(
        location:,
        parameters: each(parameters),
        return: written_substituted(return, bound),
      )
    glance.HoleType(..) -> type_
  }
}

// The parameters of two `@target` variants of one function: each one's
// declared type kept where both declare the same, and read as a function only
// where both are. Variants taking different counts keep the later's positions
// with neither.
fn agreed_parameters(
  earlier: List(ParameterInfo),
  later: List(ParameterInfo),
) -> List(ParameterInfo) {
  case list.strict_zip(earlier, later) {
    Ok(pairs) ->
      list.map(pairs, fn(pair) {
        let #(earlier, later) = pair
        ParameterInfo(
          ..later,
          is_fn_typed: earlier.is_fn_typed && later.is_fn_typed,
          annotation: case earlier.annotation == later.annotation {
            True -> later.annotation
            False -> None
          },
        )
      })
    Error(Nil) ->
      list.map(later, fn(parameter) {
        ParameterInfo(..parameter, is_fn_typed: False, annotation: None)
      })
  }
}

// A registry holding one function, against an alias map handed in. The
// synthetic same-module registries build a `glance.Module` around a single
// definition and have no `type_aliases` list to carry the module's aliases,
// so they state the map directly and reach the same resolution
// `from_glance_module` performs.
pub fn from_single_function(
  module_path: String,
  definition: Definition(Function),
  alias_map: Dict(String, glance.Type),
) -> SignatureRegistry {
  SignatureRegistry(
    signatures: dict.from_list([
      #(
        QualifiedName(module: module_path, function: definition.definition.name),
        parameter_infos(definition.definition, alias_map, None),
      ),
    ]),
    callback_signatures: dict.new(),
    returns: dict.new(),
    types: typedefs.empty(),
    kinds: typedefs.no_kinds(),
    shapes: typedefs.no_shapes(),
  )
}

// One function's parameters as registry entries, in declaration order.
fn parameter_infos(
  function: Function,
  alias_map: Dict(String, glance.Type),
  scope: Option(typedefs.ModuleScope),
) -> List(ParameterInfo) {
  list.index_map(function.parameters, fn(param, i) {
    let resolved =
      param.type_
      |> option.then(fn(type_) {
        typedefs.resolve_function_type(type_, alias_map) |> option.from_result
      })
    let callback_positions = case resolved {
      Some(FunctionType(_, param_types, _)) ->
        typedefs.fn_typed_argument_positions(param_types, alias_map)
      _ -> []
    }
    ParameterInfo(
      position: i,
      label: param.label,
      name: assignment_name(param.name),
      is_fn_typed: option.is_some(resolved),
      is_annotated: option.is_some(param.type_),
      is_operator: callback_positions != [],
      callback_positions:,
      annotation: case scope, param.type_ {
        Some(scope), Some(type_) -> Some(typedefs.resolve_in(scope, type_))
        _, _ -> None
      },
    )
  })
}

// Glance AST detection
//
// Registry-free detection on a single function or type: reads fn-typed
// parameters and operator shapes straight off glance annotations, for
// definition-site inference where no registry lookup applies.

// Whether a declared type is callable: a `fn(...)` written out, or a
// module-local alias resolving to one (`run: Action` with
// `type Action = fn() -> Nil`). The one alias-aware reading of "is this a
// callback", so the registry, the definition-site detection below and the
// checker's bound synthesis cannot come to different answers about one
// parameter.
pub fn is_fn_typed(
  type_: glance.Type,
  alias_map: Dict(String, glance.Type),
) -> Bool {
  typedefs.resolve_function_type(type_, alias_map) |> result.is_ok
}

// In-body names of a function's callback parameters, in declaration order.
// A parameter named in `extra` counts as one however its type reads — the
// girard-typed case, which carries no annotation for the alias map to chase,
// and a callback a settled summary records a bound for.
//
// Parameters carrying a non-function type, and discarded ones, are omitted.
pub fn ordered_callback_params(
  function: Function,
  alias_map: Dict(String, glance.Type),
  extra: Set(String),
) -> List(String) {
  slot_names(function_callback_slots(function, alias_map, extra))
}

// A function's callback slots, in declaration order: every parameter
// `ordered_callback_params` names, under that name, and every discarded one
// whose annotation is provably a function. A discarded parameter with no
// annotation has no slot, since nothing says it is a callback.
pub fn function_callback_slots(
  function: Function,
  alias_map: Dict(String, glance.Type),
  extra: Set(String),
) -> List(CallbackSlot) {
  function.parameters
  |> list.index_map(fn(param, position) { #(param, position) })
  |> list.filter_map(fn(pair) {
    let #(param, position) = pair
    let annotated_function =
      option.unwrap(option.map(param.type_, is_fn_typed(_, alias_map)), False)
    case param.name {
      glance.Named(name) ->
        case annotated_function || set.contains(extra, name) {
          True -> Ok(NamedSlot(position, name))
          False -> Error(Nil)
        }
      glance.Discarded(_) ->
        case annotated_function {
          True -> Ok(NamelessSlot(position))
          False -> Error(Nil)
        }
    }
  })
}

// Every fn-typed parameter of a function, mapped to the *shape* of its
// callbacks: a list of `#(callback position, that callback's own callback
// positions)`. For `op: fn(fn(String) -> Nil) -> Nil` the entry is
// `op -> [#(0, [])]` — its position-0 argument is a callback that itself takes
// no function (a first-order callback). For `op: fn(fn(fn() -> Nil) -> Nil) ->
// Nil` it is `op -> [#(0, [0])]` — the callback at position 0 itself takes a
// function at position 0. A first-order fn-typed parameter (`cb: fn(String) ->
// Nil`) maps to `[]`. This lets a call site lift each callback argument over
// exactly its own function parameters — discharging value parameters — instead
// of guessing.
//
// Alias-aware at every depth: the parameter's own type, each of its arguments,
// and those arguments' arguments each resolve through `alias_map`, so
// `type Action = fn(Callback) -> Nil` over `type Callback = fn() -> Nil` reads
// the same shape as the types written out.
pub fn operator_param_shapes(
  function: Function,
  alias_map: Dict(String, glance.Type),
) -> Dict(String, List(#(Int, List(Int)))) {
  function.parameters
  |> list.filter_map(fn(param) {
    use name <- result.try(option.to_result(assignment_name(param.name), Nil))
    use type_ <- result.try(option.to_result(param.type_, Nil))
    use resolved <- result.try(typedefs.resolve_function_type(type_, alias_map))
    case resolved {
      FunctionType(_, param_types, _) ->
        Ok(#(name, typedefs.callback_shape(param_types, alias_map)))
      _ -> Error(Nil)
    }
  })
  |> dict.from_list()
}

// The callback positions of a producer's returned function, alias-aware at both
// layers: the outer return type is resolved to its underlying `fn(args) -> _`
// (through module-local aliases), and each argument index counts as a callback
// when it *itself* resolves to a function through the alias map. `Error(Nil)`
// when the return type isn't (transitively) a function — so a caller gates on
// "returns a function at all" and reads the callback positions in one step. The
// alias-aware twin of `operator_callback_positions_of_type`, used to lift a
// function returned by a producer whose return type — or whose callback
// arguments — are aliases.
pub fn returned_callback_positions(
  type_: glance.Type,
  alias_map: Dict(String, glance.Type),
) -> Result(List(Int), Nil) {
  use resolved <- result.try(typedefs.resolve_function_type(type_, alias_map))
  case resolved {
    FunctionType(_, param_types, _) ->
      Ok(typedefs.fn_typed_argument_positions(param_types, alias_map))
    _ -> Error(Nil)
  }
}

pub fn assignment_name(name: glance.AssignmentName) -> Option(String) {
  case name {
    glance.Named(n) -> Some(n)
    glance.Discarded(_) -> None
  }
}

// Dependency loading
//
// Parses dependency and path-dependency source trees with glance so a caller
// folds each parsed module into everything it derives from dependency source —
// this registry and the update-builder map — from a single read and parse per
// file. Unreadable or unparseable files are skipped rather than failing the run.

// Parse every `.gleam` file under `source_dir` with glance and fold it into
// `initial`, in walk order. `step` receives the module path the file's location
// denotes (`<source_dir>/gleam/list.gleam` → `gleam/list`), the path of the file
// itself, and the parse of it, or `Error(Nil)` where the file would not read or
// parse. Folding rather than returning a list keeps one AST live at a time, so a
// package's whole source never sits in memory at once.
//
// The file path travels alongside because a caller that records the copy of a
// module path it read may want to read that copy again later, and only the path
// names *that* copy — a second search for the module could find a different one.
//
// A file that will not read or parse (a version mismatch, an FFI-only Erlang
// package) is handed to `step` rather than skipped: it derives nothing, but it
// still names a module path, and a caller recording which copy of a path it
// read needs the copies it could not read too. A caller with nothing to record
// for them drops them, and calls into them fall back to label-only argument
// matching at polymorphic call sites. A missing directory yields `initial`,
// with no step at all.
pub fn fold_source_dir(
  source_dir: String,
  initial: acc,
  step: fn(acc, String, String, Result(Module, Nil)) -> acc,
) -> acc {
  fold_source_dir_with(source_dir, dict.new(), dict.new(), initial, step)
}

// The same fold, reading a file's parse from `parsed` where it holds one, and
// the directory's files from `listed`, the files the walk that filled `parsed`
// found under each directory, where it holds them.
pub fn fold_source_dir_with(
  source_dir: String,
  parsed: Dict(String, Result(Module, Nil)),
  listed: Dict(String, List(String)),
  initial: acc,
  step: fn(acc, String, String, Result(Module, Nil)) -> acc,
) -> acc {
  let files = case dict.get(listed, source_dir) {
    Ok([_, ..] as listed) -> Ok(listed)
    _ -> config.source_files(source_dir)
  }
  case files {
    Error(_) -> initial
    Ok(files) ->
      files
      |> list.filter(fn(path) { string.ends_with(path, ".gleam") })
      |> list.fold(initial, fn(acc, gleam_path) {
        let parsed = case dict.get(parsed, gleam_path) {
          Ok(parsed) -> parsed
          Error(Nil) -> parse_source_file(gleam_path)
        }
        step(
          acc,
          config.module_path_for_source(gleam_path, source_dir),
          gleam_path,
          parsed,
        )
      })
  }
}
