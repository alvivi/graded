import glance
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleeunit/should
import graded/internal/signatures
import graded/internal/typedefs
import graded/internal/types.{QualifiedName}
import simplifile

// Glance AST detection
//
// Detecting fn-typed parameters and record fields straight from a parsed
// glance module, since that syntax-level pass is what feeds the registry.

pub fn glance_detects_fn_typed_param_test() {
  let source =
    "
pub fn apply(f: fn(Int) -> Int, x: Int) -> Int {
  f(x)
}
"
  let assert Ok(module) = glance.module(source)
  let assert [definition] = module.functions
  signatures.ordered_callback_params(
    definition.definition,
    typedefs.type_alias_map(module.type_aliases),
    set.new(),
  )
  |> should.equal(["f"])
}

pub fn glance_skips_non_fn_params_test() {
  let source =
    "
pub fn greet(name: String) -> String {
  name
}
"
  let assert Ok(module) = glance.module(source)
  let assert [definition] = module.functions
  signatures.ordered_callback_params(
    definition.definition,
    typedefs.type_alias_map(module.type_aliases),
    set.new(),
  )
  |> should.equal([])
}

pub fn glance_skips_unannotated_params_test() {
  let source =
    "
pub fn apply(f, x) {
  f(x)
}
"
  let assert Ok(module) = glance.module(source)
  let assert [definition] = module.functions
  signatures.ordered_callback_params(
    definition.definition,
    typedefs.type_alias_map(module.type_aliases),
    set.new(),
  )
  |> should.equal([])
}

pub fn glance_detects_multiple_fn_typed_params_test() {
  let source =
    "
pub fn apply2(f: fn(Int) -> Int, g: fn(Int) -> Int, x: Int) -> Int {
  g(f(x))
}
"
  let assert Ok(module) = glance.module(source)
  let assert [definition] = module.functions
  signatures.ordered_callback_params(
    definition.definition,
    typedefs.type_alias_map(module.type_aliases),
    set.new(),
  )
  |> should.equal(["f", "g"])
}

