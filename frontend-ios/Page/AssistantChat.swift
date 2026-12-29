import CalCoCore
import SwiftUI

struct AssistantChat: View {
    let view: ChatView
    let send: @MainActor (ChatEvent) -> Void

    @Environment(AppCore.self) private var core
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @FocusState private var isComposerFocused: Bool

    private var isSaving: Bool {
        rows.contains { $0.state == .saving }
    }

    private var canChangeCard: Bool {
        !view.sending && !isSaving
    }

    private var rows: [ChatRowView] {
        view.card?.groups.flatMap(\.rows) ?? []
    }

    var body: some View {
        page
            .navigationTitle(String(localized: "chat.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !view.messages.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button(String(localized: "chat.new")) { send(.newChat) }
                            .disabled(isSaving)
                            .accessibilityIdentifier("chat.new")
                    }
                }
            }
            .alert(
                String(localized: "chat.new.confirm.title"),
                isPresented: Binding(
                    get: { view.confirmingNewChat },
                    set: {
                        if !$0 {
                            send(.cancelNewChat)
                        }
                    },
                ),
            ) {
                Button(String(localized: "assistant.discard"), role: .destructive) { send(.confirmNewChat) }
                Button(String(localized: "assistant.keep"), role: .cancel) { send(.cancelNewChat) }
            } message: {
                Text(String(localized: "chat.new.confirm.message"))
            }
            .sheet(isPresented: Binding(
                get: { view.editor != nil },
                set: {
                    if !$0, view.editor != nil {
                        send(.editor(.cancel))
                    }
                },
            )) {
                if let editor = view.editor {
                    ChatRowEditor(view: editor) { send(.editor($0)) }
                }
            }
    }

    @ViewBuilder
    private var page: some View {
        switch view.status {
        case .loading:
            ContentState(kind: .loading(message: String(localized: "assistant.status.loading")))
                .centeredContentWidth(560)
        case let .failed(problem):
            LoadFailure(problem: problem, retryIdentifier: "chat.status.retry")
                .padding()
                .centeredContentWidth(560)
        case .ready where !view.available:
            ContentState(kind: .empty(
                title: String(localized: "chat.disabled.title"),
                message: String(localized: "chat.disabled.message"),
                systemImage: "sparkles",
                action: nil,
                mascot: .empty,
            ))
            .padding()
            .centeredContentWidth(560)
            .accessibilityIdentifier("chat.disabled")
        case .ready:
            conversation
        }
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.l) {
                    if view.messages.isEmpty {
                        intro
                    }
                    ForEach(view.messages, id: \.id, content: message)
                    if let card = view.card {
                        cardView(card)
                    }
                    if view.offersPhoto {
                        ChatPhotoButtons(view: view.attachments) { send(.attachments($0)) }
                    }
                    requestStatus
                    Color.clear
                        .frame(height: 1)
                        .id("chat-end")
                }
                .padding()
            }
            .adaptiveContentWidth(720)
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier("chat.screen")
            .safeAreaBar(edge: .bottom, spacing: 0) { composer }
            .onChange(of: core.device.scroll) { _, scroll in
                // Closing the row editor leaves the card where it was, so the card is no target here.
                guard let target = scroll?.target, target != "chat-card" else { return }
                withAnimation(.easeOut(duration: Motion.standard)) {
                    proxy.scrollTo(target, anchor: target == "chat-end" ? .bottom : .top)
                }
            }
        }
    }

    private var intro: some View {
        ContentState(kind: .empty(
            title: String(localized: "chat.intro.title"),
            message: String(localized: "chat.intro.message"),
            systemImage: "sparkles",
            action: nil,
            mascot: .idle,
        ))
        .padding(.vertical, Spacing.xxl)
        .accessibilityIdentifier("chat.intro")
    }

    // MARK: - Messages

    @ViewBuilder
    private func message(_ message: MessageView) -> some View {
        let identifier = message.id.replacing("chat-message-", with: "chat.message.")
        switch message.kind {
        case .user:
            HStack(spacing: 0) {
                Spacer(minLength: Spacing.xxl)
                VStack(alignment: .trailing, spacing: Spacing.s) {
                    if !message.photos.isEmpty {
                        HStack(spacing: Spacing.s) {
                            ForEach(message.photos, id: \.self) { ChatPhotoThumbnail(id: $0, label: "") }
                        }
                    }
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        if let barcode = message.barcode {
                            Label {
                                Text(verbatim: barcode.name ?? barcode.code)
                            } icon: {
                                Image(systemName: "barcode")
                            }
                            .font(.footnote)
                        }
                        if !message.text.isEmpty {
                            Text(verbatim: message.text)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(message.text.isEmpty && message.barcode == nil ? 0 : Spacing.m)
                    .background(
                        Color.accentColor.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: CornerRadius.card),
                    )
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken(message))
            .accessibilityIdentifier(identifier)
        case let .assistant(searches):
            VStack(alignment: .leading, spacing: Spacing.xs) {
                ForEach(searches, id: \.self) { search in
                    Label {
                        Text(verbatim: String(format: String(localized: "chat.searched"), search))
                    } icon: {
                        Image(systemName: "globe").accessibilityHidden(true)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                Text(verbatim: message.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(identifier)
            }
        case .savedNote:
            Notice(message: message.text, tone: .success, messageIdentifier: identifier)
        }
    }

    private func spoken(_ message: MessageView) -> String {
        var parts = [String(localized: "assistant.transcript.you")]
        if !message.photos.isEmpty {
            parts.append(String.localizedStringWithFormat(
                String(localized: "chat.message.photos"), message.photos.count,
            ))
        }
        if let barcode = message.barcode {
            parts.append(String(localized: "chat.food.barcode") + " " + (barcode.name ?? barcode.code))
        }
        if !message.text.isEmpty {
            parts.append(message.text)
        }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var requestStatus: some View {
        if view.sending {
            HStack(spacing: Spacing.m) {
                ContentState(kind: .loading(message: String(localized: "chat.thinking")), placement: .row)
                Spacer(minLength: Spacing.s)
                UiActionButton(action: UiAction(
                    String(localized: "diary.common.cancel"), identifier: "chat.cancel", prominence: .borderless,
                ) { send(.cancel) })
            }
        } else if let error = view.error {
            Notice(
                message: error,
                tone: .error,
                font: .subheadline,
                messageIdentifier: "chat.error",
                action: view.canRetry ? UiAction(
                    String(localized: "assistant.retry"), identifier: "chat.retry",
                ) { send(.retry) } : nil,
            )
        }
    }

    // MARK: - Card

    private func cardView(_ card: CardView) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            ForEach(Array(card.groups.enumerated()), id: \.offset) { _, group in
                sectionTitle(group.title)
                ForEach(group.rows, id: \.id, content: rowView)
            }
            Divider()
            cardFooter(card)
        }
        .padding(Spacing.l)
        .background(FamilyPalette.card, in: RoundedRectangle(cornerRadius: CornerRadius.card))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.card")
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(verbatim: title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .accessibilityAddTraits(.isHeader)
    }

    private func rowView(_ row: ChatRowView) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            rowButton(row)
            if !row.changes.isEmpty {
                changeList(row.changes)
            }
            nutrition(row)
            if row.expanded {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    ForEach(row.details, id: \.label) { detail($0.label, $0.after ?? "—") }
                }
            }
            if !row.notes.isEmpty {
                Notice(message: row.notes.joined(separator: "\n"), tone: .warning, font: .footnote)
            }
            if let url = row.originUrl.flatMap(URL.init) {
                Link(String(localized: "chat.card.openPage"), destination: url)
                    .font(.footnote)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier(row.identifier + ".source")
            }
            saveStatus(row)
        }
    }

    private func rowButton(_ row: ChatRowView) -> some View {
        let isEditable = row.state == .unsaved || row.state == .failed
        return Button {
            send(.editRow(row.id))
        } label: {
            HStack(alignment: .top, spacing: Spacing.m) {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(verbatim: row.name)
                        .foregroundStyle(.primary)
                    ForEach([row.brand, row.origin].compactMap(\.self).filter { !$0.isEmpty }, id: \.self) {
                        Text(verbatim: $0)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: Spacing.s)
                VStack(alignment: .trailing, spacing: Spacing.xxs) {
                    Text(verbatim: row.kcal)
                        .numeral(.body, weight: .semibold)
                    Text(verbatim: row.quantity)
                        .numeral(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEditable || !canChangeCard)
        .contextMenu {
            if isEditable, canChangeCard {
                Button(String(localized: "chat.editor.remove"), systemImage: "trash", role: .destructive) {
                    send(.removeRow(row.id))
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(isEditable ? String(localized: "chat.card.editHint") : "")
        .accessibilityIdentifier(row.identifier)
    }

    /// Protein, carbs and fat in one line, and every nutrient once opened.
    @ViewBuilder
    private func nutrition(_ row: ChatRowView) -> some View {
        Button {
            withAnimation(.easeOut(duration: Motion.standard)) { send(.toggleRow(row.id)) }
        } label: {
            HStack(spacing: Spacing.m) {
                macro(String(localized: "chat.card.macro.protein"), "PROTEIN_G", in: row)
                macro(String(localized: "chat.card.macro.carbs"), "CARBS_G", in: row)
                macro(String(localized: "chat.card.macro.fat"), "FAT_G", in: row)
                Spacer(minLength: Spacing.s)
                Text(row.expanded ? String(localized: "chat.card.hide") : String(localized: "chat.card.all"))
                Image(systemName: row.expanded ? "chevron.up" : "chevron.down")
                    .accessibilityHidden(true)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(
            row.expanded ? String(localized: "chat.card.hide.hint") : String(localized: "chat.card.all.hint"),
        )
        .accessibilityIdentifier(row.identifier + ".nutrients")
        if row.expanded {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 140), spacing: Spacing.l, alignment: .top)],
                alignment: .leading,
                spacing: Spacing.xs,
            ) {
                ForEach(row.nutrients, id: \.code) { nutrient in
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                        Text(nutrient.label)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: Spacing.xs)
                        Text(verbatim: nutrient.amount)
                            .numeral(.footnote)
                    }
                    .font(.footnote)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(row.identifier + ".nutrient.\(nutrient.code)")
                }
            }
        }
    }

    private func macro(_ label: String, _ code: String, in row: ChatRowView) -> some View {
        let nutrient = row.nutrients.first { $0.code == code }
        let amount = nutrient?.amount ?? "— g"
        return Text(verbatim: "\(label) \(amount)")
            .numeral(.footnote)
            .accessibilityLabel("\(nutrient?.label ?? label) \(amount)")
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Text(verbatim: label)
                .foregroundStyle(.secondary)
            Spacer(minLength: Spacing.s)
            Text(verbatim: value)
                .multilineTextAlignment(.trailing)
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }

    private func changeList(_ changes: [ChangeView]) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(changes, id: \.label) { change in
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    Text(verbatim: change.label)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: Spacing.s)
                    Text(verbatim: change.before ?? "—")
                        .strikethrough()
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                    Text(verbatim: change.after ?? "—")
                        .fontWeight(.semibold)
                }
                .font(.footnote)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(String(
                    format: String(localized: "chat.card.change.accessibility"),
                    change.label, change.before ?? "—", change.after ?? "—",
                ))
            }
            Text(String(localized: "chat.card.pastEntries"))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func saveStatus(_ row: ChatRowView) -> some View {
        switch row.state {
        case .unsaved:
            EmptyView()
        case .saving:
            ContentState(kind: .loading(message: String(localized: "chat.save.saving")), placement: .row)
                .font(.footnote)
        case .saved:
            Notice(message: String(localized: "chat.save.saved"), tone: .success)
        case .failed:
            Notice(
                message: row.message ?? String(localized: "chat.save.notSaved"),
                tone: .error,
                action: UiAction(
                    String(localized: "assistant.retry"),
                    identifier: row.identifier + ".retry",
                    isDisabled: !canChangeCard,
                ) { send(.saveRow(row.id)) },
            )
        }
    }

    private func cardFooter(_ card: CardView) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            if let total = card.totalKcal {
                LabeledContent(String(localized: "chat.editor.total")) {
                    Text(verbatim: total)
                        .numeral(.body, weight: .semibold)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("chat.card.total")
            }
            if rows.contains(where: { $0.state == .saved }) {
                Text(card.savedCount)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("chat.card.progress")
            } else {
                Text(String(localized: "chat.card.editHint"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if card.canSave || isSaving || rows.contains(where: { $0.state == .unsaved }) {
                Button {
                    send(.saveAll)
                } label: {
                    PinnedActionLabel(
                        title: rows.count == 1 ? String(localized: "chat.card.save") : card.saveLabel,
                        isBusy: isSaving,
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(!card.canSave)
                .accessibilityIdentifier("chat.card.save")
            }
        }
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            if let error = view.composerError {
                Notice(message: error, tone: .error, messageIdentifier: "chat.composer.error")
            }
            ChatAttachmentTray(view: view.attachments, isDisabled: view.sending) { send(.attachments($0)) }
            HStack(alignment: .bottom, spacing: FloatingBar.gap) {
                messageField
                sendButton
            }
        }
        // Lines up with the tab bar below it, or with the messages where there is none.
        .padding(.horizontal, horizontalSizeClass == .regular ? Spacing.l : FloatingBar.sideMargin)
        .padding(.vertical, FloatingBar.gap)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
    }

    /// The plus button and the text share one pill, as wide as the tabs under it.
    private var messageField: some View {
        HStack(alignment: .bottom, spacing: 0) {
            ChatAddMenu(
                view: view.attachments,
                supportsImages: view.supportsImages,
                isDisabled: !canChangeCard,
            ) { send(.attachments($0)) }
            Divider()
                .frame(height: 24)
                .frame(height: FloatingBar.fieldHeight)
            TextField(
                view.card == nil
                    ? String(localized: "chat.composer.placeholder")
                    : String(localized: "chat.composer.followUp"),
                text: Binding(
                    get: { view.composer },
                    set: {
                        if $0 != view.composer {
                            send(.composer($0))
                        }
                    },
                ),
                axis: .vertical,
            )
            .lineLimit(1 ... 5)
            .focused($isComposerFocused)
            .padding(.leading, Spacing.m)
            .padding(.trailing, Spacing.l)
            .padding(.vertical, Spacing.m)
            .frame(minHeight: FloatingBar.fieldHeight)
            .accessibilityLabel(String(localized: "assistant.composer.label"))
            .accessibilityIdentifier("chat.composer")
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: FloatingBar.fieldHeight / 2))
    }

    private var sendButton: some View {
        Button {
            isComposerFocused = false
            send(.send)
        } label: {
            Image(systemName: "arrow.up")
                .fontWeight(.semibold)
                .foregroundStyle(view.canSend ? AnyShapeStyle(FamilyPalette.paper) : AnyShapeStyle(.tertiary))
                .floatingBarButton(
                    view.canSend ? .regular.tint(.accentColor) : .regular,
                    height: FloatingBar.fieldHeight,
                )
        }
        .buttonStyle(.plain)
        .disabled(!view.canSend)
        .accessibilityLabel(String(localized: "chat.send"))
        .accessibilityIdentifier("chat.send")
    }
}

private extension ChatRowView {
    var identifier: String {
        switch id {
        case let .food(id): "chat.food.\(id)"
        case let .log(id): "chat.log.\(id)"
        }
    }
}
