import Testing
@testable import LoupeCore

@Suite struct SearchFiltersTests {
    private func rules(_ text: String) -> [SmartRule] { SearchFilters.parse(text).rules }
    private func after(_ day: String) -> SmartRule { SmartRule(field: .date, op: .isAfter, value: day) }
    private func before(_ day: String) -> SmartRule { SmartRule(field: .date, op: .isBefore, value: day) }

    @Test func plainTextStaysText() {
        let s = SearchFilters.parse("  Iceland   trip ")
        #expect(s.rules.isEmpty && s.unrecognized.isEmpty)
        #expect(s.words == ["Iceland", "trip"])
        #expect(SearchFilters.parse("").words.isEmpty)
        // Not filters: a time, a link, a plain number, a lone dash.
        #expect(SearchFilters.parse("12:30 http://x.cz 1234 - IMG_2041").words == ["12:30", "http://x.cz", "1234", "-", "IMG_2041"])
        #expect(SearchFilters.parse("12:30 1234").unrecognized.isEmpty)
    }

    @Test func daysMonthsAndYears() {
        // A day as written in Czechia, ISO too; each end included.
        #expect(rules("1.9.2026") == [after("2026-08-31"), before("2026-09-02")])
        #expect(rules("01.09.2026") == [after("2026-08-31"), before("2026-09-02")])
        #expect(rules("2026-09-01") == [after("2026-08-31"), before("2026-09-02")])
        #expect(rules("9.2026") == [after("2026-08-31"), before("2026-10-01")])
        #expect(rules("2026-09") == [after("2026-08-31"), before("2026-10-01")])
        #expect(rules("2026") == [after("2025-12-31"), before("2027-01-01")])
        #expect(rules("29.2.2024") == [after("2024-02-28"), before("2024-03-01")])  // a leap day
        #expect(rules("12.2026") == [after("2026-11-30"), before("2027-01-01")])
    }

    @Test func afterAndBeforeIncludeTheirDay() {
        #expect(rules(">1.9.2026") == [after("2026-08-31")])
        #expect(rules(">=1.9.2026") == [after("2026-08-31")])
        #expect(rules("<15.9.2026") == [before("2026-09-16")])
        #expect(rules("<=2026-09-15") == [before("2026-09-16")])
        // A month or year as a bound: from its first day, up to its last.
        #expect(rules(">9.2026") == [after("2026-08-31")])
        #expect(rules("<9.2026") == [before("2026-10-01")])
        #expect(rules("<2025") == [before("2026-01-01")])
        #expect(rules(">1.1.2026") == [after("2025-12-31")])  // across a year
    }

    @Test func ranges() {
        let september = [after("2026-08-31"), before("2026-09-16")]
        #expect(rules("1.9.2026-15.9.2026") == september)
        #expect(rules("1.9.2026–15.9.2026") == september)
        #expect(rules("1.9.2026..15.9.2026") == september)
        #expect(rules("2026-09-01..2026-09-15") == september)
        #expect(rules("2026-09-01–2026-09-15") == september)
        #expect(rules("2026-09-01-2026-09-15") == september)
        #expect(rules("15.9.2026-1.9.2026") == september)  // either order
        #expect(rules("2025-2026") == [after("2024-12-31"), before("2027-01-01")])
        #expect(rules("6.2026-8.2026") == [after("2026-05-31"), before("2026-09-01")])
        #expect(rules("2025..3.2026") == [after("2024-12-31"), before("2026-04-01")])
    }

    @Test func negatedDates() {
        #expect(rules("->1.9.2026") == [before("2026-09-01")])  // not from 1.9 on: before it
        #expect(rules("-<15.9.2026") == [after("2026-09-15")])
        // "Not that day" would be either before or after it; it stays text.
        let day = SearchFilters.parse("-1.9.2026")
        #expect(day.rules.isEmpty && day.words == ["-1.9.2026"])
    }

    @Test func invalidDatesFallBackToTextWithAHint() {
        for text in ["31.2.2026", "29.2.2025", "1.13.2026", "0.9.2026", ">tomorrow", "<", "1.9.26", "2026-13-01..2026-14-01"] {
            let s = SearchFilters.parse(text)
            #expect(s.rules.isEmpty, "\(text)")
            #expect(s.words == [text], "\(text)")
        }
        #expect(SearchFilters.parse("31.2.2026 >tomorrow").unrecognized == ["31.2.2026", ">tomorrow"])
        // Years far off are plain numbers.
        #expect(rules("1234").isEmpty && rules("3000").isEmpty && rules("1800") == [after("1799-12-31"), before("1801-01-01")])
    }

