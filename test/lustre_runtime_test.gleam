// What a call of a Lustre runtime function reads under the bundled catalog: a
// JavaScript project whose lustre, modem and lustre_http stubs have the
// published signatures of one release, its producers declared in the
// project's spec, and no line of its own over those packages.

import gleam/list
import gleam/string
import gleeunit/should
import graded
import graded/internal/types
import support

// lustre 5.7.1's signatures, its foreign types declared in place.
const lustre_root =
  "import lustre/effect.{type Effect}
import lustre/element.{type Element}

pub type App(arguments, model, message)

pub type Runtime(message)

pub type RuntimeMessage(message)

pub type Error {
  NotABrowser
}

@external(javascript, \"./lustre.ffi.mjs\", \"application\")
pub fn application(
  init init: fn(arguments) -> #(model, Effect(message)),
  update update: fn(model, message) -> #(model, Effect(message)),
  view view: fn(model) -> Element(message),
) -> App(arguments, model, message)

@external(javascript, \"./lustre.ffi.mjs\", \"element\")
pub fn element(view: Element(message)) -> App(arguments, Nil, message)

@external(javascript, \"./lustre.ffi.mjs\", \"start\")
pub fn start(
  app: App(arguments, model, message),
  onto selector: String,
  with arguments: arguments,
) -> Result(Runtime(message), Error)

@external(javascript, \"./lustre.ffi.mjs\", \"start_server_component\")
pub fn start_server_component(
  app: App(arguments, model, message),
  with arguments: arguments,
) -> Result(Runtime(message), Error)

@external(javascript, \"./lustre.ffi.mjs\", \"register\")
pub fn register(
  _app: App(Nil, model, message),
  _name: String,
) -> Result(Nil, Error)

@external(javascript, \"./lustre.ffi.mjs\", \"send\")
pub fn send(
  to runtime: Runtime(message),
  message message: RuntimeMessage(message),
) -> Nil
"

const lustre_effect =
  "import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}

pub type Effect(message)

pub type Json

pub type Selector(message)

@external(javascript, \"./effect.ffi.mjs\", \"none\")
pub fn none() -> Effect(message)

@external(javascript, \"./effect.ffi.mjs\", \"from\")
pub fn from(effect: fn(fn(message) -> Nil) -> Nil) -> Effect(message)

@external(javascript, \"./effect.ffi.mjs\", \"perform\")
pub fn perform(
  effect: Effect(message),
  dispatch: fn(message) -> Nil,
  emit: fn(String, Json) -> Nil,
  select: fn(Selector(message)) -> Nil,
  root: fn() -> Dynamic,
  provide: fn(String, Json) -> Nil,
  subscribe: fn(String, Decoder(message)) -> Nil,
  unsubscribe: fn(String) -> Nil,
) -> Nil
"

const lustre_element =
  "pub type Element(message)

@external(javascript, \"./element.ffi.mjs\", \"text\")
pub fn text(content: String) -> Element(message)
"

const late_callbacks =
  "  provide: fn(String, Json) -> Nil,
  subscribe: fn(String, Decoder(message)) -> Nil,
  unsubscribe: fn(String) -> Nil,
"

// A release's signatures: lustre 5.0.0 names the startup value `start_args`
// and `effect.perform` takes four callbacks; from 5.6.0 the startup value is
// `arguments`, and by 5.7.1 `perform` takes seven.
type Signatures {
  FromFiveZero
  FromFiveSeven
}

fn lustre_sources(signatures: Signatures) -> #(String, String) {
  case signatures {
    FromFiveSeven -> #(lustre_root, lustre_effect)
    FromFiveZero -> #(
      string.replace(lustre_root, "arguments", "start_args"),
      string.replace(lustre_effect, late_callbacks, ""),
    )
  }
}

fn perform_callbacks(signatures: Signatures) -> String {
  case signatures {
    FromFiveZero -> "dispatch, emit, select, root"
    FromFiveSeven ->
      "dispatch, emit, select, root, provide, subscribe, unsubscribe"
  }
}

const producers =
  "import lustre.{type App, type Runtime, type RuntimeMessage}
import lustre/effect.{type Effect}

@external(javascript, \"./producers.ffi.mjs\", \"quiet_runtime\")
pub fn quiet_runtime() -> Runtime(Nil)

@external(javascript, \"./producers.ffi.mjs\", \"loud_runtime\")
pub fn loud_runtime() -> Runtime(Nil)

@external(javascript, \"./producers.ffi.mjs\", \"quiet_message\")
pub fn quiet_message() -> RuntimeMessage(Nil)

@external(javascript, \"./producers.ffi.mjs\", \"http_message\")
pub fn http_message() -> RuntimeMessage(Nil)

@external(javascript, \"./producers.ffi.mjs\", \"loud_effect\")
pub fn loud_effect() -> Effect(Nil)

@external(javascript, \"./producers.ffi.mjs\", \"quiet_app\")
pub fn quiet_app() -> App(Nil, Nil, Nil)

@external(javascript, \"./producers.ffi.mjs\", \"loud_app\")
pub fn loud_app() -> App(Nil, Nil, Nil)
"

const producer_lines =
  "assume producers.quiet_runtime : [] where carries : []
assume producers.loud_runtime : [] where carries : [Stdout]
assume producers.quiet_message : [] where carries : []
assume producers.http_message : [] where carries : [Http]
assume producers.loud_effect : [] where carries : [Stdout]
assume producers.quiet_app : [] where carries : []
assume producers.loud_app : [] where carries : [Stdout]
"

// Pure named functions to hand `effect.perform` after the effect.
const callback_definitions =
  "fn dispatch(_message: Nil) -> Nil {
  Nil
}

fn emit(_name: String, _data: Json) -> Nil {
  Nil
}

fn select(_selector: Selector(Nil)) -> Nil {
  Nil
}

fn root() -> Dynamic {
  dynamic.nil()
}

fn provide(_key: String, _value: Json) -> Nil {
  Nil
}

fn subscribe(_key: String, _decoder: Decoder(Nil)) -> Nil {
  Nil
}

fn unsubscribe(_key: String) -> Nil {
  Nil
}

"

fn app_source(signatures: Signatures) -> String {
  let callbacks = perform_callbacks(signatures)
  "import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/io
import lustre
import lustre/effect.{type Json, type Selector}
import lustre/element
import producers

pub fn send_to_a_loud_runtime() {
  lustre.send(producers.loud_runtime(), producers.quiet_message())
}

pub fn send_a_loud_message() {
  lustre.send(producers.quiet_runtime(), producers.http_message())
}

pub fn send_quietly() {
  lustre.send(producers.quiet_runtime(), producers.quiet_message())
}

" <> callback_definitions <> "pub fn perform_a_loud_effect() {
  effect.perform(producers.loud_effect(), " <> callbacks <> ")
}

pub fn perform_no_effect() {
  effect.perform(effect.none(), " <> callbacks <> ")
}

pub fn register_a_quiet_app() {
  lustre.register(producers.quiet_app(), \"quiet-app\")
}

pub fn register_a_loud_app() {
  lustre.register(producers.loud_app(), \"loud-app\")
}

fn print_flag() -> Nil {
  io.println(\"flag\")
}

fn calling_its_flag() {
  lustre.application(
    fn(flag) {
      flag()
      #(Nil, effect.none())
    },
    fn(_, _) { #(Nil, effect.none()) },
    fn(_) { element.text(\"\") },
  )
}

pub fn start_an_element() {
  lustre.start(lustre.element(element.text(\"hello\")), \"#app\", Nil)
}

pub fn start_with_a_printing_flag() {
  lustre.start(calling_its_flag(), \"#app\", print_flag)
}

pub fn start_a_loud_app() {
  lustre.start(producers.loud_app(), \"#app\", Nil)
}

pub fn serve_an_element() {
  lustre.start_server_component(lustre.element(element.text(\"hello\")), Nil)
}

pub fn serve_with_a_printing_flag() {
  lustre.start_server_component(calling_its_flag(), print_flag)
}

pub fn serve_a_loud_app() {
  lustre.start_server_component(producers.loud_app(), Nil)
}
"
}

// A hex package the fixture installs: its name, version and modules.
type Package {
  Package(name: String, version: String, modules: List(#(String, String)))
}

fn lustre_package(version: String, signatures: Signatures) -> Package {
  let #(root_module, effect_module) = lustre_sources(signatures)
  Package("lustre", version, [
    #("lustre.gleam", root_module),
    #("lustre/effect.gleam", effect_module),
    #("lustre/element.gleam", lustre_element),
  ])
}

// A project installing the standard library and `packages`, whose own
// modules are `modules`, with the producers' lines and `spec`.
fn project(
  directory: String,
  packages: List(Package),
  modules: List(#(String, String)),
  spec: String,
) -> String {
  let installed = [Package("gleam_stdlib", "1.0.5", []), ..packages]
  let entries =
    list.map(installed, fn(package) {
      "  { name = \""
      <> package.name
      <> "\", version = \""
      <> package.version
      <> "\" },\n"
    })
  let records =
    list.map(installed, fn(package) {
      package.name <> " = \"" <> package.version <> "\"\n"
    })
  let package_files =
    list.flat_map(packages, fn(package) {
      let directory = "build/packages/" <> package.name
      [
        #(
          directory <> "/gleam.toml",
          "name = \""
            <> package.name
            <> "\"\nversion = \""
            <> package.version
            <> "\"\n",
        ),
        ..list.map(package.modules, fn(module) {
          #(directory <> "/src/" <> module.0, module.1)
        })
      ]
    })
  let root =
    support.write_fixture(directory, [
      #("app.graded", producer_lines <> spec),
      #(
        "gleam.toml",
        "name = \"app\"\nversion = \"1.0.0\"\ntarget = \"javascript\"\n",
      ),
      #("manifest.toml", "packages = [\n" <> string.concat(entries) <> "]\n"),
      #(
        "build/packages/packages.toml",
        "[packages]\n" <> string.concat(records),
      ),
      ..list.append(
        package_files,
        list.map(modules, fn(module) { #("src/" <> module.0, module.1) }),
      )
    ])
  support.install_stdlib(root)
  root
}

fn runtime_project(
  directory: String,
  version: String,
  signatures: Signatures,
  spec: String,
) -> String {
  project(
    directory,
    [lustre_package(version, signatures)],
    [#("producers.gleam", producers), #("app.gleam", app_source(signatures))],
    spec,
  )
}

// The releases whose signatures the rows run on, each installed at the
// version given.
const releases = [
  #("5.0.0", FromFiveZero),
  #("5.7.1", FromFiveSeven),
  #("5.8.0", FromFiveSeven),
]

fn directory(name: String, version: String) -> String {
  "build/lustre_runtime_" <> name <> "_" <> string.replace(version, ".", "_")
}

fn answers(version: String, signatures: Signatures) -> List(#(String, String)) {
  let root =
    runtime_project(directory("answers", version), version, signatures, "")
  let assert Ok(lines) = graded.inferred_lines(root)
  support.cleanup(root)
  list.filter_map(lines, fn(line) {
    case string.split_once(line, " : ") {
      Ok(#("effects app." <> function, effects)) -> Ok(#(function, effects))
      _ -> Error(Nil)
    }
  })
}

// Sending to a runtime runs the runtime and the message, and may reach code the
// runtime was never given; performing an effect runs it, with what the page
// installed earlier; registering an app runs it; starting an app runs the app
// and its startup value, a printing flag that `init` calls included.
pub fn a_runtime_function_reads_what_it_can_reach_test() {
  list.each(releases, fn(release) {
    let #(version, signatures) = release
    let answers = answers(version, signatures)
    [
      #("send_to_a_loud_runtime", "[Process, Stdout, Unknown]"),
      #("send_a_loud_message", "[Http, Process, Unknown]"),
      #("send_quietly", "[Process, Unknown]"),
      #("perform_a_loud_effect", "[Stdout, Unknown]"),
      #("perform_no_effect", "[Unknown]"),
      #("register_a_quiet_app", "[Dom, Unknown]"),
      #("register_a_loud_app", "[Dom, Stdout, Unknown]"),
      #("start_an_element", "[Dom, Process, Unknown]"),
      #("start_with_a_printing_flag", "[Dom, Process, Stdout, Unknown]"),
      #("start_a_loud_app", "[Dom, Process, Stdout, Unknown]"),
      #("serve_an_element", "[Process, Unknown]"),
      #("serve_with_a_printing_flag", "[Process, Stdout, Unknown]"),
      #("serve_a_loud_app", "[Process, Stdout, Unknown]"),
    ]
    |> list.each(fn(row) {
      let #(function, expected) = row
      #(version, function, list.key_find(answers, function))
      |> should.equal(#(version, function, Ok(expected)))
    })
  })
}

// A budget that admits `Unknown` still names every known label: a printing
// runtime's `send` fails `[Process, Unknown]` on the label the runtime
// carries, and a quiet one's passes.
pub fn a_send_to_a_printing_runtime_fails_a_budget_without_its_label_test() {
  list.each(releases, fn(release) {
    let #(version, signatures) = release
    let root =
      runtime_project(
        directory("budget", version),
        version,
        signatures,
        "check app.send_to_a_loud_runtime : [Process, Unknown]\ncheck app.send_quietly : [Process, Unknown]\n",
      )
    let assert Ok(results) = graded.check_project(root)
    support.cleanup(root)
    #(
      version,
      list.flat_map(results, fn(result) {
        list.map(result.violations, fn(violation) {
          #(violation.function, violation.explanation.actual)
        })
      }),
    )
    |> should.equal(
      #(version, [
        #("send_to_a_loud_runtime", types.from_labels(["Stdout"])),
      ]),
    )
  })
}

// modem 2.1.3's and lustre_http 1.1.1's signatures, as the records review them.
const modem =
  "import gleam/option.{type Option}
import lustre/effect.{type Effect}

@external(javascript, \"./modem.ffi.mjs\", \"push\")
pub fn push(
  path: String,
  query: Option(String),
  fragment: Option(String),
) -> Effect(msg)
"

const lustre_http =
  "import lustre/effect.{type Effect}

pub opaque type Expect(msg) {
  ExpectTextResponse(run: fn(Result(String, Nil)) -> msg)
}

@external(javascript, \"./lustre_http.ffi.mjs\", \"get\")
pub fn get(url: String, expect: Expect(msg)) -> Effect(msg)
"

const expectations =
  "import lustre_http.{type Expect}

@external(javascript, \"./expectations.ffi.mjs\", \"loud\")
pub fn loud() -> Expect(Nil)
"

const requests = "import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/option.{None}
import lustre/effect.{type Json, type Selector}
import lustre_http
import modem
import expectations

" <> callback_definitions <> "pub fn navigate() {
  effect.perform(
    modem.push(\"/next\", None, None),
    dispatch, emit, select, root, provide, subscribe, unsubscribe,
  )
}

pub fn build_a_loud_request() {
  lustre_http.get(\"/api\", expectations.loud())
}

pub fn perform_a_loud_request() {
  effect.perform(
    lustre_http.get(\"/api\", expectations.loud()),
    dispatch, emit, select, root, provide, subscribe, unsubscribe,
  )
}
"

// What the requests module reads with modem and lustre_http installed at the
// versions given, lustre at 5.8.0: each answer, and what `why` says the
// performed request contributes to `perform`.
fn requests_read(
  modem_version: String,
  lustre_http_version: String,
) -> #(List(#(String, String)), Result(String, Nil)) {
  let root =
    project(
      directory("requests", modem_version),
      [
        lustre_package("5.8.0", FromFiveSeven),
        Package("modem", modem_version, [#("modem.gleam", modem)]),
        Package("lustre_http", lustre_http_version, [
          #("lustre_http.gleam", lustre_http),
        ]),
      ],
      [
        #("producers.gleam", producers),
        #("expectations.gleam", expectations),
        #("requests.gleam", requests),
      ],
      "assume expectations.loud : [] where carries : [Stdout]\n",
    )
  let assert Ok(lines) = graded.inferred_lines(root)
  let assert Ok(why) = graded.run_why(root, "requests.perform_a_loud_request")
  support.cleanup(root)
  let answers =
    list.filter_map(lines, fn(line) {
      case string.split_once(line, " : ") {
        Ok(#("effects requests." <> function, effects)) ->
          Ok(#(function, effects))
        _ -> Error(Nil)
      }
    })
  let contribution =
    string.split(why, "\n")
    |> list.find_map(fn(line) {
      case string.trim(line) {
        "passes what `lustre_http.get` returns to `lustre/effect.perform`, which may run it, with " <> effects ->
          Ok(effects)
        _ -> Error(Nil)
      }
    })
  #(answers, contribution)
}

// On the releases the records cover, performing a navigation charges the
// `Dom` its effect carries, and a request carries its expectation's `Stdout`
// to where it is performed. Past them, the navigation's effect is undescribed
// and the expectation is charged where the request is built; the performing
// function's total is the same.
pub fn modem_and_lustre_http_read_their_contracts_on_reviewed_releases_test() {
  [
    #("2.1.3", "1.1.1", "[Dom, Unknown]", "[Http]", "effects [Http, Stdout]"),
    #(
      "2.1.4",
      "1.1.2",
      "[Unknown]",
      "[Http, Stdout]",
      "unresolved effects [Unknown]",
    ),
  ]
  |> list.each(fn(row) {
    let #(modem_version, lustre_http_version, navigate, build, contribution) =
      row
    let #(answers, performed) =
      requests_read(modem_version, lustre_http_version)
    #(
      modem_version,
      lustre_http_version,
      list.key_find(answers, "navigate"),
      list.key_find(answers, "build_a_loud_request"),
      list.key_find(answers, "perform_a_loud_request"),
      performed,
    )
    |> should.equal(#(
      modem_version,
      lustre_http_version,
      Ok(navigate),
      Ok(build),
      Ok("[Http, Stdout, Unknown]"),
      Ok(contribution),
    ))
  })
}
