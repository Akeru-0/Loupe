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
    /// The wait for the next try, shown as a ring that fills up; it takes the symbol's place.
    var retry: DateInterval?
}

extension CloudUploadStatus {
    /// Nil when there is nothing to say. `retry` is the wait for the next try; while one waits and the Mac is offline,
    /// that is the reason given, unless disk space is low.
    func summary(cloud: String, retry: DateInterval? = nil, isOffline: Bool = false) -> CloudUploadSummary? {
        guard var summary = summaryNow(cloud: cloud) else { return nil }
        guard let retry else { return summary }
        let diskIsLow = if case .finished(let report, _) = self { report.paused == .lowDiskSpace } else { false }
        if isOffline, !diskIsLow { summary.text = "Offline" }
        summary.text += " · trying again at \(retry.end.formatted(date: .omitted, time: .shortened))"
        summary.symbol = nil
        summary.retry = retry
        return summary
    }

    private func summaryNow(cloud: String) -> CloudUploadSummary? {
        switch self {
        case .off: return nil
        case .running(let progress):
            guard progress.total > 0 else { return CloudUploadSummary(text: "Checking what to upload…", bar: .indeterminate) }
            if progress.stuck > 0 {
                return CloudUploadSummary(
                    text: "\(cloud) can't upload \(CloudActivity.count(progress.stuck, "file")) · sending again",
                    symbol: CloudUploadSummary.warning, bar: .fraction(min(Double(progress.done) / Double(progress.total), 1)))
            }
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
    var uploadSummary: CloudUploadSummary? {
        uploadFolder == nil ? nil : uploadStatus.summary(cloud: cloudName, retry: uploadRetryWait, isOffline: isOffline)
    }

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
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let summary = model.uploadSummary {
            HStack(spacing: 4) {
                if let retry = summary.retry { RetryNowButton(wait: retry, action: model.tryUploadNow) }
                details(summary)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .contextMenu {
                Button("Show Cloud Activity…") { openWindow(id: CloudActivityView.windowID) }
            }
        }
    }

    private func details(_ summary: CloudUploadSummary) -> some View {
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
        .help(model.uploadStatusText)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Cloud upload")
        .accessibilityValue(model.uploadStatusText)
        .accessibilityAction { model.showUploadDetails() }
    }
}

/// Try Now, drawn as a ring that fills up as the wait for the next try passes. For the sidebar and Settings ▸ Cloud.
struct RetryNowButton: View {
    let wait: DateInterval
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // Only the ring is drawn again as time passes.
            TimelineView(.periodic(from: wait.start, by: 1)) { context in
                let passed = wait.duration > 0 ? context.date.timeIntervalSince(wait.start) / wait.duration : 1
                ZStack {
                    Circle().stroke(.quaternary, lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: min(max(passed, 0), 1))
                        .stroke(.orange, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 14, height: 14)
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Try Now")
        .accessibilityLabel("Try Now")
    }
}
