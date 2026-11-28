// The custom types and type aliases graded can read, normalized so a type
// named anywhere resolves to its definition, and the question asked of them:
// can a value of this type hold a function?
//
// A definition keeps every variant's fields, labelled and unlabelled, with
// every type name resolved to the module that defines it and the definition's
// generic parameters left as parameters.

import girard
import glance
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/pair
import gleam/result
import gleam/set.{type Set}
import gleam/string
import graded/internal/extract
import graded/internal/typeinfo
import graded/internal/types.{
  type Constructor, type TypeExpr, FnExpr, InstanceVariable, NamedExpr,
  ParamExpr, SchemeVariable, TupleExpr, UnresolvedExpr, VarExpr,
}

// girard's types
//
// A type girard recorded or generalized, read as a type expression with each
// variable in the namespace of the reading behind it.

// girard's type at a span, its variables those of the reading that recorded
// it.
pub fn from_girard(read: typeinfo.ReadType) -> TypeExpr {
  converted(read.type_, fn(id) { VarExpr(InstanceVariable(read.reading), id) })
}

// A definition's generalized type as its own body reads it, every variable in
// the namespace of the reading behind it: what its parameters' types are
// checked against the body's reads of them by.
pub fn from_own_scheme(read: typeinfo.ReadScheme) -> TypeExpr {
  from_girard(typeinfo.ReadType(read.reading, read.scheme.type_))
}

// A generalized type, the variables it quantifies apart from every instance a
// reference makes of them: what `instantiation` reads a reference against.
pub fn from_scheme(read: typeinfo.ReadScheme) -> TypeExpr {
  let quantified = set.from_list(read.scheme.vars)
  converted(read.scheme.type_, fn(id) {
    case set.contains(quantified, id) {
      True -> VarExpr(SchemeVariable(read.reading), id)
      False -> VarExpr(InstanceVariable(read.reading), id)
    }
  })
}

fn converted(type_: girard.Type, variable: fn(Int) -> TypeExpr) -> TypeExpr {
  case type_ {
    girard.Named(module:, name:, arguments:) ->
      NamedExpr(
        module:,
        name:,
        arguments: list.map(arguments, converted(_, variable)),
      )
    girard.Fn(arguments:, return:) ->
      FnExpr(
        list.map(arguments, converted(_, variable)),
        converted(return, variable),
      )
    girard.Tuple(elements:) ->
      TupleExpr(list.map(elements, converted(_, variable)))
    girard.Var(id:) -> variable(id)
  }
}

// `types`, a definition's field types, with its generic `parameters` read as
// the nominal type's `arguments`, in order. `Error(Nil)` where the counts
// differ.
pub fn instantiate(
  types: List(TypeExpr),
  parameters: List(String),
  arguments: List(TypeExpr),
) -> Result(List(TypeExpr), Nil) {
  use pairs <- result.map(list.strict_zip(parameters, arguments))
  let bound = dict.from_list(pairs)
  list.map(types, substituted(_, bound))
}

fn substituted(type_: TypeExpr, bound: Dict(String, TypeExpr)) -> TypeExpr {
  case type_ {
    ParamExpr(name:) -> dict.get(bound, name) |> result.unwrap(type_)
    NamedExpr(module:, name:, arguments:) ->
      NamedExpr(
        module:,
        name:,
        arguments: list.map(arguments, substituted(_, bound)),
      )
    FnExpr(parameters:, return:) ->
      FnExpr(
        list.map(parameters, substituted(_, bound)),
        substituted(return, bound),
      )
    TupleExpr(elements:) -> TupleExpr(list.map(elements, substituted(_, bound)))
    VarExpr(..) | UnresolvedExpr -> type_
  }
}

// Definitions

pub type TypeDefinition {
  // A type with constructors, in order.
  CustomDefinition(parameters: List(String), constructors: List(Constructor))
  // `type Name(params) = aliased`.
  AliasDefinition(parameters: List(String), aliased: TypeExpr)
  // A type declared with no constructors: its representation is foreign.
  ExternalDefinition(parameters: List(String))
}

// Every definition of each name, one per `@target` variant: a module may
// define a type once for Erlang and once for JavaScript.
pub opaque type TypeRegistry {
  TypeRegistry(
    definitions: Dict(#(String, String), List(TypeDefinition)),
    // The constructors of the definitions no target read builds, built on no
    // target: no body reads them, and a field `check` still finds their labels.
    excluded: Dict(#(String, String), List(Constructor)),
  )
}

pub fn empty() -> TypeRegistry {
  TypeRegistry(definitions: dict.new(), excluded: dict.new())
}

// The definitions of both; `b`'s win where both define one name.
pub fn merge(a: TypeRegistry, b: TypeRegistry) -> TypeRegistry {
  TypeRegistry(
    definitions: dict.merge(a.definitions, b.definitions),
    excluded: dict.merge(a.excluded, b.excluded),
  )
}

pub fn is_empty(registry: TypeRegistry) -> Bool {
  dict.is_empty(registry.definitions)
}

// The deepest nesting of custom types a value of `type_` holds: the longest
// chain of its type, the type of one of its fields, the type of one of that
// type's fields, and so on, through no type twice. A path into such a value
// passes through a type that holds itself once it is longer than this.
pub fn type_nesting(registry: TypeRegistry, type_: TypeExpr) -> Int {
  deepest_of(registry, [type_], set.new(), dict.new()).0
}

fn nesting_of(
  registry: TypeRegistry,
  key: #(String, String),
  open: Set(#(String, String)),
  memo: Dict(#(String, String), Int),
) -> #(Int, Dict(#(String, String), Int)) {
  use <- bool.guard(when: set.contains(open, key), return: #(0, memo))
  case dict.get(memo, key) {
    Ok(depth) -> #(depth, memo)
    Error(Nil) -> {
      let open = set.insert(open, key)
      let #(depth, memo) =
        dict.get(registry.definitions, key)
        |> result.unwrap([])
        |> list.fold(#(0, memo), fn(state, definition) {
          let #(deepest, memo) = state
          let #(level, fields) = case definition {
            CustomDefinition(constructors:, ..) -> #(
              1,
              field_types(constructors),
            )
            AliasDefinition(aliased:, ..) -> #(0, [aliased])
            ExternalDefinition(..) -> #(0, [])
          }
          let #(inner, memo) = deepest_of(registry, fields, open, memo)
          #(int.max(deepest, level + inner), memo)
        })
      #(depth, dict.insert(memo, key, depth))
    }
  }
}

fn deepest_of(
  registry: TypeRegistry,
  types: List(TypeExpr),
  open: Set(#(String, String)),
  memo: Dict(#(String, String), Int),
) -> #(Int, Dict(#(String, String), Int)) {
  list.fold(types, #(0, memo), fn(state, type_) {
    let #(deepest, memo) = state
    let #(depth, memo) = case type_ {
      NamedExpr(module:, name:, arguments:) -> {
        let #(own, memo) = nesting_of(registry, #(module, name), open, memo)
        let #(held, memo) = deepest_of(registry, arguments, open, memo)
        #(own + held, memo)
      }
      TupleExpr(elements:) -> deepest_of(registry, elements, open, memo)
      FnExpr(..) | ParamExpr(..) | VarExpr(..) | UnresolvedExpr -> #(0, memo)
    }
    #(int.max(deepest, depth), memo)
  })
}

