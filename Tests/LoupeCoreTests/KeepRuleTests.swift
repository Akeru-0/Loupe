import Foundation
import Testing
import LoupeCore

@Suite struct KeepRuleTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86400) }
    /// A photo nothing keeps here.
    private var free: KeepRule.Facts {
        .init(isFavorite: false, isEdited: false, takenAt: ago(400), addedAt: ago(300), keepsLocal: false, isDeleted: false, isInCloud: true)
    }
    private func reason(days: Int = 30, _ change: (inout KeepRule.Facts) -> Void = { _ in }) -> KeepReason? {
        var facts = free
        change(&facts)
        return KeepRule.reason(facts, days: days, now: now)
    }

    @Test func eachReasonAloneKeepsThePhoto() {
        #expect(reason() == nil)
        #expect(reason { $0.isFavorite = true } == .favorite)
        #expect(reason { $0.isEdited = true } == .edited)
        #expect(reason { $0.keepsLocal = true } == .markedKeep)
        #expect(reason { $0.isDeleted = true } == .recentlyDeleted)
        #expect(reason { $0.isInCloud = false } == .notInCloud)
    }

    @Test func takenOrAddedInTheLastDaysKeepsIt() {
        #expect(reason { $0.takenAt = ago(29.9) } == .recent)
        #expect(reason { $0.addedAt = ago(29.9) } == .recent)
        #expect(reason { $0.takenAt = ago(30.1); $0.addedAt = ago(30.1) } == nil)
        #expect(reason { $0.takenAt = ago(30) } == .recent)  // the limit itself still counts
        #expect(reason { $0.takenAt = ago(-900) } == .recent)  // a camera with a wrong clock
        #expect(reason(days: 365) { $0.takenAt = ago(364) } == .recent)
        #expect(reason(days: 365) == .recent && reason(days: 7) { $0.takenAt = ago(8) } == nil)
    }

    @Test func aDownloadedOriginalStaysThirtyDays() {
        #expect(reason(days: 1) { $0.downloadedAt = ago(29.9) } == .downloaded)
        #expect(reason(days: 1) { $0.downloadedAt = ago(-5) } == .downloaded)  // the Mac's date was wrong
        #expect(reason { $0.downloadedAt = ago(30.1) } == nil)
    }

    @Test func withoutAgeSkipsOnlyTheAge() {
        func keep(_ change: (inout KeepRule.Facts) -> Void) -> KeepReason? { reason { change(&$0); $0 = $0.withoutAge } }
        #expect(keep { ($0.takenAt, $0.addedAt, $0.downloadedAt) = (ago(1), ago(1), ago(1)) } == nil)
        #expect(keep { $0.isFavorite = true } == .favorite && keep { $0.isEdited = true } == .edited)
        #expect(keep { $0.keepsLocal = true } == .markedKeep && keep { $0.isInCloud = false } == .notInCloud)
        #expect(keep { $0.takenAt = nil } == .unknown)
    }

    @Test func aWrongDaysSettingNeverTurnsTheRuleOff() {
        for days in [0, -5, Int.min] { #expect(reason(days: days) { $0.addedAt = ago(0.5) } == .recent) }
        #expect(reason(days: .max) { $0.takenAt = ago(364) } == .recent)
    }

    @Test func anythingUnknownKeepsIt() {
        #expect(reason { $0.isFavorite = nil } == .unknown)
        #expect(reason { $0.isEdited = nil } == .unknown)
        #expect(reason { $0.takenAt = nil } == .unknown)
        #expect(reason { $0.addedAt = nil } == .unknown)
        #expect(reason { $0.keepsLocal = nil } == .unknown)
        #expect(reason { $0.isDeleted = nil } == .unknown)
        #expect(reason { $0.isInCloud = nil } == .unknown)
        #expect(reason { $0.takenAt = Date(timeIntervalSince1970: .nan) } == .unknown)
    }
}
