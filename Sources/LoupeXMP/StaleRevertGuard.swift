import Foundation
import LoupeCore

/// LightCraft rewrites the fields it owns (rating, keywords) from its own catalog on every save, and does not
/// notice external sidecar edits. Loupe remembers its edits as `Pending` entries and restores them when a
/// LightCraft write put the old values back. Pure logic; `Library` stores the entries and applies corrections.
public enum StaleRevertGuard {
    /// `field` is `"rating"`, `"favorite"`, `"hidden"`, `"keepLocal"`, `"tag:<t>"` or `"album:<a>"`.
    /// `value`/`previous` are the rating number, `"present"` or `"absent"`.
    /// `previous` is what the sidecar held before Loupe's first still-unresolved edit of the field,
    /// i.e. what a stale LightCraft write would put back.
    public struct Pending: Hashable, Codable, Sendable {
        public var field: String
        public var value: String
        public var previous: String

        public init(field: String, value: String, previous: String) {
            self.field = field
            self.value = value
            self.previous = previous
        }
    }

    static let present = "present", absent = "absent"

    /// LightCraft merges into sidecars Loupe created and keeps their `x:xmptk` ("Loupe"), but rewrites all `lc:` data
    /// on every save, and Loupe never writes `lc:`. So `lc:` data in a Loupe-toolkit packet also means LightCraft.
    public static func isLightCraft(_ doc: XMPDocument) -> Bool {
        guard let toolkit = doc.writerToolkit else { return false }
        return toolkit.hasPrefix("LightCraft") || (toolkit == "Loupe" && doc.hasLightCraftData)
    }

    /// For a sidecar changed by another writer: disk wins. Entries whose current value is not Loupe's `value`
    /// are dropped; entries still equal to `value` are kept.
    public static func resolvedByOtherWriter(_ pending: [Pending], current: PhotoMetadata) -> [Pending] {
        pending.filter { currentValue(of: $0.field, in: current) != $0.value }
    }

    // MARK: - Recording

    /// Entries for the fields `changes` actually change, relative to `before`.
    public static func pending(for changes: [MetadataChange], before: PhotoMetadata) -> [Pending] {
        var state = before
        var result: [Pending] = []
        for change in changes {
            var entry: Pending?
            switch change {
            case .setRating(let n):
                entry = Pending(field: "rating", value: String(n), previous: String(state.rating))
                state.rating = n
            case .setFavorite(let on):
                entry = Pending(field: "favorite", value: flag(on), previous: flag(state.isFavorite))
                state.isFavorite = on
            case .setHidden(let on):
                entry = Pending(field: "hidden", value: flag(on), previous: flag(state.isHidden))
                state.isHidden = on
            case .setKeepLocal(let on):
                entry = Pending(field: "keepLocal", value: flag(on), previous: flag(state.keepsLocal))
                state.keepsLocal = on
            case .addTag(let t):
                entry = Pending(field: "tag:" + t, value: present, previous: flag(contains(state.tags, t)))
                if !contains(state.tags, t) { state.tags.append(t) }
            case .removeTag(let t):
                entry = Pending(field: "tag:" + t, value: absent, previous: flag(contains(state.tags, t)))
                state.tags.removeAll { key($0) == key(t) }
            case .addToAlbum(let a):
                entry = Pending(field: "album:" + a, value: present, previous: flag(contains(state.albums, a)))
                if !contains(state.albums, a) { state.albums.append(a) }
            case .removeFromAlbum(let a):
                entry = Pending(field: "album:" + a, value: absent, previous: flag(contains(state.albums, a)))
                state.albums.removeAll { key($0) == key(a) }
            case .rotate:
                // LightCraft does not own tiff:Orientation and keeps it byte for byte, so there is nothing to guard.
                entry = nil
            }
            if let entry, entry.value != entry.previous { result = merge(result, with: [entry]) }
        }
        return result
    }

    /// Folds newer entries into older ones. A second edit of the same field replaces the value but keeps the
    /// first `previous` (that is what LightCraft's catalog still holds). If the edits cancel out, the entry goes.
    public static func merge(_ existing: [Pending], with new: [Pending]) -> [Pending] {
        var result = existing
        for n in new {
            if let i = result.firstIndex(where: { sameField($0.field, n.field) }) {
                var merged = result[i]
                merged.value = n.value
                if merged.value == merged.previous { result.remove(at: i) } else { result[i] = merged }
            } else if n.value != n.previous {
                result.append(n)
            }
        }
        return result
    }

    // MARK: - Evaluating

    /// - `corrections`: changes that restore values a stale write reverted (current still equals `previous`).
    /// - `resolved`: entries to forget: LightCraft caught up (current == value), or something else set a
    ///   different value (the user changed it elsewhere on purpose, so it wins).
    /// Entries needing a correction are neither: LightCraft may revert them again on its next save.
    public static func evaluate(
        _ pending: [Pending], current: PhotoMetadata
    ) -> (corrections: [MetadataChange], resolved: [Pending]) {
        var corrections: [MetadataChange] = []
        var resolved: [Pending] = []
        for p in pending {
            let now = currentValue(of: p.field, in: current)
            if now == p.value {
                resolved.append(p)
            } else if now == p.previous, let change = change(for: p) {
                corrections.append(change)
            } else {
                resolved.append(p)
            }
        }
        return (corrections, resolved)
    }

    // MARK: - Helpers

    private static func flag(_ on: Bool) -> String { on ? present : absent }

    /// Tags and albums compare NFC-normalised and case-insensitively, so a LightCraft spelling change
    /// does not look like a lost keyword (which would restore it forever).
    private static func key(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
    private static func contains(_ list: [String], _ s: String) -> Bool { list.contains { key($0) == key(s) } }

    private static func sameField(_ a: String, _ b: String) -> Bool {
        a == b || (a.hasPrefix("tag:") && b.hasPrefix("tag:") && key(a) == key(b))
            || (a.hasPrefix("album:") && b.hasPrefix("album:") && key(a) == key(b))
    }

    private static func currentValue(of field: String, in m: PhotoMetadata) -> String {
        if field == "rating" { return String(m.rating) }
        if field == "favorite" { return flag(m.isFavorite) }
        if field == "hidden" { return flag(m.isHidden) }
        if field == "keepLocal" { return flag(m.keepsLocal) }
        if let t = field.dropPrefix("tag:") { return flag(contains(m.tags, t)) }
        if let a = field.dropPrefix("album:") { return flag(contains(m.albums, a)) }
        return ""
    }

    private static func change(for p: Pending) -> MetadataChange? {
        let on = p.value == present
        if p.field == "rating" { return Int(p.value).map { .setRating($0) } }
        if p.field == "favorite" { return .setFavorite(on) }
        if p.field == "hidden" { return .setHidden(on) }
        if p.field == "keepLocal" { return .setKeepLocal(on) }
        if let t = p.field.dropPrefix("tag:") { return on ? .addTag(t) : .removeTag(t) }
        if let a = p.field.dropPrefix("album:") { return on ? .addToAlbum(a) : .removeFromAlbum(a) }
        return nil
    }
}

private extension String {
    func dropPrefix(_ prefix: String) -> String? { hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil }
}