    @Test func namedFilters() {
        #expect(rules("camera:sony") == [SmartRule(field: .camera, op: .contains, value: "sony")])
        #expect(rules("lens:50mm") == [SmartRule(field: .lens, op: .contains, value: "50mm")])
        #expect(rules("name:IMG_") == [SmartRule(field: .filename, op: .contains, value: "IMG_")])
        #expect(rules("tag:work") == [SmartRule(field: .keyword, op: .is, value: "work")])
        #expect(rules("album:Trips/Iceland") == [SmartRule(field: .album, op: .is, value: "Trips/Iceland")])
        #expect(rules("person:Anna") == [SmartRule(field: .person, op: .is, value: "Anna")])
        #expect(rules("Camera:X") == [SmartRule(field: .camera, op: .contains, value: "X")])  // any case
        #expect(rules("name:a:b") == [SmartRule(field: .filename, op: .contains, value: "a:b")])
    }

    @Test func negatedFilters() {
        #expect(rules("-tag:work") == [SmartRule(field: .keyword, op: .isNot, value: "work")])
        #expect(rules("-album:Trips") == [SmartRule(field: .album, op: .isNot, value: "Trips")])
        #expect(rules("-person:Anna") == [SmartRule(field: .person, op: .isNot, value: "Anna")])
        #expect(rules("-camera:iphone") == [SmartRule(field: .camera, op: .doesNotContain, value: "iphone")])
        #expect(rules("-lens:50") == [SmartRule(field: .lens, op: .doesNotContain, value: "50")])
        #expect(rules("-name:IMG") == [SmartRule(field: .filename, op: .doesNotContain, value: "IMG")])
        #expect(rules("-raw") == [SmartRule(field: .photo, op: .isNot, value: "raw")])
    }

    @Test func quotes() {
        #expect(rules("album:\"Iceland 2026\"") == [SmartRule(field: .album, op: .is, value: "Iceland 2026")])
        #expect(rules("-tag:“on the road”") == [SmartRule(field: .keyword, op: .isNot, value: "on the road")])
        #expect(rules("person:\"Anna Nová") == [SmartRule(field: .person, op: .is, value: "Anna Nová")])  // left open
        // A quoted phrase is text, whatever it says.
        let phrase = SearchFilters.parse("\"tag:work 2026\" raw")
        #expect(phrase.words == ["tag:work 2026"])
        #expect(phrase.rules == [SmartRule(field: .photo, op: .is, value: "raw")])
        #expect(SearchFilters.parse("\"\"").words.isEmpty)
    }

    @Test func kinds() {
        let photo = { SmartRule(field: .photo, op: .is, value: $0) }
        #expect(rules("fav favorite") == [photo("favorite"), photo("favorite")])
        #expect(rules("edited raw video") == [photo("edited"), photo("raw"), photo("video")])
        #expect(rules("pano Panorama RAW") == [photo("panorama"), photo("panorama"), photo("raw")])
        #expect(rules("hidden").isEmpty)  // not offered
    }

    @Test func ratings() {
        let rating = { SmartRule(field: .rating, op: $0, value: $1) }
        #expect(rules("rating:4") == [rating(.is, "4")])
        #expect(rules("rating:4+") == [rating(.isAtLeast, "4")])
        #expect(rules("rating:>=4") == [rating(.isAtLeast, "4")])
        #expect(rules("rating:>3") == [rating(.isAtLeast, "4")])
        #expect(rules("rating:<3") == [rating(.isAtMost, "2")])
        #expect(rules("rating:<=3") == [rating(.isAtMost, "3")])
        #expect(rules("rating:0") == [rating(.is, "0")])
        #expect(rules("-rating:4+") == [rating(.isAtMost, "3")])
        #expect(rules("-rating:<3") == [rating(.isAtLeast, "3")])
        for bad in ["rating:9", "rating:<0", "rating:>5", "rating:x", "rating:", "-rating:4", "-rating:0+", "tag:", "-name:"] {
            let s = SearchFilters.parse(bad)
            #expect(s.rules.isEmpty && s.unrecognized == [bad] && s.words == [bad], "\(bad)")
        }
    }

