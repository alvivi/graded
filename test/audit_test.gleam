// A bundled catalog file's audit record: how it reads, which installed
// versions it speaks for, and what a call reads where it does and where it
// does not.

import glance
import gleam/dict

import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/set
import gleam/string
import gleeunit/should
import graded
import graded/internal/annotation
import graded/internal/audit.{
  AuditError, ConstantCarries, ContainerResult, ContainerType, Coverage,
  ReviewedContract, ReviewedName, Unreviewed,
}
import graded/internal/checker
import graded/internal/effect_term
import graded/internal/effects
import graded/internal/signatures
import graded/internal/typedefs
import graded/internal/typeinfo
import graded/internal/types.{QualifiedName}
import simplifile
import support

// The reader

const record =
  "// a review of fake 1.0.0 and 1.0.2
covers 1.0.0, 1.0.2 to 1.0.4
contract fake/str.each(items: [items], f: [f]) : [f] where runs : [], relay : f(items)
reviewed fake/str.inspect
container fake/box.Box
constant fake/decode.int : []
container_result fake/str.wrap

unreviewed fake/str.zip : not in the reviewed versions
"

pub fn the_reader_reads_every_kind_of_entry_test() {
  let assert Ok(file) = audit.parse(record)
  let covers =
    Coverage(ranges: [#(#(1, 0, 0), #(1, 0, 0)), #(#(1, 0, 2), #(1, 0, 4))])
  let assert [
    ReviewedContract(assume:, covers: contract_covers),
    ReviewedName(name: reviewed, covers: reviewed_covers),
    ContainerType(module: "fake/box", name: "Box", covers: container_covers),
    ConstantCarries(name: constant, carried:, covers: constant_covers),
    ContainerResult(name: wrapping, covers: result_covers),
    Unreviewed(path: "fake/str.zip", reason: "not in the reviewed versions"),
  ] = file.entries
  [
    contract_covers,
    reviewed_covers,
    container_covers,
    constant_covers,
    result_covers,
  ]
  |> list.all(fn(entry) { entry == covers })
  |> should.be_true
  annotation.assume_qualified_name(assume)
  |> should.equal(Ok(QualifiedName("fake/str", "each")))
  assume.contract.runs |> should.equal(Some([]))
  assume.contract.relays
  |> should.equal([types.Relay(callback: "f", positions: [Some("items")])])
  reviewed |> should.equal(QualifiedName("fake/str", "inspect"))
  constant |> should.equal(QualifiedName("fake/decode", "int"))
  carried |> should.equal(effect_term.pure())
  wrapping |> should.equal(QualifiedName("fake/str", "wrap"))
  audit.contracts(file) |> should.equal([assume])
}

pub fn an_entry_before_any_covers_line_does_not_read_test() {
  audit.parse("reviewed fake/str.inspect\ncovers 1.0.0\n")
  |> should.equal(Error(AuditError(1, "reviewed fake/str.inspect")))
}

pub fn a_malformed_line_does_not_read_test() {
  [
    #("covers 1.0\n", "covers 1.0"),
    #("covers 1.0.0\ncontract fake/str : []\n", "contract fake/str : []"),
    #("covers 1.0.0\nreviewed fake\n", "reviewed fake"),
    #("covers 1.0.0\nconstant fake/d.int\n", "constant fake/d.int"),
    #("covers 1.0.0\nunreviewed fake/str.zip\n", "unreviewed fake/str.zip"),
    #("covers 1.0.0\nshipped fake/str.zip\n", "shipped fake/str.zip"),
  ]
  |> list.each(fn(case_) {
    let #(input, line) = case_
    let assert Error(AuditError(_, content)) = audit.parse(input)
    content |> should.equal(line)
  })
}

// Which installed versions a record speaks for

pub fn a_record_speaks_for_the_versions_it_covers_only_test() {
  let assert Ok(file) = audit.parse(record)
  let reviewed_at = fn(version) {
    audit.applicable(file, version).reviewed
    |> set.to_list
    |> list.map(fn(name) { name.module <> "." <> name.function })
    |> list.sort(string.compare)
  }
  let all = ["fake/str.each", "fake/str.inspect", "fake/str.wrap"]
  reviewed_at(#(1, 0, 0)) |> should.equal(all)
  reviewed_at(#(1, 0, 3)) |> should.equal(all)
  reviewed_at(#(1, 0, 4)) |> should.equal(all)
  reviewed_at(#(1, 0, 1)) |> should.equal([])
  reviewed_at(#(1, 0, 5)) |> should.equal([])
  reviewed_at(#(0, 9, 9)) |> should.equal([])
  let at_one = audit.applicable(file, #(1, 0, 0))
  at_one.containers |> should.equal(set.from_list([#("fake/box", "Box")]))
  at_one.constants
  |> dict.to_list
  |> should.equal([#(QualifiedName("fake/decode", "int"), effect_term.pure())])
  at_one.container_results
  |> should.equal(set.from_list([QualifiedName("fake/str", "wrap")]))
  audit.applicable(file, #(1, 0, 5)).containers |> should.equal(set.new())
}

// The loader

const catalog_line = "assume fake/str : []\n"

const sidecar =
  "covers 1.0.0 to 1.0.2\nreviewed fake/str.inspect\ncontainer fake/str.Box\n"

fn installed(root: String, version: String) -> effects.BundledCatalog {
  installed_with(root, version, effects.trusting_reading())
}

fn installed_with(
  root: String,
  version: String,
  reading: effects.SpecReading,
) -> effects.BundledCatalog {
  let root =
    support.write_fixture(root, [
      #("catalog/fake@1.0.0.graded", catalog_line),
      #("catalog/fake@1.0.0.audit", sidecar),
      #(
        "manifest.toml",
        "packages = [\n  { name = \"fake\", version = \""
          <> version
          <> "\", build_tools = [\"gleam\"], requirements = [], otp_app = \"fake\", source = \"hex\", outer_checksum = \"00\" },\n]\n",
      ),
    ])
  let assert Ok(files) = effects.bundled_catalog_files(root <> "/catalog")
  let catalog =
    effects.load_project_catalog(files, root <> "/manifest.toml", reading)
  support.cleanup(root)
  catalog
}

pub fn a_record_applies_to_an_installed_version_it_covers_test() {
  let catalog = installed("build/audit_loader_covered", "1.0.1")
  catalog.audit.reviewed
  |> should.equal(set.from_list([QualifiedName("fake/str", "inspect")]))
  catalog.audit.containers
  |> should.equal(set.from_list([#("fake/str", "Box")]))
}

pub fn a_newer_installed_version_than_the_record_covers_is_unaudited_test() {
  // The 1.0.0 catalog file serves 1.0.3 too, but the review stops at 1.0.2.
  let catalog = installed("build/audit_loader_past", "1.0.3")
  catalog.audit |> should.equal(audit.empty())
}

// What a call reads. No types are read, so a list running `loud` reads its
// result unknown beside its cost.

const runs = ["Stdout", "Unknown"]

fn knowledge_base(
  version: String,
  written: List(String),
) -> effects.KnowledgeBase {
  let reading = effects.trusting_reading()
  let catalog =
    installed_with("build/audit_calls_" <> version, version, reading)
  let parse = fn(line) {
    let assert Ok(types.GradedFile(lines: [types.AssumeLine(assume, _)])) =
      annotation.parse_file(line)
    assume
  }
  effects.knowledge_base_from_catalog(
    "build/audit_no_packages",
    catalog,
    dict.new(),
    reading,
  )
  |> effects.with_assumes(
    [parse("assume app/ffi.shout : [Stdout]"), ..list.map(written, parse)],
    types.UserAssume,
  )
}

fn registry() -> signatures.SignatureRegistry {
  let assert Ok(module) =
    glance.module(
      "pub fn inspect(x: List(fn() -> Nil)) -> String {\n  \"\"\n}\n\npub fn show(x: List(fn() -> Nil)) -> String {\n  \"\"\n}\n",
    )
  signatures.from_glance_module("fake/str", module)
  |> signatures.with_types(typedefs.from_module(
    "fake/str",
    module,
    set.from_list(["erlang"]),
  ))
}

fn answer(
  knowledge_base: effects.KnowledgeBase,
  call: String,
) -> types.EffectSet {
  let assert Ok(module) =
    glance.module(
      "import app/ffi\nimport fake/str\n\nfn loud() -> Nil {\n  ffi.shout()\n}\n\npub fn go() -> String {\n  "
      <> call
      <> "\n}\n",
    )
  let assert [annotation] =
    checker.infer(
      module,
      "app",
      knowledge_base,
      [],
      registry(),
      typeinfo.no_reading(),
      types.all_targets(),
    )
  effect_term.to_effect_set(annotation.effects)
}

pub fn a_reviewed_name_reads_no_run_within_the_record_test() {
  knowledge_base("1.0.1", [])
  |> answer("str.inspect([loud])")
  |> should.equal(types.from_labels([]))
}

pub fn a_name_the_record_does_not_list_runs_its_arguments_test() {
  knowledge_base("1.0.1", [])
  |> answer("str.show([loud])")
  |> should.equal(types.from_labels(runs))
}

pub fn a_reviewed_name_runs_its_arguments_past_the_record_test() {
  knowledge_base("1.0.3", [])
  |> answer("str.inspect([loud])")
  |> should.equal(types.from_labels(runs))
}

pub fn a_written_line_over_a_reviewed_name_keeps_its_own_default_test() {
  knowledge_base("1.0.1", ["assume fake/str.inspect : []"])
  |> answer("str.inspect([loud])")
  |> should.equal(types.from_labels(runs))
  knowledge_base("1.0.1", [
    "assume fake/str.inspect(x: [x]) : [] where runs : []",
  ])
  |> answer("str.inspect([loud])")
  |> should.equal(types.from_labels([]))
}

// The records graded ships

pub fn every_bundled_record_reads_beside_its_catalog_file_test() {
  let directory = support.catalog_directory()
  let assert Ok(paths) = simplifile.get_files(directory)
  let catalog =
    list.filter(paths, string.ends_with(_, ".graded"))
    |> list.sort(string.compare)
  let records =
    list.filter(paths, string.ends_with(_, ".audit"))
    |> list.sort(string.compare)
  list.map(records, fn(path) { string.drop_end(path, 6) })
  |> should.equal(list.map(catalog, fn(path) { string.drop_end(path, 7) }))
  list.each(records, fn(path) {
    let assert Ok(text) = simplifile.read(path)
    case audit.parse(text) {
      Ok(_) -> Nil
      Error(AuditError(line_number:, content:)) ->
        panic as {
          path <> ":" <> string.inspect(line_number) <> ": " <> content
        }
    }
  })
}

pub fn every_bundled_record_names_what_its_catalog_file_answers_for_test() {
  let directory = support.catalog_directory()
  let assert Ok(paths) = simplifile.get_files(directory)
  list.filter(paths, string.ends_with(_, ".audit"))
  |> list.each(fn(path) {
    let assert Ok(text) = simplifile.read(path)
    let assert Ok(file) = audit.parse(text)
    let assert Ok(catalog_text) =
      simplifile.read(string.drop_end(path, 6) <> ".graded")
    let assert Ok(catalog) = annotation.parse_catalog(catalog_text)
    let answered = answered_paths(catalog)
    list.each(file.entries, fn(entry) {
      case named(entry) {
        None -> Nil
        Some(name) ->
          case
            set.contains(answered, name.module)
            || set.contains(answered, name.module <> "." <> name.function)
          {
            True -> Nil
            False ->
              panic as {
                path
                <> " names "
                <> name.module
                <> "."
                <> name.function
                <> ", which its catalog file does not answer for"
              }
          }
      }
    })
  })
}

// gleam_stdlib's record covers every release from 1.0.0 to 1.2.0, and
// `gleam/dynamic/decode.identity`, added in 1.2.0, on 1.2.0 alone.
pub fn the_standard_library_record_covers_each_release_it_reviewed_test() {
  let file = bundled_record("gleam_stdlib@1.0.0")
  let covered = fn(version) {
    let applicable = audit.applicable(file, version)
    #(
      set.contains(applicable.reviewed, QualifiedName("gleam/io", "println")),
      set.contains(
        applicable.container_results,
        QualifiedName("gleam/dynamic/decode", "identity"),
      ),
    )
  }
  [
    #(#(1, 0, 0), #(True, False)),
    #(#(1, 0, 5), #(True, False)),
    #(#(1, 1, 0), #(True, False)),
    #(#(1, 2, 0), #(True, True)),
    #(#(1, 1, 1), #(False, False)),
    #(#(1, 2, 1), #(False, False)),
    #(#(1, 3, 0), #(False, False)),
  ]
  |> list.each(fn(row) {
    let #(version, _) = row
    #(version, covered(version)) |> should.equal(row)
  })
}

// lustre's record stages the runtime contracts, each reviewed on every release
// it covers and on no later one; `lustre.register` is listed unreviewed and is
// reviewed on none.
pub fn the_lustre_record_reviews_its_runtime_contracts_test() {
  let file = bundled_record("lustre@5.0.0")
  let runtime = [
    QualifiedName("lustre", "send"),
    QualifiedName("lustre", "start"),
    QualifiedName("lustre", "start_server_component"),
    QualifiedName("lustre/effect", "perform"),
  ]
  audit.contracts(file)
  |> list.filter(fn(assume) {
    annotation.assume_qualified_name(assume)
    |> result.map(list.contains(runtime, _))
    |> result.unwrap(False)
  })
  |> list.map(annotation.format_assume)
  |> should.equal([
    "assume lustre.send(runtime: [r], message: [m]) : [Process, Unknown] where runs : [r, m]",
    "assume lustre.start(app: [a], with: [s]) : [Dom, Process, Unknown] where runs : [a, s]",
    "assume lustre.start_server_component(app: [a], with: [s]) : [Process, Unknown] where runs : [a, s]",
    "assume lustre/effect.perform(effect: [e]) : [Unknown] where runs : [e]",
  ])
  [
    #(#(5, 0, 0), True),
    #(#(5, 7, 1), True),
    #(#(5, 8, 0), True),
    #(#(5, 9, 0), False),
  ]
  |> list.each(fn(row) {
    let #(version, reviewed) = row
    let applicable = audit.applicable(file, version)
    #(version, list.map(runtime, set.contains(applicable.reviewed, _)))
    |> should.equal(#(version, list.map(runtime, fn(_) { reviewed })))
  })
  let register = QualifiedName("lustre", "register")
  list.any(file.entries, fn(entry) {
    case entry {
      Unreviewed(path: "lustre.register", ..) -> True
      _ -> False
    }
  })
  |> should.be_true
  [#(5, 9, 0), ..list.flat_map(file.entries, covered_versions)]
  |> list.unique
  |> list.filter(fn(version) {
    set.contains(audit.applicable(file, version).reviewed, register)
  })
  |> should.equal([])
}

// The record beside the bundled catalog file `name`.
fn bundled_record(name: String) -> audit.AuditFile {
  let assert Ok(text) =
    simplifile.read(support.catalog_directory() <> "/" <> name <> ".audit")
  let assert Ok(file) = audit.parse(text)
  file
}

// The attribute builders lustre 5.8.0 adds.
const attributes_added_in_five_eight =
  "
accumulate additive alignment_baseline amplitude attribute_name attribute_type
azimuth base_frequency baseline_shift begin bias by calc_mode cite clip
clip_path clip_path_units clip_rule color color_interpolation
color_interpolation_filters cursor cx cy d diffuse_constant direction display
divisor dominant_baseline dur dx dy e edge_mode elevation end exponent fill
fill_opacity fill_rule filter filter_units flood_color flood_opacity
font_family font_size font_size_adjust font_stretch font_style font_variant
font_weight font_width fr from fx fy glyph_orientation_horizontal
glyph_orientation_vertical gradient_transform gradient_units image_rendering
in2 in_ intercept k1 k2 k3 k4 kernel_matrix kernel_unit_length key_points
key_splines key_times length_adjust letter_spacing lighting_color
limiting_cone_angle marker_end marker_height marker_mid marker_start
marker_units marker_width mask mask_content_units mask_units mode num_octaves
offset opacity operator order orient origin overflow paint_order path
path_length pattern_content_units pattern_transform pattern_units
pointer_events points points_at_x points_at_y points_at_z preserve_alpha
preserve_aspect_ratio primitive_units r radius ref_x ref_y repeat_count
repeat_dur required_extensions required_features restart result rotate rx ry
scale seed shape_rendering side slope spacing specular_constant
specular_exponent spread_method start_offset std_deviation stitch_tiles
stop_color stop_opacity stroke stroke_dasharray stroke_dashoffset
stroke_linecap stroke_linejoin stroke_miterlimit stroke_opacity stroke_width
surface_scale system_language table_values target_x target_y text_anchor
text_decoration text_length text_overflow text_rendering to transform
transform_origin unicode_bidi values vector_effect version view_box visibility
white_space word_spacing writing_mode x x1 x2 x_channel_selector y y1 y2
y_channel_selector z
"

// On 5.8.0, lustre's record covers what it covers on 5.7.1 and the names 5.8.0
// adds: the attribute builders and `event.on_double_click`, which hold what
// they are given, and `server_component.provides`, reviewed, the one name its
// `reviewed` entries add. No new name applies on 5.7.1 or on 5.9.0, nothing
// applies on 5.8.1, and every block the release extends applies on it and
// not on 5.9.0.
pub fn the_lustre_record_covers_the_names_five_eight_adds_test() {
  let file = bundled_record("lustre@5.0.0")
  let builders =
    string.split(attributes_added_in_five_eight, on: "\n")
    |> list.flat_map(string.split(_, on: " "))
    |> list.filter(fn(name) { name != "" })
    |> list.map(QualifiedName("lustre/attribute", _))
    |> list.prepend(QualifiedName("lustre/event", "on_double_click"))
    |> set.from_list
  let provides = QualifiedName("lustre/server_component", "provides")
  let added = set.insert(builders, provides)
  set.size(builders) |> should.equal(177)
  let before = audit.applicable(file, #(5, 7, 1))
  let after = audit.applicable(file, #(5, 8, 0))
  after.container_results
  |> should.equal(set.union(before.container_results, builders))
  after.reviewed |> should.equal(set.union(before.reviewed, added))
  set.difference(
    reviewed_entries_at(file, #(5, 8, 0)),
    reviewed_entries_at(file, #(5, 7, 1)),
  )
  |> should.equal(set.from_list([provides]))
  set.intersection(before.reviewed, added) |> should.equal(set.new())
  audit.applicable(file, #(5, 8, 1)) |> should.equal(audit.empty())
  let later = audit.applicable(file, #(5, 9, 0))
  set.intersection(later.reviewed, added) |> should.equal(set.new())
  // One name from each block, by its first release.
  [
    QualifiedName("lustre", "application"),
    QualifiedName("lustre/attribute", "abbr"),
    QualifiedName("lustre/dev/query", "has"),
    QualifiedName("lustre/component", "delegates_focus"),
    QualifiedName("lustre/attribute", "as_"),
    QualifiedName("lustre", "factory"),
    QualifiedName("lustre/component", "on_adopt"),
    QualifiedName("lustre/attribute", "closedby"),
  ]
  |> list.each(fn(name) {
    #(
      name,
      set.contains(after.reviewed, name),
      set.contains(later.reviewed, name),
    )
    |> should.equal(#(name, True, False))
  })
  // The block that ends at 5.5.2 stays there.
  let ended = QualifiedName("lustre/component", "new")
  #(
    set.contains(audit.applicable(file, #(5, 5, 2)).reviewed, ended),
    set.contains(after.reviewed, ended),
  )
  |> should.equal(#(True, False))
}

// The names the record's `reviewed` entries list over `version`, every other
// kind of entry left out.
fn reviewed_entries_at(
  file: audit.AuditFile,
  version: audit.Version,
) -> set.Set(types.QualifiedName) {
  list.filter_map(file.entries, fn(entry) {
    case entry {
      ReviewedName(name:, ..) ->
        case
          audit.applicable(audit.AuditFile([entry]), version).reviewed
          |> set.contains(name)
        {
          True -> Ok(name)
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
  |> set.from_list
}

// Each modem and lustre_http record speaks for every name it lists on the
// releases it covers, and for none on the others: modem 2.0.0's record covers
// 2.0.0 alone.
pub fn the_modem_and_lustre_http_records_cover_their_releases_test() {
  [
    #("modem@2.0.0", [
      #(#(2, 0, 0), True),
      #(#(2, 0, 1), False),
      #(#(2, 0, 2), False),
    ]),
    #("modem@2.1.0", [
      #(#(2, 1, 0), True),
      #(#(2, 1, 1), True),
      #(#(2, 1, 2), True),
      #(#(2, 1, 3), True),
      #(#(2, 1, 4), False),
    ]),
    #("lustre_http@1.0.0", [
      #(#(1, 0, 0), True),
      #(#(1, 1, 0), True),
      #(#(1, 1, 1), True),
      #(#(1, 1, 2), False),
    ]),
  ]
  |> list.each(fn(record) {
    let #(name, rows) = record
    let file = bundled_record(name)
    let listed =
      list.filter_map(file.entries, fn(entry) {
        option.to_result(named(entry), Nil)
      })
      |> set.from_list
    list.each(rows, fn(row) {
      let #(version, covered) = row
      let reviewed = audit.applicable(file, version).reviewed
      #(name, version, reviewed == listed, set.is_empty(reviewed))
      |> should.equal(#(name, version, covered, !covered))
    })
  })
}

fn answered_paths(catalog: types.GradedFile) -> set.Set(String) {
  list.fold(catalog.lines, set.new(), fn(acc, line) {
    case line {
      types.AssumeLine(assume, _) ->
        case assume.target, annotation.assume_qualified_name(assume) {
          types.ModuleAssume, _ -> set.insert(acc, assume.module)
          types.FunctionAssume(_), Ok(name) ->
            set.insert(acc, name.module <> "." <> name.function)
          types.FunctionAssume(_), Error(Nil) -> acc
        }
      _ -> acc
    }
  })
}

fn named(entry: audit.AuditEntry) -> option.Option(types.QualifiedName) {
  case entry {
    ReviewedContract(assume:, ..) ->
      annotation.assume_qualified_name(assume) |> option.from_result
    ReviewedName(name:, ..) | ContainerResult(name:, ..) -> Some(name)
    ConstantCarries(name:, ..) -> Some(name)
    ContainerType(..) | Unreviewed(..) -> None
  }
}

// What the catalog publishes

pub fn every_published_contract_is_the_one_its_record_staged_test() {
  let directory = support.catalog_directory()
  let assert Ok(paths) = simplifile.get_files(directory)
  list.filter(paths, string.ends_with(_, ".audit"))
  |> list.each(fn(path) {
    let assert Ok(text) = simplifile.read(path)
    let assert Ok(file) = audit.parse(text)
    let staged =
      audit.contracts(file)
      |> list.filter_map(fn(assume) {
        annotation.assume_qualified_name(assume)
        |> result.map(fn(name) { #(name, assume) })
      })
    let catalog_path = string.drop_end(path, 6) <> ".graded"
    let assert Ok(catalog_text) = simplifile.read(catalog_path)
    let assert Ok(catalog) = annotation.parse_catalog(catalog_text)
    let published =
      annotation.extract_assumes(catalog)
      |> list.filter(fn(assume) { assume.contract != types.no_contract })
      |> list.filter_map(fn(assume) {
        annotation.assume_qualified_name(assume)
        |> result.map(fn(name) { #(name, assume) })
      })
    // Each line carrying a contract states exactly what the review staged,
    // and every staged contract is published.
    #(catalog_path, list.sort(published, by_name))
    |> should.equal(#(catalog_path, list.sort(staged, by_name)))
    // And each is a name the record reviews at a version it covers, so the
    // catalog's no-run default speaks for it there.
    let reviewed =
      file.entries
      |> list.flat_map(covered_versions)
      |> list.unique
      |> list.fold(set.new(), fn(acc, version) {
        set.union(acc, audit.applicable(file, version).reviewed)
      })
    list.each(published, fn(entry) {
      #(entry.0, set.contains(reviewed, entry.0))
      |> should.equal(#(entry.0, True))
    })
  })
}

fn by_name(
  left: #(types.QualifiedName, types.AssumeAnnotation),
  right: #(types.QualifiedName, types.AssumeAnnotation),
) -> order.Order {
  string.compare(
    left.0.module <> "." <> left.0.function,
    right.0.module <> "." <> right.0.function,
  )
}

fn covered_versions(entry: audit.AuditEntry) -> List(audit.Version) {
  let ends = fn(coverage: audit.Coverage) {
    list.flat_map(coverage.ranges, fn(range) { [range.0, range.1] })
  }
  case entry {
    ReviewedContract(covers:, ..)
    | ReviewedName(covers:, ..)
    | ContainerType(covers:, ..)
    | ConstantCarries(covers:, ..)
    | ContainerResult(covers:, ..) -> ends(covers)
    Unreviewed(..) -> []
  }
}

// On Erlang, `gleam/dict.map_values` and `gleam/dict.fold` run their Gleam
// bodies, which hand a closure calling the caller's callback to the private
// `do_map_values` and `do_fold`. The catalog publishes those helpers' contracts
// so the walked body binds that closure through them, its parameters receiving
// the dictionary's entries. `map_values` then reads exactly; `fold`'s closure
// also passes its accumulator, which no relay maps, so calling the caller's
// callback with it reads `[Unknown]`.
pub fn a_private_helper_a_fallback_body_reaches_is_published_test() {
  let knowledge_base = support.knowledge_base()
  let do_fold = QualifiedName("gleam/dict", "do_fold")
  effects.audited_catalog_answer(knowledge_base, do_fold) |> should.be_true
  let assert Some(#(contract, _bounds)) =
    effects.winning_contract(knowledge_base, do_fold)
  contract.relays
  |> should.equal([
    types.Relay(callback: "fun", positions: [Some("dict"), Some("dict"), None]),
  ])
  let root =
    support.write_fixture("build/audit_private_helper", [
      #("gleam.toml", "name = \"app\"\nversion = \"1.0.0\"\n"),
      #(
        "manifest.toml",
        "packages = [\n  { name = \"gleam_stdlib\", version = \"1.0.5\" },\n]\n",
      ),
      #(
        "src/app.gleam",
        "import gleam/dict\n\npub fn bump(d: dict.Dict(String, Int)) -> dict.Dict(String, Int) {\n  dict.map_values(d, fn(_key, value) { value + 1 })\n}\n\npub fn sum(d: dict.Dict(String, Int)) -> Int {\n  dict.fold(d, 0, fn(acc, _key, value) { acc + value })\n}\n",
      ),
    ])
  support.install_stdlib(root)
  let assert Ok(lines) = graded.inferred_lines(root)
  support.cleanup(root)
  lines
  |> should.equal(["effects app.bump : []", "effects app.sum : [Unknown]"])
}
