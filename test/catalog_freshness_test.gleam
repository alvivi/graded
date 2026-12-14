// Which audit record the freshness listing reads for a package's newest
// release, and whether it covers it: the catalog loader's selection, then
// the entries of that one record that apply to the release.

import catalog_freshness.{
  AtOrBelow, AuditMissing, AuditUnreadable, Covered, HighestBundled, NotBundled,
  ReleaseUnreadable, Uncovered,
}
import gleam/dict
import gleam/list
import gleeunit/should
import graded/internal/effects.{CatalogFile}

const files = [
  CatalogFile("pkg", "1.0.0", #(1, 0, 0), "catalog/pkg@1.0.0.graded"),
  CatalogFile("pkg", "2.0.0", #(2, 0, 0), "catalog/pkg@2.0.0.graded"),
  CatalogFile("other", "1.0.0", #(1, 0, 0), "catalog/other@1.0.0.graded"),
]

// pkg 1.0.0's record covers 1.x to 1.5.0, an older block ending at 1.1.0
// beside it, and reaches past 2.0.0 too; pkg 2.0.0's covers 2.0.0 alone.
fn records() -> dict.Dict(String, String) {
  dict.from_list([
    #(
      "catalog/pkg@1.0.0.audit",
      "covers 1.0.0 to 1.1.0\nreviewed pkg.old\n\ncovers 1.0.0 to 1.5.0, 2.1.0\nreviewed pkg.f\n\nunreviewed pkg.g : its parameters are discarded\n",
    ),
    #("catalog/pkg@2.0.0.audit", "covers 2.0.0\nreviewed pkg.f\n"),
    #("catalog/other@1.0.0.audit", "covers 1.0.0\nnot an entry\n"),
  ])
}

fn row(package: String, release: String) -> catalog_freshness.Row {
  catalog_freshness.freshness(
    files,
    fn(path) { dict.get(records(), path) },
    package,
    release,
  )
}

pub fn a_release_reads_the_record_beside_the_file_the_loader_selects_test() {
  [
    // A release inside the record's newer block, past the older block's end.
    #(#("pkg", "1.5.0"), Covered("1.5.0", "catalog/pkg@1.0.0.audit", AtOrBelow)),
    // Past every block of the record selected.
    #(
      #("pkg", "1.6.0"),
      Uncovered("1.6.0", "catalog/pkg@1.0.0.audit", AtOrBelow),
    ),
    // The 2.0.0 file is selected, and the 1.0.0 record's block over 2.1.0
    // does not speak for it.
    #(
      #("pkg", "2.1.0"),
      Uncovered("2.1.0", "catalog/pkg@2.0.0.audit", AtOrBelow),
    ),
    #(#("pkg", "2.0.0"), Covered("2.0.0", "catalog/pkg@2.0.0.audit", AtOrBelow)),
    // No file at or below the release: the highest bundled stands in.
    #(
      #("pkg", "0.9.0"),
      Uncovered("0.9.0", "catalog/pkg@2.0.0.audit", HighestBundled),
    ),
    #(
      #("other", "1.0.0"),
      AuditUnreadable("1.0.0", "catalog/other@1.0.0.audit", 2),
    ),
    #(#("pkg", "1.5"), ReleaseUnreadable("1.5")),
    #(#("pkg", "1.+2.3"), ReleaseUnreadable("1.+2.3")),
    #(#("absent", "1.0.0"), NotBundled("1.0.0")),
  ]
  |> list.each(fn(case_) {
    let #(#(package, release), expected) = case_
    #(package, release, row(package, release))
    |> should.equal(#(package, release, expected))
  })
}

pub fn a_selected_file_without_a_record_is_reported_apart_test() {
  catalog_freshness.freshness(files, fn(_) { Error(Nil) }, "pkg", "1.0.0")
  |> should.equal(AuditMissing("1.0.0", "catalog/pkg@1.0.0.audit"))
}

pub fn each_bundled_package_gets_one_row_test() {
  catalog_freshness.packages(files) |> should.equal(["other", "pkg"])
}
