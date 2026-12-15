import Foundation
import LoupeFeatures
import Testing
@testable import LoupeUI

private final class MemoryPreferences: PreferenceStore, @unchecked Sendable {
    private var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool? { values[key] as? Bool }
    func set(_ value: String?, forKey key: String) { values[key] = value }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
}

/// Share's cloud folders as the app keeps them: what Settings shows is what is saved.
@MainActor @Suite struct CloudFolderListTests {
    @Test func theListFollowsWhatIsSaved() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("loupe-cloudlist-\(UUID().uuidString)")
        let library = dir.appendingPathComponent("library"), cloud = dir.appendingPathComponent("cloud")
        let inside = library.appendingPathComponent("inside")
        for url in [inside, cloud] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let preferences = MemoryPreferences()
        func makeModel() -> AppModel {
            AppModel(preferences: preferences, rootOverride: library.path, supportDirectory: dir, cacheDirectory: dir)
        }
        let model = makeModel()

        model.addCloudFolder(inside)
        #expect(model.cloudFolders.isEmpty && model.alertMessage?.contains("can't be inside the library") == true)

        model.addCloudFolder(cloud)
        var folder = try #require(model.cloudFolders.first)
        folder.size = .small
        model.updateCloudFolder(folder)
        #expect(model.cloudFolders == [folder])
        #expect(makeModel().cloudFolders == [folder])

        model.removeCloudFolder(folder)
        #expect(model.cloudFolders.isEmpty && makeModel().cloudFolders.isEmpty)
        #expect(fm.fileExists(atPath: cloud.path))
    }
}
