import CalCoCore
import SwiftUI

/// What "Log latest" would add, before it does.
struct DiaryLatestReview: View {
    let destination: String
    let latest: LatestView
    let error: String?
    let isBusy: Bool
    let cancel: () -> Void
    let submit: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section(String(localized: "diary.latest.sourceSection")) {
                    LabeledContent(String(localized: "diary.latest.destination"), value: destination)
                        .accessibilityIdentifier("diary.latest.review")
                    LabeledContent(String(localized: "diary.latest.source"), value: latest.source)
                }
                Section(String(localized: "diary.latest.items")) {
                    ForEach(latest.items, id: \.id) { item in
                        VStack(alignment: .leading, spacing: Spacing.xxs) {
                            Text(item.name)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("diary.latest.item.\(item.id)")
                    }
                }
                if let error {
                    Section {
                        Notice(message: error, tone: .error, messageIdentifier: "diary.latest.error")
                    }
                }
            }
            .navigationTitle(String(localized: "diary.latest.title"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "diary.latest.cancel"), action: cancel)
                        .disabled(isBusy)
                        .accessibilityIdentifier("diary.latest.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: submit) {
                        if isBusy {
                            ProgressView()
                        } else {
                            Text(String(localized: "diary.latest.confirm"))
                        }
                    }
                    .disabled(isBusy)
                    .accessibilityIdentifier("diary.latest.submit")
                }
            }
            .interactiveDismissDisabled(isBusy)
        }
    }
}