// Every custom type and alias one module defines that is compiled on some of
// `targets`, each `@target` variant of a name kept. A definition `@target`
// keeps off all of them is left out, so it reads as missing.
pub fn from_module(
  module_path: String,
  module: glance.Module,
  targets: Set(String),
) -> TypeRegistry {
  // A type written through a name the module's imports bind once per target is
  // read through the import built on the targets its definition is built on.
  let scope_on = case extract.binds_an_import_name_per_target(module) {
    False -> {
      let ModuleScope(scope) = module_scope_on(module_path, module, targets)
      fn(_definition_targets) { scope }
    }
    True -> fn(definition_targets) {
      let ModuleScope(scope) =
        module_scope_on(module_path, module, definition_targets)
      scope
    }
  }
  let #(customs, excluded) =
    list.partition(module.custom_types, compiled(_, targets))
  // The targets whose aliases a definition reads: those it is built on, or
  // those it could be built on where no target read builds it.
  let reach = fn(definition) {
    let built = extract.compiled_targets(definition, targets)
    case set.is_empty(built) {
      True -> extract.compiled_targets(definition, types.every_target())
      False -> built
    }
    |> set.to_list
    |> list.sort(string.compare)
  }
  // The aliases built on each reach, as written and as resolved.
  let views =
    list.map(module.custom_types, reach)
    |> list.unique
    |> list.map(fn(reach) {
      let visible =
        list.filter(module.type_aliases, compiled(_, set.from_list(reach)))
      #(reach, #(type_alias_map(visible), local_aliases(visible, scope_on)))
    })
    |> dict.from_list
  let read = fn(definition: glance.Definition(glance.CustomType)) {
    let glance.CustomType(name:, parameters:, variants:, opaque_:, ..) =
      definition.definition
    let built = extract.compiled_targets(definition, targets)
    let #(alias_map, aliases) =
      dict.get(views, reach(definition))
      |> result.unwrap(#(dict.new(), dict.new()))
    let scope = Scope(..scope_on(built), parameters: set.from_list(parameters))
    let read_field = field(_, scope, alias_map, aliases)
    #(
      #(module_path, name),
      list.index_map(variants, fn(variant, index) {
        types.Constructor(
          module: module_path,
          type_name: name,
          parameters:,
          opaque_:,
          targets: built,
          index:,
          name: variant.name,
          fields: list.map(variant.fields, read_field),
        )
      }),
      parameters,
    )
  }
  let customs =
    list.map(customs, fn(definition) {
      let #(key, constructors, parameters) = read(definition)
      #(key, case constructors {
        [] -> ExternalDefinition(parameters:)
        constructors -> CustomDefinition(parameters:, constructors:)
      })
    })
  let aliases =
    module.type_aliases
    |> list.filter(fn(definition) { compiled(definition, targets) })
    |> list.map(fn(definition) {
      let glance.TypeAlias(name:, parameters:, aliased:, ..) =
        definition.definition
      let scope =
        Scope(
          ..scope_on(extract.compiled_targets(definition, targets)),
          parameters: set.from_list(parameters),
        )
      #(
        #(module_path, name),
        AliasDefinition(parameters:, aliased: resolve(aliased, scope)),
      )
    })
  let grouped = fn(entries: List(#(#(String, String), a))) {
    list.fold(list.reverse(entries), dict.new(), fn(acc, entry) {
      dict.upsert(acc, entry.0, fn(existing) {
        [entry.1, ..option.unwrap(existing, [])]
      })
    })
  }
  TypeRegistry(
    definitions: grouped(list.append(customs, aliases)),
    excluded: list.map(excluded, read)
      |> list.flat_map(fn(entry) { list.map(entry.1, pair.new(entry.0, _)) })
      |> grouped,
  )
}

// Each of `aliases` whose name no other of them defines differently, by name:
// its parameters and the type it stands for.
fn local_aliases(
  aliases: List(glance.Definition(glance.TypeAlias)),
  scope_on: fn(Set(String)) -> Scope,
) -> Dict(String, #(List(String), TypeExpr)) {
  list.fold(aliases, dict.new(), fn(acc, definition) {
    let glance.TypeAlias(name:, parameters:, aliased:, ..) =
      definition.definition
    let scope =
      Scope(
        ..scope_on(extract.compiled_targets(definition, types.every_target())),
        parameters: set.from_list(parameters),
      )
    let read = #(parameters, resolve(aliased, scope))
    dict.upsert(acc, name, fn(seen) {
      case seen {
        None -> Ok(read)
        Some(seen) if seen == Ok(read) -> seen
        Some(_) -> Error(Nil)
      }
    })
  })
  |> dict.fold(dict.new(), fn(acc, name, read) {
    case read {
      Ok(read) -> dict.insert(acc, name, read)
      Error(Nil) -> acc
    }
  })
}

// What a type name written anywhere in one module can refer to.
pub opaque type ModuleScope {
  ModuleScope(scope: Scope)
}

pub fn module_scope(module_path: String, module: glance.Module) -> ModuleScope {
  scope_in(module_path, module, extract.build_import_context(module))
}

// `module_scope` read on `targets`.
pub fn module_scope_on(
  module_path: String,
  module: glance.Module,
  targets: Set(String),
) -> ModuleScope {
  scope_in(
    module_path,
    module,
    extract.build_import_context_on(module, targets),
  )
}

fn scope_in(
  module_path: String,
  module: glance.Module,
  context: extract.ImportContext,
) -> ModuleScope {
  let local =
    list.append(
      list.map(module.custom_types, fn(definition) {
        definition.definition.name
      }),
      list.map(module.type_aliases, fn(definition) {
        definition.definition.name
      }),
    )
    |> set.from_list
  ModuleScope(Scope(
    module_path:,
    local:,
    aliases: context.aliases,
    unqualified: dict.map_values(context.unqualified_types, fn(_name, name) {
      #(name.module, name.function)
    }),
    parameters: set.new(),
  ))
}

// A type written in a function's signature, resolved in its module's scope. A
// type variable there is open, and reads as unresolved.
pub fn resolve_in(scope: ModuleScope, type_: glance.Type) -> TypeExpr {
  resolve(type_, scope.scope)
}

fn compiled(definition: glance.Definition(a), targets: Set(String)) -> Bool {
  !set.is_empty(extract.compiled_targets(definition, targets))
}

