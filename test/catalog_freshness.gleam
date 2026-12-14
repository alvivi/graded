// List each bundled catalog package's newest stable hex release, and whether
// the audit record beside the catalog file the loader selects for it covers
// that release.
//
// Lives under `test/` so it never reaches the published package. Run it from
// the repository root with `gleam run -m catalog_freshness`; it asks hex.pm
// through `curl`, and exits non-zero when a row could not be read.

import gleam/dynamic/decode
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set
import gleam/string
import graded/internal/audit
import graded/internal/effects
import shellout
import simplifile

const catalog_directory = "priv/catalog"

// What one package's row says about its newest stable release.
pub type Row {
  // The audit beside the selected catalog file covers the release.
  Covered(release: String, audit: String, selection: Selection)
  // That audit has no entry that applies to the release.
  Uncovered(release: String, audit: String, selection: Selection)
  // The catalog bundles no file for the package.
  NotBundled(release: String)
  // No audit record sits beside the selected catalog file.
  AuditMissing(release: String, audit: String)
  // The audit record does not parse.
  AuditUnreadable(release: String, audit: String, line: Int)
  // The release hex.pm names is not a `major.minor.patch` version.
  ReleaseUnreadable(release: String)
  // hex.pm names no stable release of the package.
  NoStableRelease
  // hex.pm's answer is not the package description expected.
  AnswerUnreadable(reason: String)
  // The request to hex.pm failed.
  RequestFailed(reason: String)
}

// Which of the loader's rules selected the catalog file.
pub type Selection {
  // The highest bundled version at or below the release.
  AtOrBelow
  // None is at or below it, so the highest bundled stands in.
  HighestBundled
}

pub fn main() -> Nil {
  case effects.bundled_catalog_files(catalog_directory) {
    Error(cause) -> {
      io.println_error(
        "could not read "
        <> catalog_directory
        <> ": "
        <> simplifile.describe_error(cause),
      )
      halt(1)
    }
    Ok(files) -> {
      let rows =
        list.map(packages(files), fn(package) {
          let row = case latest_stable(package) {
            Ok(release) -> freshness(files, read, package, release)
            Error(row) -> row
          }
          io.println(render(package, row))
          row
        })
      case list.all(rows, is_read) {
        True -> Nil
        False -> halt(1)
      }
    }
  }
}

// The packages the catalog bundles a file for, sorted.
pub fn packages(files: List(effects.CatalogFile)) -> List(String) {
  list.map(files, fn(file) { file.package })
  |> set.from_list
  |> set.to_list
  |> list.sort(string.compare)
}

// Whether the audit record beside the catalog file the loader selects for
// `package` at `release` has an entry that applies to it. `read` gives an
// audit record's text by its path.
pub fn freshness(
  files: List(effects.CatalogFile),
  read: fn(String) -> Result(String, Nil),
  package: String,
  release: String,
) -> Row {
  case version(release), effects.select_catalog_file(files, package, release) {
    Error(Nil), _ -> ReleaseUnreadable(release)
    Ok(_), Error(Nil) -> NotBundled(release)
    Ok(parsed), Ok(chosen) -> {
      let path = string.drop_end(chosen.file.path, 7) <> ".audit"
      let selection = case chosen {
        effects.Selected(..) -> AtOrBelow
        effects.HighestBundled(..) -> HighestBundled
      }
      case read(path) |> result.map(audit.parse) {
        Error(Nil) -> AuditMissing(release, path)
        Ok(Error(audit.AuditError(line_number:, ..))) ->
          AuditUnreadable(release, path, line_number)
        Ok(Ok(record)) ->
          case audit.applicable(record, parsed) == audit.empty() {
            True -> Uncovered(release, path, selection)
            False -> Covered(release, path, selection)
          }
      }
    }
  }
}

fn version(release: String) -> Result(audit.Version, Nil) {
  case list.map(string.split(release, "."), int.parse) {
    [Ok(major), Ok(minor), Ok(patch)] -> Ok(#(major, minor, patch))
    _ -> Error(Nil)
  }
}

fn read(path: String) -> Result(String, Nil) {
  simplifile.read(path) |> result.replace_error(Nil)
}

fn latest_stable(package: String) -> Result(String, Row) {
  use body <- result.try(
    shellout.command(
      run: "curl",
      with: [
        "--silent",
        "--show-error",
        "--fail",
        "--max-time",
        "30",
        "https://hex.pm/api/packages/" <> package,
      ],
      in: ".",
      opt: [],
    )
    |> result.map_error(fn(failure) { RequestFailed(string.trim(failure.1)) }),
  )
  let latest =
    decode.at(["latest_stable_version"], decode.optional(decode.string))
  case json.parse(body, latest) {
    Ok(Some(release)) -> Ok(release)
    Ok(None) -> Error(NoStableRelease)
    Error(error) -> Error(AnswerUnreadable(string.inspect(error)))
  }
}

pub fn render(package: String, row: Row) -> String {
  case row {
    Covered(release:, audit:, selection:) ->
      package
      <> " "
      <> release
      <> ": covered by "
      <> file_name(audit)
      <> selected(selection)
    Uncovered(release:, audit:, selection:) ->
      package
      <> " "
      <> release
      <> ": not covered by "
      <> file_name(audit)
      <> selected(selection)
    NotBundled(release:) ->
      package <> " " <> release <> ": the catalog bundles no file for it"
    AuditMissing(release:, audit:) ->
      package <> " " <> release <> ": no audit record " <> file_name(audit)
    AuditUnreadable(release:, audit:, line:) ->
      package
      <> " "
      <> release
      <> ": "
      <> file_name(audit)
      <> " does not parse at line "
      <> int.to_string(line)
    ReleaseUnreadable(release:) ->
      package <> ": hex.pm's release " <> release <> " is not major.minor.patch"
    NoStableRelease -> package <> ": hex.pm names no stable release"
    AnswerUnreadable(reason:) ->
      package <> ": hex.pm's answer does not read: " <> reason
    RequestFailed(reason:) ->
      package <> ": the hex.pm request failed: " <> reason
  }
}

fn selected(selection: Selection) -> String {
  case selection {
    AtOrBelow -> ""
    HighestBundled -> " (no catalog file at or below it; the highest stands in)"
  }
}

fn file_name(path: String) -> String {
  string.split(path, "/") |> list.last |> result.unwrap(path)
}

fn is_read(row: Row) -> Bool {
  case row {
    Covered(..) | Uncovered(..) | NoStableRelease -> True
    NotBundled(..)
    | AuditMissing(..)
    | AuditUnreadable(..)
    | ReleaseUnreadable(..)
    | AnswerUnreadable(..)
    | RequestFailed(..) -> False
  }
}

@external(erlang, "erlang", "halt")
fn halt(code: Int) -> Nil
