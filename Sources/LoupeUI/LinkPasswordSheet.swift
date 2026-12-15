import LoupeCore
import SwiftUI

/// One open question for a link's password (`AppModel.askLinkPassword`).
struct LinkPasswordRequest: Identifiable {
    let id = UUID()
    /// The server requires an end date, at most so many days away.
    let maxDays: Int?
    /// Why the last password wasn't accepted.
    let problem: String?
    let answer: CheckedContinuation<LinkPassword?, Never>
}

/// Share ▸ Nextcloud Link ▸ Link with Password…
struct LinkPasswordSheet: View {
    let model: AppModel
    let request: LinkPasswordRequest
    // `@State` is a macro whose plugin ships only with Xcode; see SettingsView.
    private let password: State<String>
    private let ends: State<Bool>
    private let endDate: State<Date>

    init(model: AppModel, request: LinkPasswordRequest) {
        self.model = model
        self.request = request
        password = State(initialValue: "")
        ends = State(initialValue: request.maxDays != nil)
        endDate = State(initialValue: Self.day(in: request.maxDays ?? 7))
    }

    private static func day(in days: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: max(days, 1), to: Date()) ?? Date()
    }

    private var dates: ClosedRange<Date> { Self.day(in: 1)...(request.maxDays.map(Self.day) ?? .distantFuture) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Link with Password").font(.headline)
            if let problem = request.problem {
                Text("Nextcloud didn't accept this: \(problem)")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SecureField("Password", text: password.projectedValue)
                .textFieldStyle(.roundedBorder)
            HStack {
                Toggle("Stop working after", isOn: ends.projectedValue)
                    .disabled(request.maxDays != nil)
                DatePicker("End date", selection: endDate.projectedValue, in: dates, displayedComponents: .date)
                    .labelsHidden()
                    .disabled(!ends.wrappedValue)
            }
            Text((request.maxDays.map { "Your Nextcloud requires an end date, at most \($0) days away. " } ?? "")
                + "Loupe doesn't keep the password, so send it to the others yourself.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.answerLinkPassword(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Create Link") {
                    model.answerLinkPassword(LinkPassword(
                        password: password.wrappedValue, endDate: ends.wrappedValue ? endDate.wrappedValue : nil))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(password.wrappedValue.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}