// One field of a constructor: its label, its resolved type, and its shape
// where the written type is a function once the module's aliases are
// followed.
fn field(
  field: glance.VariantField,
  scope: Scope,
  alias_map: Dict(String, glance.Type),
  aliases: Dict(String, #(List(String), TypeExpr)),
) -> types.ConstructorField {
  let #(label, item) = case field {
    glance.LabelledVariantField(item:, label:) -> #(Some(label), item)
    glance.UnlabelledVariantField(item:) -> #(None, item)
  }
  types.ConstructorField(
    label:,
    type_: expanded(resolve(item, scope), scope.module_path, aliases, 16),
    callable: case resolve_function_type(item, alias_map) {
      Ok(glance.FunctionType(_, parameters, _)) ->
        Some(types.CallableFieldSignature(
          arity: list.length(parameters),
          callbacks: callback_shape(parameters, alias_map),
        ))
      Ok(glance.NamedType(..))
      | Ok(glance.TupleType(..))
      | Ok(glance.VariableType(..))
      | Ok(glance.HoleType(..))
      | Error(Nil) -> None
    },
  )
}

// `type_` with each of `module`'s `aliases` it names replaced by what it
// stands for at the arguments written, `depth` levels deep.
fn expanded(
  type_: TypeExpr,
  module: String,
  aliases: Dict(String, #(List(String), TypeExpr)),
  depth: Int,
) -> TypeExpr {
  use <- bool.guard(depth == 0, type_)
  let inner = expanded(_, module, aliases, depth - 1)
  case type_ {
    NamedExpr(module: defining, name:, arguments:) ->
      case defining == module, dict.get(aliases, name) {
        True, Ok(#(parameters, aliased)) ->
          case instantiate([aliased], parameters, arguments) {
            Ok([type_]) -> inner(type_)
            Ok(_) | Error(Nil) -> type_
          }
        True, Error(Nil) | False, _ ->
          NamedExpr(defining, name, list.map(arguments, inner))
      }
    FnExpr(parameters:, return:) ->
      FnExpr(list.map(parameters, inner), inner(return))
    TupleExpr(elements:) -> TupleExpr(list.map(elements, inner))
    ParamExpr(..) | VarExpr(..) | UnresolvedExpr -> type_
  }
}

// The field types of `constructors`, all in one list.
fn field_types(constructors: List(Constructor)) -> List(TypeExpr) {
  list.flat_map(constructors, fn(constructor) {
    list.map(constructor.fields, fn(field) { field.type_ })
  })
}

// Every constructor the definitions of `registry` hold, by the definition
// built on each target.
pub fn constructors(registry: TypeRegistry) -> types.ConstructorRegistry {
  dict.values(registry.definitions)
  |> list.flatten
  |> list.flat_map(fn(definition) {
    case definition {
      CustomDefinition(constructors:, ..) -> constructors
      AliasDefinition(..) | ExternalDefinition(..) -> []
    }
  })
  |> list.append(list.flatten(dict.values(registry.excluded)))
  |> types.constructor_registry
}

// What a type name written in one definition can refer to.
type Scope {
  Scope(
    module_path: String,
    // Types this module defines.
    local: Set(String),
    // Module aliases in scope, `alias -> module path`.
    aliases: Dict(String, String),
    // Types imported unqualified, `written name -> #(module, name)`.
    unqualified: Dict(String, #(String, String)),
    // The enclosing definition's generic parameters.
    parameters: Set(String),
  )
}

const prelude_types = [
  "Int", "Float", "String", "Bool", "Nil", "BitArray", "UtfCodepoint", "List",
  "Result",
]

fn resolve(type_: glance.Type, scope: Scope) -> TypeExpr {
  case type_ {
    glance.NamedType(name:, module: Some(alias), parameters:, ..) ->
      case dict.get(scope.aliases, alias) {
        Ok(module) ->
          NamedExpr(
            module:,
            name:,
            arguments: list.map(parameters, resolve(_, scope)),
          )
        Error(Nil) -> UnresolvedExpr
      }
    glance.NamedType(name:, module: None, parameters:, ..) -> {
      let arguments = list.map(parameters, resolve(_, scope))
      case
        set.contains(scope.local, name),
        dict.get(scope.unqualified, name),
        list.contains(prelude_types, name)
      {
        True, _, _ -> NamedExpr(module: scope.module_path, name:, arguments:)
        False, Ok(#(module, original)), _ ->
          NamedExpr(module:, name: original, arguments:)
        False, Error(Nil), True -> NamedExpr(module: "gleam", name:, arguments:)
        False, Error(Nil), False -> UnresolvedExpr
      }
    }
    glance.TupleType(elements:, ..) ->
      TupleExpr(list.map(elements, resolve(_, scope)))
    glance.FunctionType(parameters:, return:, ..) ->
      FnExpr(
        parameters: list.map(parameters, resolve(_, scope)),
        return: resolve(return, scope),
      )
    glance.VariableType(name:, ..) ->
      case set.contains(scope.parameters, name) {
        True -> ParamExpr(name:)
        False -> UnresolvedExpr
      }
    glance.HoleType(..) -> UnresolvedExpr
  }
}

// Derived types
//
// The types girard records nowhere — a parameter, a pattern's variables, a
// `use` callback, what a reference instantiates a scheme at — read off what it
// does record: a scheme, a closure's or callee's type, a subject's type and
// the constructor registry.

// The parameter at `position` of a function type: a top-level function's from
// its own scheme (`from_own_scheme`), a closure's from its recorded type.
pub fn parameter_at(
  function: TypeExpr,
  position: Int,
) -> Result(TypeExpr, Nil) {
  result.try(parameters(function), extract.at(_, position))
}

// A function type's parameters.
fn parameters(function: TypeExpr) -> Result(List(TypeExpr), Nil) {
  case function {
    FnExpr(parameters:, ..) -> Ok(parameters)
    NamedExpr(..)
    | TupleExpr(..)
    | ParamExpr(..)
    | VarExpr(..)
    | UnresolvedExpr -> Error(Nil)
  }
}

// What each variable a scheme quantifies stands for at one reference: the
// scheme matched against the type recorded there. `Error(Nil)` where the two
// differ in shape or one variable would stand for two types.
pub fn instantiation(
  scheme: TypeExpr,
  instance: TypeExpr,
) -> Result(Dict(Int, TypeExpr), Nil) {
  matched([#(scheme, instance)], dict.new())
}

fn matched(
  pairs: List(#(TypeExpr, TypeExpr)),
  bound: Dict(Int, TypeExpr),
) -> Result(Dict(Int, TypeExpr), Nil) {
  case pairs {
    [] -> Ok(bound)
    [#(VarExpr(namespace: SchemeVariable(_), id:), instance), ..rest] ->
      case dict.get(bound, id) {
        Ok(earlier) if earlier != instance -> Error(Nil)
        Ok(_) -> matched(rest, bound)
        Error(Nil) -> matched(rest, dict.insert(bound, id, instance))
      }
    [
      #(
        NamedExpr(module:, name:, arguments:),
        NamedExpr(module: m, name: n, arguments: a),
      ),
      ..rest
    ]
      if module == m && name == n
    -> zipped(arguments, a, rest, bound)
    [#(FnExpr(parameters:, return:), FnExpr(parameters: p, return: r)), ..rest] ->
      zipped([return, ..parameters], [r, ..p], rest, bound)
    [#(TupleExpr(elements:), TupleExpr(elements: e)), ..rest] ->
      zipped(elements, e, rest, bound)
    [#(scheme, instance), ..rest] if scheme == instance -> matched(rest, bound)
    [_, ..] -> Error(Nil)
  }
}

fn zipped(
  left: List(TypeExpr),
  right: List(TypeExpr),
  rest: List(#(TypeExpr, TypeExpr)),
  bound: Dict(Int, TypeExpr),
) -> Result(Dict(Int, TypeExpr), Nil) {
  use pairs <- result.try(list.strict_zip(left, right))
  matched(list.append(pairs, rest), bound)
}

// The type of each variable `pattern` binds, read off `subject`, the type of
// the value it matches, and `constructor_of`, which resolves a constructor
// pattern's name as the body reads it. A variable this cannot place is left
// out, and a bit array segment's binders are outside what it reads.
pub fn pattern_types(
  pattern: glance.Pattern,
  subject: TypeExpr,
  constructor_of: fn(option.Option(String), String) -> Result(Constructor, Nil),
) -> List(#(String, TypeExpr)) {
  let inner = fn(pattern, subject) {
    pattern_types(pattern, subject, constructor_of)
  }
  case pattern, subject {
    glance.PatternVariable(name:, ..), _ -> [#(name, subject)]
    glance.PatternAssignment(pattern:, name:, ..), _ -> [
      #(name, subject),
      ..inner(pattern, subject)
    ]
    glance.PatternTuple(elements:, ..), TupleExpr(elements: types) ->
      list.strict_zip(elements, types)
      |> result.unwrap([])
      |> list.flat_map(fn(pair) { inner(pair.0, pair.1) })
    glance.PatternList(elements:, tail:, ..),
      NamedExpr(module: "gleam", name: "List", arguments: [element])
    ->
      list.flat_map(elements, inner(_, element))
      |> list.append(case tail {
        Some(tail) -> inner(tail, subject)
        None -> []
      })
    glance.PatternVariant(module:, constructor:, arguments:, ..),
      NamedExpr(module: defining, name: type_name, arguments: type_arguments)
    -> {
      let fields = {
        use built <- result.try(constructor_of(module, constructor))
        use <- bool.guard(
          built.module != defining || built.type_name != type_name,
          Error(Nil),
        )
        use types <- result.try(instantiate(
          field_types([built]),
          built.parameters,
          type_arguments,
        ))
        let labels = list.map(built.fields, fn(field) { field.label })
        use #(slots, _free) <- result.map(placement(arguments, labels))
        list.zip(arguments, list.map(slots, extract.at(types, _)))
      }
      use #(argument, type_) <- list.flat_map(result.unwrap(fields, []))
      case argument, type_ {
        glance.ShorthandField(label:, ..), Ok(type_) -> [#(label, type_)]
        glance.LabelledField(item:, ..), Ok(type_)
        | glance.UnlabelledField(item:), Ok(type_)
        -> inner(item, type_)
        _, Error(Nil) -> []
      }
    }
    glance.PatternConcatenate(prefix_name:, rest_name:, ..), _ ->
      list.filter_map([prefix_name, Some(rest_name)], fn(name) {
        case name {
          Some(glance.Named(name)) ->
            Ok(#(name, NamedExpr("gleam", "String", [])))
          Some(glance.Discarded(_)) | None -> Error(Nil)
        }
      })
    glance.PatternTuple(..), _
    | glance.PatternList(..), _
    | glance.PatternVariant(..), _
    | glance.PatternBitString(..), _
    | glance.PatternInt(..), _
    | glance.PatternFloat(..), _
    | glance.PatternString(..), _
    | glance.PatternDiscard(..), _
    -> []
  }
}

// The type of the callback a `use` hands its callee, whose type at the call is
// `callee`: the written `arguments` placed by `labels`, the callee's parameter
// labels in order, the callback takes the one slot none of them took, a
// function. A callee with no labels — a field or a function value — takes each
// argument by position.
pub fn use_callback_type(
  callee: TypeExpr,
  labels: List(option.Option(String)),
  arguments: List(glance.Field(a)),
) -> Result(TypeExpr, Nil) {
  use parameters <- result.try(parameters(callee))
  let labels = case labels {
    [] -> list.map(parameters, fn(_) { None })
    labels -> labels
  }
  use <- bool.guard(list.length(labels) != list.length(parameters), Error(Nil))
  case placement(arguments, labels) {
    Ok(#(_slots, [slot])) ->
      case extract.at(parameters, slot) {
        Ok(FnExpr(..) as callback) -> Ok(callback)
        Ok(_) | Error(Nil) -> Error(Nil)
      }
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

// The slot each of `arguments` fills among `labels`' slots: a labelled one the
// slot its label names, every other the next slot no label takes, in order;
// beside the slots left free. A label no slot or two arguments name places
// nothing.
fn placement(
  arguments: List(glance.Field(a)),
  labels: List(option.Option(String)),
) -> Result(#(List(Int), List(Int)), Nil) {
  let slots = list.index_map(labels, fn(written, slot) { #(written, slot) })
  use taken <- result.try(
    list.try_map(arguments, fn(argument) {
      case argument {
        glance.LabelledField(label:, ..) | glance.ShorthandField(label:, ..) ->
          result.map(list.key_find(slots, Some(label)), Some)
        glance.UnlabelledField(..) -> Ok(None)
      }
    }),
  )
  let labelled = list.filter_map(taken, option.to_result(_, Nil))
  use <- bool.guard(
    list.length(list.unique(labelled)) != list.length(labelled),
    Error(Nil),
  )
  let free =
    list.filter_map(slots, fn(entry) {
      case list.contains(taken, Some(entry.1)) {
        True -> Error(Nil)
        False -> Ok(entry.1)
      }
    })
  list.try_fold(taken, #([], free), fn(acc, slot) {
    case slot, acc.1 {
      Some(slot), _ -> Ok(#([slot, ..acc.0], acc.1))
      None, [next, ..rest] -> Ok(#([next, ..acc.0], rest))
      None, [] -> Error(Nil)
    }
  })
  |> result.map(fn(acc) { #(list.reverse(acc.0), acc.1) })
}

// A derived type checked against the type girard recorded at a read of the
// same variable, where there is one: one that disagrees is no answer.
pub fn agreed(
  derived: TypeExpr,
  recorded: option.Option(TypeExpr),
) -> Result(TypeExpr, Nil) {
  use <- bool.guard(recorded != None && recorded != Some(derived), Error(Nil))
  Ok(derived)
}

// Written function types
//
// Whether a written type is a function once the module's own aliases are
// followed, and where its callbacks sit: one reading for a constructor's field,
// a parameter and a returned type, so the three cannot come to different
// answers.

// Module-local type aliases as a raw `name → aliased type` map, the input every
// alias-aware reading resolves against.
//
// A name `@target` defines once per target as different types is left out, so
// it reads as no alias.
pub fn type_alias_map(
  aliases: List(glance.Definition(glance.TypeAlias)),
) -> Dict(String, glance.Type) {
  let #(map, unsettled) =
    list.fold(aliases, #(dict.new(), set.new()), fn(acc, definition) {
      let #(map, unsettled) = acc
      let glance.TypeAlias(name:, aliased:, ..) = definition.definition
      case dict.get(map, name) {
        Ok(earlier) ->
          case same_type(earlier, aliased) {
            True -> acc
            False -> #(map, set.insert(unsettled, name))
          }
        Error(Nil) -> #(dict.insert(map, name, aliased), unsettled)
      }
    })
  dict.drop(map, set.to_list(unsettled))
}

// Whether two written types are the same, wherever each is written.
fn same_type(left: glance.Type, right: glance.Type) -> Bool {
  case left, right {
    glance.NamedType(name:, module:, parameters:, ..),
      glance.NamedType(
        name: other_name,
        module: other_module,
        parameters: other_parameters,
        ..,
      )
    ->
      name == other_name
      && module == other_module
      && same_types(parameters, other_parameters)
    glance.TupleType(elements:, ..), glance.TupleType(elements: other, ..) ->
      same_types(elements, other)
    glance.FunctionType(parameters:, return:, ..),
      glance.FunctionType(
        parameters: other_parameters,
        return: other_return,
        ..,
      )
    ->
      same_types(parameters, other_parameters)
      && same_type(return, other_return)
    glance.VariableType(name:, ..), glance.VariableType(name: other, ..)
    | glance.HoleType(name:, ..), glance.HoleType(name: other, ..)
    -> name == other
    _, _ -> False
  }
}

fn same_types(left: List(glance.Type), right: List(glance.Type)) -> Bool {
  case list.strict_zip(left, right) {
    Ok(pairs) -> list.all(pairs, fn(pair) { same_type(pair.0, pair.1) })
    Error(Nil) -> False
  }
}

// One operator parameter's callback shape: each function-typed argument's
// index paired with that argument's own callback positions. Every layer is
// resolved through `alias_map`, each layer exactly once.
pub fn callback_shape(
  param_types: List(glance.Type),
  alias_map: Dict(String, glance.Type),
) -> List(#(Int, List(Int))) {
  fn_typed_arguments(param_types, alias_map)
  |> list.map(fn(pair) {
    let #(index, resolved) = pair
    case resolved {
      glance.FunctionType(_, inner, _) -> #(
        index,
        fn_typed_argument_positions(inner, alias_map),
      )
      _ -> #(index, [])
    }
  })
}

// Resolve a type to its underlying function type, following module-local type
// aliases transitively (cycle-guarded). Returns the `fn(...)` type itself — not
// a name — so an operator-shaped alias keeps its callback positions. `Error(Nil)`
// when the type is not (transitively) a function. A producer whose return type
// resolves here *returns a function*, so the effect of calling that function is
// worth recording — even when it isn't operator-shaped (takes no callback).
pub fn resolve_function_type(
  type_: glance.Type,
  alias_map: Dict(String, glance.Type),
) -> Result(glance.Type, Nil) {
  case resolve_alias(type_, alias_map) {
    glance.FunctionType(..) as resolved -> Ok(resolved)
    _ -> Error(Nil)
  }
}

// What a type spells once module-local aliases are followed as far as they go.
// A type that names no alias is its own answer, and so is the alias a cycle
// closes on — so every caller reads the chain's end without a `Result` for
// "went nowhere", which is not a failure.
fn resolve_alias(
  type_: glance.Type,
  alias_map: Dict(String, glance.Type),
) -> glance.Type {
  resolve_alias_seen(type_, alias_map, set.new())
}

fn resolve_alias_seen(
  type_: glance.Type,
  alias_map: Dict(String, glance.Type),
  seen: Set(String),
) -> glance.Type {
  case type_ {
    glance.NamedType(name:, module: None, ..) ->
      case set.contains(seen, name), dict.get(alias_map, name) {
        False, Ok(aliased) ->
          resolve_alias_seen(aliased, alias_map, set.insert(seen, name))
        _, _ -> type_
      }
    _ -> type_
  }
}

// The function-typed arguments of a type list: each one's index paired with
// its type resolved through `alias_map`, in order. The one place an argument
// list is filtered for callbacks, so a reader that needs only the indices and
// one that needs the resolved types read the same rule.
fn fn_typed_arguments(
  types: List(glance.Type),
  alias_map: Dict(String, glance.Type),
) -> List(#(Int, glance.Type)) {
  types
  |> list.index_map(fn(type_, index) { #(index, type_) })
  |> list.filter_map(fn(pair) {
    use resolved <- result.map(resolve_function_type(pair.1, alias_map))
    #(pair.0, resolved)
  })
}

// Their indices alone — the callback positions for an operator parameter's
// own argument list.
pub fn fn_typed_argument_positions(
  types: List(glance.Type),
  alias_map: Dict(String, glance.Type),
) -> List(Int) {
  fn_typed_arguments(types, alias_map) |> list.map(fn(pair) { pair.0 })
}

// Function kinds
//
// Whether a declared type is a function, following aliases however they were
// imported: what tells a callback's bound from the bound of an argument that
// only carries functions.

pub type FunctionKind {
  IsFunction(arity: Int)
  NotFunction
  // An open type variable, a name nothing places, an alias applied to a count
  // of arguments it does not take, or `@target` variants that disagree.
  UnresolvedFunctionKind
}

// What every name of a registry is when asked whether it is a function, solved
// once for the registry. `function_kind` reads a type against it and follows
// no alias chain.
pub opaque type Kinds {
  Kinds(names: Dict(Key, NameKind))
}

// What one name is, whatever it is applied to.
type NameKind {
  // A custom or external type: never a function.
  Nominal
  // An alias of `arity` parameters, which is what `reads` says once applied to
  // that many arguments.
  Aliased(arity: Int, reads: KindRead)
  // `@target` variants that disagree, or an alias that reaches itself.
  Unsettled
}

type KindRead {
  // The same kind whatever the arguments.
  Fixed(kind: FunctionKind)
  // The kind of the argument at `index`.
  Argument(index: Int)
}

// Every name's kind in `registry`, each solved once.
pub fn kinds(registry: TypeRegistry) -> Kinds {
  Kinds(
    names: dict.fold(registry.definitions, dict.new(), fn(solved, key, _) {
      name_kind(key, registry, solved, set.new()).1
    }),
  )
}

// No names: every custom type and alias reads unresolved.
pub fn no_kinds() -> Kinds {
  Kinds(names: dict.new())
}

pub fn function_kind(type_: TypeExpr, kinds: Kinds) -> FunctionKind {
  case type_ {
    FnExpr(parameters:, ..) -> IsFunction(list.length(parameters))
    TupleExpr(..) -> NotFunction
    ParamExpr(..) | VarExpr(..) | UnresolvedExpr -> UnresolvedFunctionKind
    NamedExpr(module: "gleam", ..) -> NotFunction
    NamedExpr(module:, name:, arguments:) ->
      case dict.get(kinds.names, #(module, name)) {
        Error(Nil) | Ok(Unsettled) -> UnresolvedFunctionKind
        Ok(Nominal) -> NotFunction
        Ok(Aliased(arity:, reads:)) ->
          applied_kind(applied_read(arity, reads, arguments), arguments, kinds)
      }
  }
}

fn applied_kind(
  read: Result(KindRead, Nil),
  arguments: List(TypeExpr),
  kinds: Kinds,
) -> FunctionKind {
  case read, result.try(read, argument_of(_, arguments)) {
    Ok(Fixed(kind:)), _ -> kind
    Ok(Argument(..)), Ok(argument) -> function_kind(argument, kinds)
    Ok(Argument(..)), Error(Nil) | Error(Nil), _ -> UnresolvedFunctionKind
  }
}

// What an alias of `arity` parameters reads applied to `arguments`, where it
// takes that many.
fn applied_read(
  arity: Int,
  reads: KindRead,
  arguments: List(TypeExpr),
) -> Result(KindRead, Nil) {
  use <- bool.guard(when: list.length(arguments) != arity, return: Error(Nil))
  Ok(reads)
}

// One name's kind, from the kinds already solved, solving the names its
// definitions reach first. `visiting` holds the names being solved, so a name
// that reaches itself is unsettled rather than read forever.
fn name_kind(
  key: Key,
  registry: TypeRegistry,
  solved: Dict(Key, NameKind),
  visiting: Set(Key),
) -> #(NameKind, Dict(Key, NameKind)) {
  case dict.get(solved, key), set.contains(visiting, key) {
    Ok(kind), _ -> #(kind, solved)
    Error(Nil), True -> #(Unsettled, solved)
    Error(Nil), False -> {
      let visiting = set.insert(visiting, key)
      let #(solved, variants) =
        dict.get(registry.definitions, key)
        |> result.unwrap([])
        |> list.map_fold(solved, fn(solved, definition) {
          let #(kind, solved) =
            definition_kind(definition, registry, solved, visiting)
          #(solved, kind)
        })
      let kind = agreed_kind(variants)
      #(kind, dict.insert(solved, key, kind))
    }
  }
}

// The kind every variant agrees on, or unsettled.
fn agreed_kind(variants: List(NameKind)) -> NameKind {
  case variants {
    [first, ..rest] ->
      case list.all(rest, fn(kind) { kind == first }) {
        True -> first
        False -> Unsettled
      }
    [] -> Unsettled
  }
}

fn definition_kind(
  definition: TypeDefinition,
  registry: TypeRegistry,
  solved: Dict(Key, NameKind),
  visiting: Set(Key),
) -> #(NameKind, Dict(Key, NameKind)) {
  case definition {
    CustomDefinition(..) | ExternalDefinition(..) -> #(Nominal, solved)
    AliasDefinition(parameters:, aliased:) -> {
      let #(reads, solved) =
        expression_kind(aliased, parameters, registry, solved, visiting)
      #(Aliased(arity: list.length(parameters), reads:), solved)
    }
  }
}

// What an alias's right-hand side is, in terms of the alias's `parameters`.
fn expression_kind(
  type_: TypeExpr,
  parameters: List(String),
  registry: TypeRegistry,
  solved: Dict(Key, NameKind),
  visiting: Set(Key),
) -> #(KindRead, Dict(Key, NameKind)) {
  case type_ {
    FnExpr(parameters: taken, ..) -> #(
      Fixed(IsFunction(list.length(taken))),
      solved,
    )
    TupleExpr(..) -> #(Fixed(NotFunction), solved)
    VarExpr(..) | UnresolvedExpr -> #(Fixed(UnresolvedFunctionKind), solved)
    ParamExpr(name:) -> #(position_of(parameters, name, 0), solved)
    NamedExpr(module: "gleam", ..) -> #(Fixed(NotFunction), solved)
    NamedExpr(module:, name:, arguments:) -> {
      let #(kind, solved) =
        name_kind(#(module, name), registry, solved, visiting)
      let read = case kind {
        Unsettled -> Error(Nil)
        Nominal -> Ok(Fixed(NotFunction))
        Aliased(arity:, reads:) -> applied_read(arity, reads, arguments)
      }
      case read, result.try(read, argument_of(_, arguments)) {
        Ok(Fixed(..) as fixed), _ -> #(fixed, solved)
        Ok(Argument(..)), Ok(argument) ->
          expression_kind(argument, parameters, registry, solved, visiting)
        Ok(Argument(..)), Error(Nil) | Error(Nil), _ -> #(
          Fixed(UnresolvedFunctionKind),
          solved,
        )
      }
    }
  }
}

// The argument an argument read names.
fn argument_of(
  read: KindRead,
  arguments: List(TypeExpr),
) -> Result(TypeExpr, Nil) {
  case read {
    Argument(index:) -> list.drop(arguments, index) |> list.first
    Fixed(..) -> Error(Nil)
  }
}

fn position_of(parameters: List(String), name: String, index: Int) -> KindRead {
  case parameters {
    [] -> Fixed(UnresolvedFunctionKind)
    [parameter, ..] if parameter == name -> Argument(index)
    [_, ..rest] -> position_of(rest, name, index + 1)
  }
}

// Shapes
//
// Whether a value of a type can hold a function. `NoArrows` is proven: every
// position of the fully expanded type is function-free. `HasArrows` proves a
// function position exists and that nothing is missing. `UnknownShape` is
// everything else: an open type variable, a missing or foreign definition.
//
// No instantiation is ever built. Each type constructor is summarized once
// for the run, from the definitions alone: what its fields hold whatever its
// arguments are, and which of its parameters reach a field's value. An
// instantiation is answered from its constructor's summary and the shapes of
// the arguments those parameters take, so an argument that grows at every
// step, as in `type Grow(a) { Step(Grow(#(a, a))) Leaf(a) }`, costs nothing
// more than one that does not.

pub type Shape {
  NoArrows
  HasArrows
  UnknownShape
}

// The join: `NoArrows` is the unit, and a missing component is never forgotten
// because another one proves an arrow.
pub fn join(left: Shape, right: Shape) -> Shape {
  case left, right {
    UnknownShape, _ | _, UnknownShape -> UnknownShape
    HasArrows, _ | _, HasArrows -> HasArrows
    NoArrows, NoArrows -> NoArrows
  }
}

// The external types whose values hold nothing but their type parameters'
// values, keyed `#(module, type name)`.
pub type Containers =
  Set(#(String, String))

// Every constructor's summary, solved once for a run's registry and container
// policy. `shape` reads a type against them and solves nothing.
pub opaque type Shapes {
  Shapes(summaries: Dict(Key, Summary))
}

// The summaries of every definition in `registry` under `containers`.
pub fn shapes(registry: TypeRegistry, containers: Containers) -> Shapes {
  Shapes(summaries: summarize(graph(registry), containers))
}

// Whether `registry` holds a definition of `key`.
pub fn defines(registry: TypeRegistry, key: #(String, String)) -> Bool {
  dict.has_key(registry.definitions, key)
}

// Whether `key`'s definitions in `registry` hold no function value whatever
// they are applied to: no field reaches an arrow, a type parameter, a foreign
// representation or a type `registry` does not define.
pub fn function_free(registry: TypeRegistry, key: #(String, String)) -> Bool {
  function_free_in(registry)(key)
}

// Whether a type of `registry` is function-free, as `function_free` asks it,
// with the registry solved once for every type asked about.
pub fn function_free_in(
  registry: TypeRegistry,
) -> fn(#(String, String)) -> Bool {
  let summaries = summarize(graph(registry), set.new())
  fn(key) {
    case dict.get(summaries, key) {
      Ok(Summary(holds: NoArrows, reaches:)) -> !list.contains(reaches, True)
      _ -> False
    }
  }
}

// No summaries: every custom type, alias and external type reads
// `UnknownShape`.
pub fn no_shapes() -> Shapes {
  Shapes(summaries: dict.new())
}

// The shape of girard's type for a value, read where it stands in one pass
// against the solved summaries: linear in the type girard built.
pub fn shape(type_: girard.Type, shapes: Shapes) -> Shape {
  girard_shape(type_, shapes.summaries)
}

// What a nominal type's name alone says of its shape, before any definition
// is read.
type Head {
  // A prelude scalar: function-free.
  Scalar
  // `List` and `Result`: what their arguments hold.
  Structural
  // `Dynamic`: anything.
  Opaque
  // A custom type, alias or external type, read from its definition.
  Defined
}

// Compared rather than matched: a match on a string literal allocates, and
// this runs at every node of a type being read.
fn head(module: String, name: String) -> Head {
  case module == "gleam", module == "gleam/dynamic" {
    True, _ ->
      case
        name == "Int"
        || name == "Float"
        || name == "String"
        || name == "Bool"
        || name == "Nil"
        || name == "BitArray"
        || name == "UtfCodepoint",
        name == "List" || name == "Result"
      {
        True, _ -> Scalar
        False, True -> Structural
        False, False -> Defined
      }
    False, True ->
      case name == "Dynamic" {
        True -> Opaque
        False -> Defined
      }
    False, False -> Defined
  }
}

fn girard_shape(type_: girard.Type, summaries: Dict(Key, Summary)) -> Shape {
  case type_ {
    girard.Fn(..) -> HasArrows
    girard.Var(..) -> UnknownShape
    girard.Tuple(elements:) -> girard_shape_all(elements, summaries, NoArrows)
    girard.Named(module:, name:, arguments:) ->
      case head(module, name) {
        Scalar -> NoArrows
        Structural -> girard_shape_all(arguments, summaries, NoArrows)
        Opaque -> UnknownShape
        Defined ->
          case applied(summaries, #(module, name), arguments) {
            Error(Nil) -> UnknownShape
            Ok(#(holds, reached)) -> girard_shape_all(reached, summaries, holds)
          }
      }
  }
}

// `shape` joined with every type's shape, stopping at the first
// `UnknownShape`, which every later join keeps. Allocates nothing, so reading
// a large type girard built leaves the heap as it found it.
fn girard_shape_all(
  types: List(girard.Type),
  summaries: Dict(Key, Summary),
  shape: Shape,
) -> Shape {
  case shape, types {
    UnknownShape, _ -> UnknownShape
    _, [] -> shape
    _, [type_, ..rest] ->
      girard_shape_all(
        rest,
        summaries,
        join(shape, girard_shape(type_, summaries)),
      )
  }
}

// A defined constructor applied to arguments: what it holds whatever they are,
// and the arguments at the parameters that reach a value. `Error(Nil)` where
// that is `UnknownShape` already: a missing definition, a summary that is, or
// a count of arguments the definition does not take.
fn applied(
  summaries: Dict(Key, Summary),
  key: Key,
  arguments: List(a),
) -> Result(#(Shape, List(a)), Nil) {
  case dict.get(summaries, key) {
    Error(Nil) | Ok(Summary(holds: UnknownShape, ..)) -> Error(Nil)
    Ok(Summary(holds:, reaches:)) -> {
      use pairs <- result.map(list.strict_zip(reaches, arguments))
      #(
        holds,
        list.filter_map(pairs, fn(pair) {
          case pair {
            #(True, argument) -> Ok(argument)
            #(False, _) -> Error(Nil)
          }
        }),
      )
    }
  }
}

type Key =
  #(String, String)

// What a type constructor's values hold, whatever its arguments: the shape of
// its fields with every parameter function-free, and, per parameter in order,
// whether that parameter reaches a field's value. An `UnknownShape` summary
// reaches every parameter, so it is the top of the order the fixpoint climbs.
type Summary {
  Summary(holds: Shape, reaches: List(Bool))
}

// What one type expression holds with its definition's parameters
// function-free, and which of those parameters reach a value in it.
type Contribution {
  Contribution(holds: Shape, reached: Set(String))
}

fn unknown() -> Contribution {
  Contribution(holds: UnknownShape, reached: set.new())
}

// A registry's definitions, and for each type constructor the constructors
// whose definitions name it.
type Graph {
  Graph(
    definitions: Dict(Key, List(TypeDefinition)),
    dependents: Dict(Key, List(Key)),
  )
}

fn graph(registry: TypeRegistry) -> Graph {
  let dependents =
    dict.fold(registry.definitions, dict.new(), fn(acc, key, variants) {
      list.unique(list.flat_map(variants, definition_mentions))
      |> list.fold(acc, fn(acc, mention) {
        dict.upsert(acc, mention, fn(existing) {
          [key, ..option.unwrap(existing, [])]
        })
      })
    })
  Graph(definitions: registry.definitions, dependents:)
}

// Every type constructor a type expression names where its shape is read: a
// function type is an arrow whatever it names.
fn mentioned(type_: TypeExpr, acc: List(Key)) -> List(Key) {
  case type_ {
    NamedExpr(module:, name:, arguments:) -> {
      let acc = case head(module, name) {
        Defined -> [#(module, name), ..acc]
        Scalar | Structural | Opaque -> acc
      }
      list.fold(arguments, acc, fn(acc, type_) { mentioned(type_, acc) })
    }
    TupleExpr(elements:) ->
      list.fold(elements, acc, fn(acc, type_) { mentioned(type_, acc) })
    FnExpr(..) | ParamExpr(..) | VarExpr(..) | UnresolvedExpr -> acc
  }
}

fn definition_mentions(definition: TypeDefinition) -> List(Key) {
  case definition {
    CustomDefinition(constructors:, ..) ->
      list.fold(field_types(constructors), [], fn(acc, type_) {
        mentioned(type_, acc)
      })
    AliasDefinition(aliased:, ..) -> mentioned(aliased, [])
    ExternalDefinition(..) -> []
  }
}

// Every constructor's summary: the least fixpoint of the definitions, from
// function-free summaries reaching nothing. A summary only climbs, at most two
// more times than its constructor has parameters, and a change re-reads only
// the definitions that name its constructor, so the work is the definitions'
// size times that height.
fn summarize(graph: Graph, containers: Containers) -> Dict(Key, Summary) {
  let summaries =
    dict.map_values(graph.definitions, fn(_key, variants) {
      case variants_parameters(variants) {
        Ok(parameters) ->
          Summary(
            holds: NoArrows,
            reaches: list.map(parameters, fn(_) { False }),
          )
        Error(Nil) -> Summary(holds: UnknownShape, reaches: [])
      }
    })
  let pending = dict.keys(graph.definitions)
  climb(pending, set.from_list(pending), summaries, graph, containers)
}

fn climb(
  pending: List(Key),
  queued: Set(Key),
  summaries: Dict(Key, Summary),
  graph: Graph,
  containers: Containers,
) -> Dict(Key, Summary) {
  case pending {
    [] -> summaries
    [key, ..rest] -> {
      let queued = set.delete(queued, key)
      case climbed(key, summaries, graph, containers) {
        Error(Nil) -> climb(rest, queued, summaries, graph, containers)
        Ok(next) -> {
          let woken = waiting_on(graph, key, queued)
          climb(
            list.append(woken, rest),
            list.fold(woken, queued, set.insert),
            dict.insert(summaries, key, next),
            graph,
            containers,
          )
        }
      }
    }
  }
}

// The constructors whose definitions name `key` and are not queued already.
fn waiting_on(graph: Graph, key: Key, queued: Set(Key)) -> List(Key) {
  dict.get(graph.dependents, key)
  |> result.unwrap([])
  |> list.filter(fn(dependent) { !set.contains(queued, dependent) })
}

// One constructor's summary read again, where it climbed.
fn climbed(
  key: Key,
  summaries: Dict(Key, Summary),
  graph: Graph,
  containers: Containers,
) -> Result(Summary, Nil) {
  use variants <- result.try(dict.get(graph.definitions, key))
  let next = variants_summary(key, variants, summaries, containers)
  case dict.get(summaries, key) == Ok(next) {
    True -> Error(Nil)
    False -> Ok(next)
  }
}

// How many parameters every variant of a name takes, where they agree.
fn variants_parameters(
  variants: List(TypeDefinition),
) -> Result(List(String), Nil) {
  case list.map(variants, definition_parameters) {
    [] -> Error(Nil)
    [first, ..rest] ->
      case
        list.all(rest, fn(other) { list.length(other) == list.length(first) })
      {
        True -> Ok(first)
        False -> Error(Nil)
      }
  }
}

// A name's summary: the join of its variants', the parameters each reaches
// joined by position. Variants taking different counts of parameters
// summarize as `UnknownShape`.
fn variants_summary(
  key: Key,
  variants: List(TypeDefinition),
  summaries: Dict(Key, Summary),
  containers: Containers,
) -> Summary {
  case variants_parameters(variants), variants {
    Error(Nil), _ -> Summary(holds: UnknownShape, reaches: [])
    Ok(_), [single] -> summary(key, single, summaries, containers)
    Ok(_), _ ->
      list.map(variants, summary(key, _, summaries, containers))
      |> list.reduce(fn(left, right) {
        Summary(
          holds: join(left.holds, right.holds),
          reaches: list.map2(left.reaches, right.reaches, fn(a, b) { a || b }),
        )
      })
      |> result.unwrap(Summary(holds: UnknownShape, reaches: []))
  }
}

fn definition_parameters(definition: TypeDefinition) -> List(String) {
  case definition {
    CustomDefinition(parameters:, ..)
    | AliasDefinition(parameters:, ..)
    | ExternalDefinition(parameters:) -> parameters
  }
}

// One constructor's summary read from its definition against the current
// summaries of the constructors it names.
fn summary(
  key: Key,
  definition: TypeDefinition,
  summaries: Dict(Key, Summary),
  containers: Containers,
) -> Summary {
  let parameters = definition_parameters(definition)
  let read = case definition {
    CustomDefinition(constructors:, ..) ->
      contribution_all(field_types(constructors), summaries)
    AliasDefinition(aliased:, ..) -> contribution(aliased, summaries)
    ExternalDefinition(..) ->
      case set.contains(containers, key) {
        True ->
          Contribution(holds: NoArrows, reached: set.from_list(parameters))
        False -> unknown()
      }
  }
  case read.holds {
    UnknownShape ->
      Summary(
        holds: UnknownShape,
        reaches: list.map(parameters, fn(_) { True }),
      )
    holds ->
      Summary(
        holds:,
        reaches: list.map(parameters, set.contains(read.reached, _)),
      )
  }
}

fn contribution(
  type_: TypeExpr,
  summaries: Dict(Key, Summary),
) -> Contribution {
  case type_ {
    FnExpr(..) -> Contribution(holds: HasArrows, reached: set.new())
    VarExpr(..) | UnresolvedExpr -> unknown()
    ParamExpr(name:) ->
      Contribution(holds: NoArrows, reached: set.from_list([name]))
    TupleExpr(elements:) -> contribution_all(elements, summaries)
    NamedExpr(module:, name:, arguments:) ->
      named_contribution(module, name, arguments, summaries)
  }
}

// The join of every type's contribution, stopping at the first
// `UnknownShape`, which every later join keeps.
fn contribution_all(
  types: List(TypeExpr),
  summaries: Dict(Key, Summary),
) -> Contribution {
  list.fold_until(
    types,
    Contribution(holds: NoArrows, reached: set.new()),
    fn(acc, type_) {
      let next = contribution(type_, summaries)
      case join(acc.holds, next.holds) {
        UnknownShape -> list.Stop(unknown())
        holds ->
          list.Continue(Contribution(
            holds:,
            reached: set.union(acc.reached, next.reached),
          ))
      }
    },
  )
}

fn named_contribution(
  module: String,
  name: String,
  arguments: List(TypeExpr),
  summaries: Dict(Key, Summary),
) -> Contribution {
  case head(module, name) {
    Scalar -> Contribution(holds: NoArrows, reached: set.new())
    Structural -> contribution_all(arguments, summaries)
    Opaque -> unknown()
    Defined ->
      case applied(summaries, #(module, name), arguments) {
        Error(Nil) -> unknown()
        Ok(#(holds, reached)) -> {
          let arguments = contribution_all(reached, summaries)
          case join(holds, arguments.holds) {
            UnknownShape -> unknown()
            holds -> Contribution(..arguments, holds:)
          }
        }
      }
  }
}
