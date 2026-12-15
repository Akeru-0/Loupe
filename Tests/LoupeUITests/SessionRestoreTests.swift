import Foundation
import LoupeCore
import LoupeFeatures
import LoupeTestSupport
import Testing
@testable import LoupeUI

private final class MemoryPreferences: PreferenceStore, @unchecked Sendable {
    private var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool? { values[key] as? Bool }
    func set(_ value: String?, forKey key: String) { values[key] = value }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
}

@MainActor @Suite struct SessionRestoreTests {
    private func makeModel(_ preferences: MemoryPreferences, root: String = "/lib") -> AppModel {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-ui-\(UUID().uuidString)")
        return AppModel(preferences: preferences, rootOverride: root, supportDirectory: dir, cacheDirectory: dir)
    }

    @Test func whereTheUserWasIsSavedAndComesBackPerLibrary() {
        let preferences = MemoryPreferences()
        let first = makeModel(preferences)
        #expect(first.restoringSession == nil)  // nothing saved yet
        first.selectedItemID = "favorites"
        first.columns = 4
        first.noteTopPhoto(42)
        first.viewerPhotoID = 7

        let second = makeModel(preferences)
        #expect(second.selectedItemID == "favorites" && second.columns == 4)
        #expect(second.restoringSession == AppModel.Session(
            item: "favorites", columns: 4, topPhotoID: 42, viewerPhotoID: 7, viewSettings: PhotoQuery().viewSettings))
        #expect(!second.canGoBack)  // restoring is not navigation

        #expect(makeModel(preferences, root: "/other").selectedItemID == "library")
    }

    @Test func oneUnlockLastsTheSessionUntilLockedAgain() {
        let model = makeModel(MemoryPreferences())
        model.query.scope = .all
        #expect(!model.isLocked)
        for scope in [PhotoQuery.Scope.hidden, .recentlyDeleted] {
            model.query.scope = scope
            #expect(model.isLocked)
            model.isUnlocked = true  // what Touch ID does
            #expect(!model.isLocked)
            model.selectedItemID = "favorites-\(scope)"  // another item and back: still unlocked
            model.query.scope = scope
            #expect(!model.isLocked)
            model.viewerPhotoID = 4
            model.lock()  // the screen locked
            #expect(model.isLocked && model.viewerPhotoID == nil && !model.unlockDeclined)
            model.isUnlocked = true
            model.lock(byHand: true)  // the padlock: no prompt right away
            #expect(model.isLocked && model.unlockDeclined)
            model.selectedItemID = "other-\(scope)"  // opening a locked view later asks again
            #expect(!model.unlockDeclined)
        }
    }

    @Test func anUnlockEndsAfterItsTime() async throws {
        let model = makeModel(MemoryPreferences())
        model.unlockDuration = .milliseconds(50)
        model.query.scope = .hidden
        model.isUnlocked = true
        #expect(!model.isLocked && model.unlockExpiry != nil)
        try await wait { model.isLocked && model.unlockExpiry == nil }
    }

    @Test func nothingIsOverwrittenUntilTheRestoreIsDoneOrTheUserMovesOn() {
        let preferences = MemoryPreferences()
        let first = makeModel(preferences)
        first.selectedItemID = "favorites"
        first.noteTopPhoto(42)

        let launching = makeModel(preferences)
        launching.noteTopPhoto(1)  // the grid at the top before the photos are in
        launching.viewerPhotoID = nil
        #expect(makeModel(preferences).restoringSession?.topPhotoID == 42)

        launching.selectedItemID = "recent"  // the user picked something else: the restore is dropped
        #expect(launching.restoringSession == nil)
        #expect(makeModel(preferences).selectedItemID == "recent")
    }

    private func filter(_ model: AppModel) {
        model.query.minRating = 3
        model.query.kind = .hasRaw
        model.query.camera = "EOS R5"
        model.query.lens = "RF 50mm"
        model.query.sort = .name
        model.query.ascending = false
    }

    private func isFiltered(_ model: AppModel) -> Bool {
        let q = model.query
        return q.minRating == 3 && q.kind == .hasRaw && q.camera == "EOS R5" && q.lens == "RF 50mm" && q.sort == .name
            && !q.ascending
    }

    /// Opens the model's library, as `launch()` does (without watching for cards).
    private func open(_ model: AppModel) {
        var settings = model.settings
        settings.editMarkers.append("_test")
        model.updateSettings(settings)
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test func filtersAndSortComeBackPerLibrary() {
        let preferences = MemoryPreferences()
        let first = makeModel(preferences)
        filter(first)
        first.query.searchText = "beach"
        first.mode = .days

        let second = makeModel(preferences)
        #expect(isFiltered(second))
        #expect(second.query.searchText.isEmpty && second.query.scope == .all && second.query.grouping == .none)
        #expect(makeModel(preferences, root: "/other").query == PhotoQuery())
    }

    @Test func aSessionSavedByAnOlderVersionStillRestores() {
        let preferences = MemoryPreferences()
        preferences.set(
            #"{"/lib":{"item":"favorites","columns":4,"topPhotoID":42,"viewerPhotoID":7}}"#,
            forKey: "session.byLibrary")
        let model = makeModel(preferences)
        #expect(model.selectedItemID == "favorites" && model.columns == 4 && model.restoringSession?.topPhotoID == 42)
        #expect(model.query == PhotoQuery())
    }

    @Test func aFilterChangedWhileRestoringIsSavedAndNothingElseIs() {
        let preferences = MemoryPreferences()
        let first = makeModel(preferences)
        first.selectedItemID = "favorites"
        first.noteTopPhoto(42)
        first.viewerPhotoID = 7

        let launching = makeModel(preferences)
        launching.noteTopPhoto(1)
        filter(launching)
        let next = makeModel(preferences)
        #expect(isFiltered(next) && next.selectedItemID == "favorites")
        #expect(next.restoringSession?.topPhotoID == 42 && next.restoringSession?.viewerPhotoID == 7)
    }

    @Test func leavingRecentlyEditedReturnsToTheSortBeforeItAlsoAfterARelaunch() async throws {
        let lib = try TestLibrary()
        try lib.addJPEG("Trip/IMG_1.JPG")
        let preferences = MemoryPreferences()
        let first = makeModel(preferences, root: lib.root.path)
        open(first)
        try await wait { first.item(withID: "edited") != nil }
        first.query.sort = .name
        first.query.ascending = false
        first.selectedItemID = "edited"
        #expect(first.query.sort == .edited && !first.query.ascending)
        first.query.ascending = true
        await first.library?.stop()

        let second = makeModel(preferences, root: lib.root.path)
        open(second)
        try await wait { second.restoringSession == nil }
        #expect(second.query.scope == .recentlyEdited(days: 30))
        #expect(second.query.sort == .edited && second.query.ascending)
        second.selectedItemID = "library"
        #expect(second.query.scope == .all && second.query.sort == .name && !second.query.ascending)
        await second.library?.stop()
    }

    @Test func aRestoredFilterMatchingNothingStillFinishesTheRestore() async throws {
        let lib = try TestLibrary()
        try lib.addJPEG("Trip/IMG_1.JPG")
        for item in ["library", "favorites", "edited"] {
            let preferences = MemoryPreferences()
            let first = makeModel(preferences, root: lib.root.path)
            first.selectedItemID = item
            filter(first)

            let second = makeModel(preferences, root: lib.root.path)
            open(second)
            try await wait { second.restoringSession == nil }
            #expect(isFiltered(second) && second.photoCount == 0 && second.selectedItemID == item)
            await second.library?.stop()
        }
    }

    @Test func switchingTheLibrarySwitchesFiltersAndSort() throws {
        let a = try TestLibrary(), b = try TestLibrary()
        let preferences = MemoryPreferences()
        filter(makeModel(preferences, root: a.root.path))
        makeModel(preferences, root: b.root.path).query.sort = .rating

        let settings = String(decoding: try JSONEncoder().encode(LibrarySettings(rootPath: a.root.path)), as: UTF8.self)
        preferences.set(settings, forKey: AppModel.settingsKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-ui-\(UUID().uuidString)")
        let model = AppModel(preferences: preferences, rootOverride: nil, supportDirectory: dir, cacheDirectory: dir)
        #expect(isFiltered(model))
        model.updateSettings(LibrarySettings(rootPath: b.root.path))
        #expect(model.query.sort == .rating && model.query.minRating == 0 && model.query.camera == nil)
        #expect(isFiltered(makeModel(preferences, root: a.root.path)))
    }
}
