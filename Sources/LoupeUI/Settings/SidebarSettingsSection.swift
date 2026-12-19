import LoupeFeatures
import SwiftUI

/// Settings ▸ Sidebar: shows or hides each built-in item, each connected folder and whole sections, for all libraries.
/// Library always shows; items without photos stay hidden anyway.
struct SidebarSettingsSection: View {
    let model: AppModel

    var body: some View {
        ForEach(model.sidebarChoiceGroups) { group in
            Section(group.title) {
                let section = SidebarChoiceGroup.sectionID(group.id)
                if group.id == "library" {
                    Toggle(isOn: .constant(true)) { Label("Library", systemImage: "photo.on.rectangle") }.disabled(true)
                }
                if group.canHideAll { toggle(section, title: "Show \(group.title)", systemImage: nil) }
                ForEach(group.items) { choice in
                    toggle(choice.id, title: choice.title, systemImage: choice.systemImage)
                        .disabled(!model.isShownInSidebar(section))
                }
            }
        }
        Section {
            Text("Items without photos are hidden anyway, such as Panoramas in a library without any.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func toggle(_ id: String, title: String, systemImage: String?) -> some View {
        Toggle(isOn: Binding(get: { model.isShownInSidebar(id) }, set: { model.setShownInSidebar(id, $0) })) {
            if let systemImage { Label(title, systemImage: systemImage) } else { Text(title) }
        }
    }
}