    @Test func mixedTextAndFilters() {
        let s = SearchFilters.parse("Iceland >1.9.2026 tag:work -raw rating:4+ \"black sand\" 31.2.2026")
        #expect(s.words == ["Iceland", "black sand", "31.2.2026"])
        #expect(s.unrecognized == ["31.2.2026"])
        #expect(s.rules == [
            after("2026-08-31"), SmartRule(field: .keyword, op: .is, value: "work"),
            SmartRule(field: .photo, op: .isNot, value: "raw"), SmartRule(field: .rating, op: .isAtLeast, value: "4"),
        ])
        // As a smart album, the words become "Filename contains".
        #expect(s.smartAlbumRules.suffix(3) == [
            SmartRule(field: .filename, op: .contains, value: "Iceland"),
            SmartRule(field: .filename, op: .contains, value: "black sand"),
            SmartRule(field: .filename, op: .contains, value: "31.2.2026"),
        ])
        #expect(s.smartAlbumRules.allSatisfy { $0.isComplete })
    }
    @Test func barMeansOrAndSpaceBindsTighter() {
        let fav = SmartRule(field: .photo, op: .is, value: "favorite")
        let edited = SmartRule(field: .photo, op: .is, value: "edited")
        let raw = SmartRule(field: .photo, op: .is, value: "raw")
        // `a b | c` is (a and b) or c; each group keeps its filters and words.
        let groups = SearchFilters.groups("fav Iceland | edited")
        #expect(groups == [SearchFilters(rules: [fav], words: ["Iceland"]), SearchFilters(rules: [edited])])
        #expect(SearchFilters.groups("fav raw|edited") == [SearchFilters(rules: [fav, raw]), SearchFilters(rules: [edited])])
        // Spaces around `|` are optional.
        for text in ["fav|edited", "fav | edited", " fav  |edited ", "fav| edited"] {
            #expect(SearchFilters.groups(text) == [SearchFilters(rules: [fav]), SearchFilters(rules: [edited])], "\(text)")
        }
        // Without `|`, one group, as before.
        #expect(SearchFilters.groups("fav edited") == [SearchFilters(rules: [fav, edited])])
        #expect(SearchFilters.groups("  ").isEmpty)
        // `parse` gives every group's parts together (for the hint and whether there are filters).
        #expect(SearchFilters.parse("fav | Iceland 31.2.2026") == SearchFilters(
            rules: [fav], words: ["Iceland", "31.2.2026"], unrecognized: ["31.2.2026"]))
    }

    @Test func aBarInQuotesIsText() {
        #expect(SearchFilters.groups("\"a | b\" fav") == [
            SearchFilters(rules: [SmartRule(field: .photo, op: .is, value: "favorite")], words: ["a | b"]),
        ])
        #expect(SearchFilters.groups("album:\"A|B\"") == [
            SearchFilters(rules: [SmartRule(field: .album, op: .is, value: "A|B")]),
        ])
        #expect(SearchFilters.groups("\"|\"") == [SearchFilters(words: ["|"])])
        #expect(!SearchFilters.hasStrayBar("\"|\" fav"))
    }

    @Test func emptyGroupsAreLeftOut() {
        let fav = SearchFilters(rules: [SmartRule(field: .photo, op: .is, value: "favorite")])
        let edited = SearchFilters(rules: [SmartRule(field: .photo, op: .is, value: "edited")])
        #expect(SearchFilters.groups("fav |") == [fav])
        #expect(SearchFilters.groups("| fav") == [fav])
        #expect(SearchFilters.groups("fav || edited") == [fav, edited])
        #expect(SearchFilters.groups("fav | | edited") == [fav, edited])
        #expect(SearchFilters.groups("|").isEmpty && SearchFilters.groups("| |").isEmpty)
        #expect(SearchFilters.groups("\"\" | fav") == [fav])  // an empty phrase is nothing either
        // The hint names a `|` with nothing on one side.
        for text in ["fav |", "| fav", "fav || edited", "|", "\"\" | fav"] { #expect(SearchFilters.hasStrayBar(text), "\(text)") }
        for text in ["fav | edited", "fav|edited", "fav", ""] { #expect(!SearchFilters.hasStrayBar(text), "\(text)") }
    }

    @Test func negationAndDateRangesInsideGroups() {
        #expect(SearchFilters.groups("-raw | -tag:work") == [
            SearchFilters(rules: [SmartRule(field: .photo, op: .isNot, value: "raw")]),
            SearchFilters(rules: [SmartRule(field: .keyword, op: .isNot, value: "work")]),
        ])
        #expect(SearchFilters.groups("1.9.2026-15.9.2026|2025-09-01..2025-09-15") == [
            SearchFilters(rules: [after("2026-08-31"), before("2026-09-16")]),
            SearchFilters(rules: [after("2025-08-31"), before("2025-09-16")]),
        ])
        #expect(SearchFilters.groups(">1.9.2026 fav | <1.1.2020") == [
            SearchFilters(rules: [after("2026-08-31"), SmartRule(field: .photo, op: .is, value: "favorite")]),
            SearchFilters(rules: [before("2020-01-02")]),
        ])
    }
}