pub fn glance_detects_fn_typed_record_field_test() {
  let source =
    "
pub type Runner {
  Runner(run: fn() -> Nil, name: String)
}
"
  let assert Ok(module) = glance.module(source)
  signatures.fn_typed_fields_from_module(module, alias_map_of(module))
  |> should.equal(set.from_list([#("Runner", "run")]))
}

pub fn glance_detects_fn_typed_field_via_alias_test() {
  // A field declared through a module-local function alias (`run: Action` with
  // `type Action = fn() -> Nil`) is callable, so it is recorded — the alias is
  // chased through the module's own alias map, as a parameter's is.
  let source =
    "
pub type Action = fn() -> Nil

pub type Runner {
  Runner(run: Action)
}
"
  let assert Ok(module) = glance.module(source)
  signatures.fn_typed_fields_from_module(module, alias_map_of(module))
  |> should.equal(set.from_list([#("Runner", "run")]))
}

pub fn glance_skips_unlabelled_fn_typed_field_test() {
  // An unlabelled `fn`-typed field can't be reached by a `record.field(..)`
  // call, so it isn't recorded.
  let source =
    "
pub type Wrapped {
  Wrapped(fn() -> Nil)
}
"
  let assert Ok(module) = glance.module(source)
  signatures.fn_typed_fields_from_module(module, alias_map_of(module))
  |> should.equal(set.new())
}

// Callable-field signatures
//
// The shape a field `check` measures a construction site against: the field's
// own arity, and for each fn-typed parameter that parameter's own callback
// positions. Read per constructor in the registry, because variants of one
// type may give a label different types.

fn constructors_of(source: String) -> List(types.Constructor) {
  let assert Ok(module) = glance.module(source)
  typedefs.from_module("app", module, types.every_target())
  |> typedefs.constructors
  |> types.every_constructor
}

fn callable_fields(
  source: String,
) -> dict.Dict(#(String, String, String, String), types.CallableFieldSignature) {
  list.flat_map(constructors_of(source), fn(constructor) {
    list.filter_map(constructor.fields, fn(field) {
      case field.label, field.callable {
        Some(label), Some(signature) ->
          Ok(#(
            #(
              constructor.module,
              constructor.type_name,
              constructor.name,
              label,
            ),
            signature,
          ))
        _, _ -> Error(Nil)
      }
    })
  })
  |> dict.from_list
}

pub fn callable_field_records_arity_and_callbacks_test() {
  callable_fields(
    "
pub type Handler {
  Handler(run: fn(String) -> Nil, name: String)
}
",
  )
  |> should.equal(
    dict.from_list([
      #(
        #("app", "Handler", "Handler", "run"),
        types.CallableFieldSignature(arity: 1, callbacks: []),
      ),
    ]),
  )
}

pub fn callable_field_records_a_nested_callback_shape_test() {
  // `op`'s source arity is two, but only its second parameter is fn-typed —
  // so the constant operator standing in for an unconstrained `op` needs one
  // effect binder, not two. A flat position list cannot say that.
  callable_fields(
    "
pub type Handler {
  Handler(run: fn(fn(Int, fn() -> Nil) -> Nil) -> Nil)
}
",
  )
  |> should.equal(
    dict.from_list([
      #(
        #("app", "Handler", "Handler", "run"),
        types.CallableFieldSignature(arity: 1, callbacks: [#(0, [1])]),
      ),
    ]),
  )
}

pub fn callable_field_is_keyed_per_variant_test() {
  // One label, two variants, two arities: a site is measured against the
  // signature of the variant it builds.
  callable_fields(
    "
pub type Handler {
  Simple(run: fn() -> Nil)
  Detailed(run: fn(String, Int) -> Nil)
}
",
  )
  |> should.equal(
    dict.from_list([
      #(
        #("app", "Handler", "Simple", "run"),
        types.CallableFieldSignature(arity: 0, callbacks: []),
      ),
      #(
        #("app", "Handler", "Detailed", "run"),
        types.CallableFieldSignature(arity: 2, callbacks: []),
      ),
    ]),
  )
}

pub fn the_registry_maps_each_variant_to_its_type_test() {
  // A construction site names its variant while a `check` names the type.
  constructors_of(
    "
pub type Handler {
  Simple(run: fn() -> Nil)
  Detailed(run: fn() -> Nil)
}
",
  )
  |> list.map(fn(constructor) {
    #(constructor.name, constructor.type_name, constructor.index)
  })
  |> list.sort(fn(a, b) { int.compare(a.2, b.2) })
  |> should.equal([#("Simple", "Handler", 0), #("Detailed", "Handler", 1)])
}

pub fn callable_field_resolves_an_alias_test() {
  callable_fields(
    "
pub type Action = fn(String) -> Nil

pub type Handler {
  Handler(run: Action)
}
",
  )
  |> should.equal(
    dict.from_list([
      #(
        #("app", "Handler", "Handler", "run"),
        types.CallableFieldSignature(arity: 1, callbacks: []),
      ),
    ]),
  )
}

pub fn callable_fields_skip_unlabelled_and_plain_fields_test() {
  callable_fields(
    "
pub type Handler {
  Handler(fn() -> Nil, name: String)
}
",
  )
  |> should.equal(dict.new())
}

// Alias-aware return-type resolution (Fix A)
//
// Resolving a producer's return type to its underlying function type through
// module-local aliases, keeping callback positions.

fn alias_map_of(module: glance.Module) -> dict.Dict(String, glance.Type) {
  typedefs.type_alias_map(module.type_aliases)
}

fn return_type_of(module: glance.Module, name: String) -> glance.Type {
  let assert Ok(def) =
    list.find(module.functions, fn(d) { d.definition.name == name })
  let assert Some(rt) = def.definition.return
  rt
}

pub fn resolve_function_type_direct_alias_test() {
  let source =
    "
pub type R = fn() -> Nil
pub fn make() -> R { fn() { Nil } }
"
  let assert Ok(module) = glance.module(source)
  let map = alias_map_of(module)
  let rt = return_type_of(module, "make")
  typedefs.resolve_function_type(rt, map) |> should.be_ok()
  signatures.returned_callback_positions(rt, map) |> should.equal(Ok([]))
}

pub fn resolve_function_type_chained_alias_test() {
  let source =
    "
pub type A = B
pub type B = fn() -> Nil
pub fn make() -> A { fn() { Nil } }
"
  let assert Ok(module) = glance.module(source)
  let map = alias_map_of(module)
  typedefs.resolve_function_type(return_type_of(module, "make"), map)
  |> should.be_ok()
}

pub fn resolve_function_type_cyclic_alias_terminates_test() {
  let source =
    "
pub type A = B
pub type B = A
pub fn make() -> A { fn() { Nil } }
"
  let assert Ok(module) = glance.module(source)
  let map = alias_map_of(module)
  typedefs.resolve_function_type(return_type_of(module, "make"), map)
  |> should.be_error()
}

pub fn resolve_function_type_non_function_alias_test() {
  let source =
    "
pub type Id = Int
pub fn make() -> Id { 1 }
"
  let assert Ok(module) = glance.module(source)
  let map = alias_map_of(module)
  typedefs.resolve_function_type(return_type_of(module, "make"), map)
  |> should.be_error()
}

pub fn returned_callback_positions_operator_outer_test() {
  let source =
    "
pub type Op = fn(fn() -> Nil) -> Nil
pub fn make() -> Op { fn(_cb) { Nil } }
"
  let assert Ok(module) = glance.module(source)
  let map = alias_map_of(module)
  signatures.returned_callback_positions(return_type_of(module, "make"), map)
  |> should.equal(Ok([0]))
}

pub fn returned_callback_positions_nested_callback_alias_test() {
  // The layer the direct `fn(fn()->Nil)` test does NOT catch: the callback
  // argument is itself an alias, resolved through the alias map.
  let source =
    "
pub type Callback = fn() -> Nil
pub type Op = fn(Callback) -> Nil
pub fn make() -> Op { fn(_cb) { Nil } }
"
  let assert Ok(module) = glance.module(source)
  let map = alias_map_of(module)
  signatures.returned_callback_positions(return_type_of(module, "make"), map)
  |> should.equal(Ok([0]))
}

pub fn resolve_function_type_imported_alias_test() {
  // A return type that references an alias imported from another module is a
  // `NamedType(module: Some(_))`, absent from the local alias map → Error (G4).
  let source =
    "
import foo
pub fn make() -> foo.Resolver { todo }
"
  let assert Ok(module) = glance.module(source)
  let map = alias_map_of(module)
  typedefs.resolve_function_type(return_type_of(module, "make"), map)
  |> should.be_error()
}

// Alias-typed parameters in the registry
//
// A parameter spelled through a module-local `fn` alias is the callback its
// underlying type says it is. The registry resolves it at every depth: the
// parameter's own type, an alias of an alias, and the callback positions
// inside an operator parameter's own argument list.

fn params_of(
  source: String,
  function: String,
) -> List(signatures.ParameterInfo) {
  let assert Ok(module) = glance.module(source)
  let assert Some(params) =
    signatures.lookup(
      signatures.from_glance_module("m", module),
      QualifiedName(module: "m", function: function),
    )
  params
}

pub fn registry_reads_an_alias_typed_param_as_fn_typed_test() {
  let assert [param] =
    params_of(
      "
pub type Action = fn() -> Nil
pub fn run(action: Action) -> Nil { action() }
",
      "run",
    )
  param.is_fn_typed |> should.be_true
  param.is_annotated |> should.be_true
  param.is_operator |> should.be_false
  param.callback_positions |> should.equal([])
}

pub fn registry_reads_an_alias_of_an_alias_as_fn_typed_test() {
  let assert [param] =
    params_of(
      "
pub type Action = Runner
pub type Runner = fn() -> Nil
pub fn run(action: Action) -> Nil { action() }
",
      "run",
    )
  param.is_fn_typed |> should.be_true
}

pub fn registry_reads_an_alias_typed_operator_param_test() {
  // Both layers are aliases: the parameter's own type, and the callback it
  // takes. The callback position is read through the inner one.
  let assert [param] =
    params_of(
      "
pub type Callback = fn() -> Nil
pub type Op = fn(Callback) -> Nil
pub fn drive(op: Op) -> Nil { op(fn() { Nil }) }
",
      "drive",
    )
  param.is_fn_typed |> should.be_true
  param.is_operator |> should.be_true
  param.callback_positions |> should.equal([0])
}

pub fn registry_leaves_a_non_function_alias_first_order_test() {
  let assert [param] =
    params_of(
      "
pub type Id = Int
pub fn keep(id: Id) -> Id { id }
",
      "keep",
    )
  param.is_fn_typed |> should.be_false
  param.is_annotated |> should.be_true
}

pub fn operator_param_shapes_resolve_aliases_at_every_depth_test() {
  // `op`'s type, its callback, and that callback's own callback are each
  // spelled through an alias.
  let source =
    "
pub type Inner = fn() -> Nil
pub type Callback = fn(Inner) -> Nil
pub type Op = fn(Callback) -> Nil
pub fn drive(op: Op) -> Nil { todo }
"
  let assert Ok(module) = glance.module(source)
  let assert Ok(definition) =
    list.find(module.functions, fn(d) { d.definition.name == "drive" })
  signatures.operator_param_shapes(definition.definition, alias_map_of(module))
  |> should.equal(dict.from_list([#("op", [#(0, [0])])]))
}

// Parsing a dependency source tree
//
// Walking a dependency's `src/` on disk, using a temporary fake package
// directory, and folding what comes back into a registry.

fn registry_from_source_dir(
  source_dir: String,
) -> signatures.SignatureRegistry {
  use acc, module_path, _source_path, parsed <- signatures.fold_source_dir(
    source_dir,
    signatures.empty(),
  )
  case parsed {
    Ok(module) ->
      signatures.merge(acc, signatures.from_glance_module(module_path, module))
    Error(Nil) -> acc
  }
}

pub fn parse_source_dir_walks_dep_sources_test() {
  let dir = "/tmp/graded_signatures_test_pkgs"
  let _ = simplifile.delete(dir)
  let assert Ok(Nil) =
    simplifile.create_directory_all(dir <> "/fake_dep/src/fake")
  let assert Ok(Nil) =
    simplifile.write(
      dir <> "/fake_dep/src/fake/list.gleam",
      "pub fn map(items: List(a), f: fn(a) -> b) -> List(b) {
  todo
}
",
    )

  let registry = registry_from_source_dir(dir <> "/fake_dep/src")
  let params = signatures.lookup(registry, QualifiedName("fake/list", "map"))
  let assert Some([_items, f_param]) = params
  f_param.is_fn_typed |> should.be_true()
  f_param.position |> should.equal(1)

  let _ = simplifile.delete(dir)
  Nil
}

pub fn parse_source_dir_skips_missing_src_test() {
  let dir = "/tmp/graded_signatures_test_skip"
  let _ = simplifile.delete(dir)
  let assert Ok(Nil) = simplifile.create_directory_all(dir <> "/erlang_only")

  let registry = registry_from_source_dir(dir <> "/erlang_only/src")
  signatures.lookup(registry, QualifiedName("anything", "foo"))
  |> should.equal(None)

  let _ = simplifile.delete(dir)
  Nil
}

// Callback slots
//
// One slot per callback parameter position, named or not, for the binders a
// lifted operator abstracts over. The two existing readers are the slots' named
// part, and keep what they read.

// Each shape's slots from the glance function and from the registry, and what
// `ordered_callback_params` reads for it.
type SlotRow {
  SlotRow(
    params: String,
    function_slots: List(signatures.CallbackSlot),
    registry_slots: List(signatures.CallbackSlot),
    ordered_callback_params: List(String),
  )
}

fn slot_rows() -> List(SlotRow) {
  let named = signatures.NamedSlot
  let nameless = signatures.NamelessSlot
  [
    SlotRow("_f: fn() -> Nil", [nameless(0)], [nameless(0)], []),
    SlotRow("with _f: fn() -> Nil", [nameless(0)], [named(0, "with")], []),
    SlotRow(
      "_a: fn() -> Nil, b: fn() -> Nil",
      [nameless(0), named(1, "b")],
      [nameless(0), named(1, "b")],
      ["b"],
    ),
    SlotRow(
      "a: fn() -> Nil, _b: fn() -> Nil",
      [named(0, "a"), nameless(1)],
      [named(0, "a"), nameless(1)],
      ["a"],
    ),
    SlotRow("_x: Int, cb: fn() -> Nil", [named(1, "cb")], [named(1, "cb")], [
      "cb",
    ]),
    SlotRow("_x", [], [], []),
    SlotRow("_f: Action", [nameless(0)], [nameless(0)], []),
  ]
}

pub fn callback_slots_bind_every_callback_position_test() {
  list.each(slot_rows(), fn(row) {
    let source =
      "pub type Action = fn() -> Nil\npub fn f(" <> row.params <> ") { Nil }\n"
    let assert Ok(module) = glance.module(source)
    let assert [definition] = module.functions
    let alias_map = typedefs.type_alias_map(module.type_aliases)
    let registry = signatures.from_glance_module("m", module)
    let name = QualifiedName(module: "m", function: "f")
    #(
      row.params,
      signatures.function_callback_slots(
        definition.definition,
        alias_map,
        set.new(),
      ),
      signatures.callback_slots(registry, name, set.new()),
      signatures.ordered_callback_params(
        definition.definition,
        alias_map,
        set.new(),
      ),
    )
    |> should.equal(#(
      row.params,
      row.function_slots,
      row.registry_slots,
      row.ordered_callback_params,
    ))
  })
}

pub fn a_nameless_slot_is_bound_only_where_it_is_supplied_test() {
  // `(_a: fn() -> Nil, b: fn() -> Nil)`: a use site supplying only the second
  // callback binds `b` alone, one supplying both binds both, and one supplying
  // none still binds the named callback.
  let slots = [signatures.NamelessSlot(0), signatures.NamedSlot(1, "b")]
  signatures.supplied_slots(slots, [1])
  |> should.equal([signatures.NamedSlot(1, "b")])
  signatures.supplied_slots(slots, [0, 1]) |> should.equal(slots)
  signatures.supplied_slots(slots, [])
  |> should.equal([signatures.NamedSlot(1, "b")])
}
