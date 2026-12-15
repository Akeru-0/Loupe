import LoupeCore
import LoupeIndex

public enum ShareFeature: LoupeFeature {
    public static func register(in registry: inout FeatureRegistry) {
        registry.shareExporters.append(contentsOf: [OriginalExporter(), JPEGExporter.highQuality, JPEGExporter.small] as [any ShareExporter])
        registry.actions.append(ShareAction(exporters: registry.shareExporters))
    }

    /// Gives Share the app's Nextcloud, for its links.
    public static func use(_ nextcloud: Nextcloud, in registry: inout FeatureRegistry) {
        guard let i = registry.actions.firstIndex(where: { $0 is ShareAction }) else { return }
        registry.actions[i] = ShareAction(exporters: registry.shareExporters, nextcloud: nextcloud)
    }
}
