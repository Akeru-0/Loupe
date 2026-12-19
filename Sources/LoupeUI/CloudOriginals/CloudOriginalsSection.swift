import LoupeCore
import LoupeIndex
import SwiftUI

/// Settings ▸ Cloud: what could be only in the cloud, the switch that does it, what waits in the holding folder, and
/// getting originals back.
struct CloudOriginalsSection: View {
    var model: AppModel
    // `@State` is a macro whose plugin ships only with Xcode; see SettingsView.
    private let isTurningOn = State(initialValue: false)
    private let isTurnedOff = State(initialValue: false)

    init(model: AppModel) { self.model = model }

    private struct Count: Equatable {
        var days: Int
        var keeping: KeepRule.Choices
        var removesOld: Bool
        var isUploading: Bool
        var isDownloading: Bool
    }

    var body: some View {
        let downloads = model.cloudDownloads
        Section("Originals") {
            Toggle("Free up space on this Mac", isOn: Binding(get: { model.removesOriginals }, set: turn))
                .disabled(model.removalUnavailable != nil && !model.removesOriginals)
            if let reason = model.removalUnavailable { caption(reason) }
            if let problem = model.removalProblem { Text("Loupe turned this off. \(problem.text)").foregroundStyle(.red) }
            if model.removesOriginals {
                Group {
                    Toggle("Remove older photos automatically", isOn: Binding(get: { model.removesOld }, set: model.setRemovesOld))
                    Picker("Keep on this Mac for", selection: Binding(get: { model.keepDays }, set: { model.setKeepDays($0) })) {
                        ForEach(days, id: \.self) { Text("\($0) days").tag($0) }
                    }
                    .disabled(!model.removesOld)
                    Toggle("Keep favorites on this Mac", isOn: Binding(get: { model.keeping.favorites }, set: { on in
                        var keeping = model.keeping
                        keeping.favorites = on
                        model.setKeeping(keeping)
                    }))
                    Toggle("Keep edited photos on this Mac", isOn: Binding(get: { model.keeping.edited }, set: { on in
                        var keeping = model.keeping
                        keeping.edited = on
                        model.setKeeping(keeping)
                    }))
                }
                .padding(.leading, 16)
                Text(model.cloudSavingsText)
                caption(model.stayCaption)
            }
            if model.holdingStatus.files > 0 {
                HStack {
                    caption(model.holdingText())
                    Spacer()
                    Button("Put All Back") { Task { await model.putAllBack() } }
                }
            }
            if model.cloudOnlyCount.photos > 0 || downloads.total > 0 {
                HStack {
                    Text(downloads.total > 0
                        ? "Downloading… \(downloads.done.formatted()) of \(downloads.total.formatted())"
                        : "\(model.cloudOnlyCount.photos.formatted()) photos are only in \(model.cloudName)")
                    Spacer()
                    if downloads.total > 0 {
                        Button("Stop") { downloads.cancelAll() }
                    } else {
                        Button("Download All Originals") { model.downloadAllOriginals() }
                    }
                }
            }
        }
        .task(id: Count(
            days: model.keepDays, keeping: model.keeping, removesOld: model.removesOld, isUploading: isUploading,
            isDownloading: downloads.total > 0)
        ) {
            await model.refreshCloudSavings()
            await model.refreshRemoval()
        }
        .sheet(isPresented: isTurningOn.projectedValue) {
            TurnOnRemovalSheet(model: model) { isTurningOn.wrappedValue = false }
        }
        .alert("Put the removed originals back?", isPresented: isTurnedOff.projectedValue) {
            Button("Put All Back") { Task { await model.putAllBack() } }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Loupe removes nothing more. \(model.holdingText())")
        }
    }

    private func turn(_ on: Bool) {
        if on { return isTurningOn.wrappedValue = true }
        model.turnOffRemoval()
        if model.holdingStatus.files > 0 { isTurnedOff.wrappedValue = true }
    }

    private func caption(_ text: String) -> some View { Text(text).font(.caption).foregroundStyle(.secondary) }

    private var days: [Int] { Set(AppModel.keepDaysChoices + [model.keepDays]).sorted() }
    private var isUploading: Bool { if case .running = model.uploadStatus { true } else { false } }
}

/// The one confirmation before originals are removed.
struct TurnOnRemovalSheet: View {
    let model: AppModel
    let close: () -> Void
    private let isBackedUp = State(initialValue: false)

    init(model: AppModel, close: @escaping () -> Void) {
        self.model = model
        self.close = close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Free up space on this Mac?").font(.headline)
            Text("\(model.cloudName) will hold the only copy of these photos. If its disk fails and has no backup, they are lost.")
                .fontWeight(.medium)
            Text(model.cloudSavingsText)
            Text("Loupe removes an original only after checking that \(model.cloudName) has the same file and has uploaded it. A preview "
                + "stays here, and opening the photo downloads the original. Removed originals wait 7 days in a holding folder "
                + "on this Mac, so space is freed after that.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("The cloud's disk is backed up", isOn: isBackedUp.projectedValue)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Free Up Space") {
                    model.turnOnRemoval(cloudIsBackedUp: isBackedUp.wrappedValue)
                    close()
                }
                .disabled(!isBackedUp.wrappedValue)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 440)
    }
}
