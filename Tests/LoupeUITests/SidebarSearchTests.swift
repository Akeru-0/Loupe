import LoupeCore
import Testing
@testable import LoupeUI

@MainActor @Suite struct SidebarSearchTests {
    @Test func examplesAreAddedAfterWhatIsTyped() {
        #expect(SearchHelp.inserting("raw", into: "") == "raw")
        #expect(SearchHelp.inserting("raw", into: "Iceland") == "Iceland raw")
        #expect(SearchHelp.inserting("raw", into: "Iceland ") == "Iceland raw")
    }

    @Test func everyExampleIsAFilter() {
        for example in SearchHelp.sections.flatMap(\.examples) {
            let search = SearchFilters.parse(example.text)
            #expect(!search.rules.isEmpty && search.words.isEmpty, "\(example.text)")
        }
    }

    @Test func aSearchWithFiltersBecomesASmartAlbum() throws {
        #expect(SmartAlbumEditing.fromSearch("Iceland trip") == nil)  // nothing but text
        #expect(SmartAlbumEditing.fromSearch("") == nil)

        let filters = try #require(SmartAlbumEditing.fromSearch(" >1.9.2026 tag:work "))
        #expect(filters.isNew && filters.note == nil)
        #expect(filters.album.name == ">1.9.2026 tag:work" && filters.album.matchAll)
        #expect(filters.album.rules == [
            SmartRule(field: .date, op: .isAfter, value: "2026-08-31"), SmartRule(field: .keyword, op: .is, value: "work"),
        ])

        // Words become "Filename contains", which the sheet says.
        let mixed = try #require(SmartAlbumEditing.fromSearch("Iceland raw"))
        #expect(mixed.album.rules == [
            SmartRule(field: .photo, op: .is, value: "raw"), SmartRule(field: .filename, op: .contains, value: "Iceland"),
        ])
        #expect(mixed.note?.contains("“Iceland”") == true)
    }
}
