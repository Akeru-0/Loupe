import LoupeCore
import LoupeIndex
import SwiftUI

/// The cloud upload in one short line, for the bottom of the sidebar. `CloudUploadStatus.text` has the details.
struct CloudUploadSummary: Equatable {
    enum Bar: Equatable {
        case indeterminate
        case fraction(Double)
    }

    static let warning = "exclamationmark.triangle.fill"

    var text: String
    var symbol: String?
    var bar: Bar?
    /// Some files are listed under Unable to Upload.
    var hasFailures = false
}

extension CloudUploadStatus {
    /// Nil when there is nothing to say.
    func summary(cloud: String) -> CloudUploadSummary? {
        switch self {
        case .off: return nil
        case .running(let progress):
            guard progress.total > 0 else { return CloudUploadSummary(text: "Checking what to upload…", bar: .indeterminate) }
            return CloudUploadSummary(
                text: progress.isWaiting ? "Waiting for \(cloud)…"
                    : "Backing up \(progress.done.formatted()) of \(progress.total.formatted())",
                bar: .fraction(min(Double(progress.done) / Double(progress.total), 1)))
        case .finished(let report, _):
            let reason: String? = switch report.paused {
            case .lowDiskSpace: "Paused: low disk space"
            case .noConfirmation: "\(cloud) isn't confirming"
            case nil where report.failed > 0:
                report.failed == 1 ? "1 file not uploaded" : "\(report.failed.formatted()) files not uploaded"
            case nil: nil
            }
            return CloudUploadSummary(
                text: reason ?? "Backed up", symbol: reason == nil ? "checkmark.circle" : CloudUploadSummary.warning,
                hasFailures: report.failed > 0)
        case .unavailable: return CloudUploadSummary(text: "Can't use upload folder", symbol: CloudUploadSummary.warning)
        }
    }
}

extension AppModel {
    var uploadSummary: CloudUploadSummary? { uploadFolder == nil ? nil : uploadStatus.summary(cloud: cloudName) }

    /// Unable to Upload if files failed, or else Settings ▸ Cloud.
    func showUploadDetails() {
        if uploadSummary?.hasFailures == true,
            let failed = sidebarGroups.flatMap(\.items).first(where: { $0.scope == .unableToUpload }) {
            selectedItemID = failed.id
        } else {
            showCloudSettings()
        }
    }
}

/// Its own view, so that the sidebar's list isn't drawn again with every file that is uploaded.
struct UploadStatusBar: View {
    let model: AppModel

    var body: some View {
        if let summary = model.uploadSummary {
            Button(action: model.showUploadDetails) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        if let symbol = summary.symbol {
                            Image(systemName: symbol)
                                .foregroundStyle(symbol == CloudUploadSummary.warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        }
                        Text(summary.text)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .font(.caption)
                    if let bar = summary.bar {
                        Group {
                            switch bar {
                            case .indeterminate: ProgressView()
                            case .fraction(let done): ProgressView(value: done)
                            }
                        }
                        .progressViewStyle(.linear)
                        .controlSize(.mini)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .help(model.uploadStatusText)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Cloud upload")
            .accessibilityValue(model.uploadStatusText)
            .accessibilityAction { model.showUploadDetails() }
        }
    }
}
