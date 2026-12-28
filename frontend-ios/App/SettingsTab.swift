import ComposableArchitecture
import SwiftUI

public enum SettingsDestination: Equatable, Sendable {
    case goals
    case mealSlots
}

@Reducer
public struct SettingsTab {
    @Reducer
    public enum Path {
        case goals(GoalSettings)
        case mealSlots(MealSlotSettings)
        case accountSettings(SettingsApiKeys)
    }

    @ObservableState
    public struct State: Equatable {
        public let sessionGeneration: UInt64
        public let accountID: String
        public var today: LocalDiaryDate
        public var savedNotice: SettingsDestination?
        public var path = StackState<Path.State>()

        public var apiKeysClipboardReceipt: APIKeyClipboardReceipt? {
            for element in path {
                if case let .accountSettings(settings) = element {
                    return settings.clipboardReceipt
                }
            }
            return nil
        }

        public init(
            sessionGeneration: UInt64,
            accountID: String,
            today: LocalDiaryDate,
        ) {
            self.sessionGeneration = sessionGeneration
            self.accountID = accountID
            self.today = today
        }
    }

    public enum Action: Sendable {
        case openGoals
        case openMealSlots
        case openAPIKeys
        case open(SettingsDestination)
        case popBlocked
        case path(StackActionOf<Path>)
        case goalEditor(settingsID: UUID, action: GoalSettings.Action)
        case mealSlotEditor(settingsID: UUID, action: MealSlotSettings.Action)
        case todayChanged(LocalDiaryDate)
        case clearAPIKeyClipboard
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case goalSaved(targets: DiaryGoalTargets, effectiveDate: LocalDiaryDate)
        case preferencesSaved(DiaryPrefs)
        case sessionExpired
    }

    @Dependency(\.date) var date
    @Dependency(\.uuid) var uuid

    private enum CancelID: Hashable {
        case editor(UUID)
    }

    private static func owners(in state: State) -> Set<UUID> {
        Set(state.path.compactMap {
            switch $0 {
            case let .goals(child): child.id
            case let .mealSlots(child): child.id
            case .accountSettings: nil
            }
        })
    }

    public static func open(_ destination: SettingsDestination, in state: inout State) {
        @Dependency(\.uuid) var uuid
        clearAPIKeyClipboards(&state)
        for id in state.path.ids {
            let keep: Bool = switch state.path[id: id] {
            case let .goals(child): child.isLeaveGuarded
            case let .mealSlots(child): child.isLeaveGuarded
            default: false
            }
            if !keep {
                state.path[id: id] = nil
            }
        }
        state.savedNotice = nil
        if let id = state.path.ids.first(where: { id in
            switch (destination, state.path[id: id]) {
            case (.goals, .goals), (.mealSlots, .mealSlots): true
            default: false
            }
        }) {
            guard id != state.path.ids.last, let child = state.path[id: id] else { return }
            state.path[id: id] = nil
            state.path.append(child)
            return
        }
        append(destination, in: &state, id: uuid())
    }

    private static func append(_ destination: SettingsDestination, in state: inout State, id: UUID) {
        state.savedNotice = nil
        switch destination {
        case .goals:
            state.path.append(.goals(GoalSettings.State(
                accountID: state.accountID, today: state.today,
                sessionGeneration: state.sessionGeneration, id: id,
            )))
        case .mealSlots:
            state.path.append(.mealSlots(MealSlotSettings.State(
                accountID: state.accountID, sessionGeneration: state.sessionGeneration, id: id,
            )))
        }
    }

    static func clearAPIKeyClipboards(_ state: inout State) {
        for id in state.path.ids {
            guard case var .accountSettings(child)? = state.path[id: id] else { continue }
            SettingsApiKeys().clearOnDismiss(&child)
            state.path[id: id] = .accountSettings(child)
        }
    }

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            let owners = Self.owners(in: state)
            let effect: Effect<Action> = if case let .path(.popFrom(id)) = action,
                                            let index = state.path.ids.firstIndex(of: id),
                                            state.path.ids[index...].contains(where: { id in
                                                switch state.path[id: id] {
                                                case let .goals(child): child.isLeaveGuarded
                                                case let .mealSlots(child): child.isLeaveGuarded
                                                default: false
                                                }
                                            })
            {
                stack._reduce(into: &state, action: .popBlocked)
            } else {
                stack._reduce(into: &state, action: action)
            }
            return .merge(
                [effect] + owners.subtracting(Self.owners(in: state)).map { .cancel(id: CancelID.editor($0)) },
            )
        }
    }

    /// Always reconcile stack lifetime; only Account is stack-scoped, while
    /// editors use UUID-owned effects so re-appending a draft cannot cancel it.
    private var stack: some ReducerOf<Self> {
        Reduce(reduce)
            .forEach(\.path, action: \.path) {
                Reduce<Path.State, Path.Action> { state, action in
                    guard case var .accountSettings(child) = state,
                          case let .accountSettings(childAction) = action else { return .none }
                    let effect = SettingsApiKeys()._reduce(into: &child, action: childAction)
                    state = .accountSettings(child)
                    return effect.map { .accountSettings($0) }
                }
            }
    }

    private func reduce(state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .goalEditor(owner, childAction):
            guard let id = state.path.ids.first(where: {
                state.path[id: $0, case: \.goals]?.id == owner
            }) else { return .none }
            return reduce(state: &state, action: .path(.element(id: id, action: .goals(childAction))))
        case let .mealSlotEditor(owner, childAction):
            guard let id = state.path.ids.first(where: {
                state.path[id: $0, case: \.mealSlots]?.id == owner
            }) else { return .none }
            return reduce(state: &state, action: .path(.element(id: id, action: .mealSlots(childAction))))
        case let .path(.element(id, .goals(childAction))):
            guard var child = state.path[id: id, case: \.goals] else { return .none }
            let owner = child.id
            let effect = GoalSettings()._reduce(into: &child, action: childAction)
            state.path[id: id] = .goals(child)
            return .merge(
                effect.map { .goalEditor(settingsID: owner, action: $0) }
                    .cancellable(id: CancelID.editor(owner)),
                core(state: &state, action: action),
            )
        case let .path(.element(id, .mealSlots(childAction))):
            guard var child = state.path[id: id, case: \.mealSlots] else { return .none }
            let owner = child.id
            let effect = MealSlotSettings()._reduce(into: &child, action: childAction)
            state.path[id: id] = .mealSlots(child)
            return .merge(
                effect.map { .mealSlotEditor(settingsID: owner, action: $0) }
                    .cancellable(id: CancelID.editor(owner)),
                core(state: &state, action: action),
            )
        default:
            return core(state: &state, action: action)
        }
    }

    private func core(state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .open(destination):
            Self.open(destination, in: &state)
            return .none

        case .openGoals:
            Self.append(.goals, in: &state, id: uuid())
            return .none

        case .openMealSlots:
            Self.append(.mealSlots, in: &state, id: uuid())
            return .none

        case .openAPIKeys:
            state.savedNotice = nil
            // Guarded selection like goals/slots: re-tapping while buried
            // under another destination brings it forward instead of a
            // silent dead tap; already-on-top stays a no-op.
            if let existingID = state.path.ids.first(where: { id in
                if case .accountSettings = state.path[id: id] {
                    return true
                }
                return false
            }) {
                guard existingID != state.path.ids.last,
                      let child = state.path[id: existingID]
                else { return .none }
                state.path[id: existingID] = nil
                state.path.append(child)
                return .none
            }
            state.path.append(.accountSettings(SettingsApiKeys.State(
                accountID: state.accountID,
                generation: state.sessionGeneration,
                now: date(),
            )))
            return .none

        case let .path(.element(id, .goals(.delegate(.goalSaved(owner, generation, targets, date))))):
            guard let child = state.path[id: id, case: \.goals],
                  child.id == owner, child.sessionGeneration == generation,
                  generation == state.sessionGeneration else { return .none }
            state.path[id: id] = nil
            state.savedNotice = .goals
            return .send(.delegate(.goalSaved(targets: targets, effectiveDate: date)))

        case let .path(.element(id, .mealSlots(.delegate(.preferencesSaved(owner, generation, prefs))))):
            guard let child = state.path[id: id, case: \.mealSlots],
                  child.id == owner, child.sessionGeneration == generation,
                  generation == state.sessionGeneration else { return .none }
            state.path[id: id] = nil
            state.savedNotice = .mealSlots
            return .send(.delegate(.preferencesSaved(prefs)))

        case let .path(.element(id, .goals(.delegate(.close(owner))))):
            guard state.path[id: id, case: \.goals]?.id == owner else { return .none }
            state.path[id: id] = nil
            return .none

        case let .path(.element(id, .mealSlots(.delegate(.close(owner))))):
            guard state.path[id: id, case: \.mealSlots]?.id == owner else { return .none }
            state.path[id: id] = nil
            return .none

        case let .path(.element(id, .goals(.delegate(.sessionExpired(owner, generation))))):
            guard let child = state.path[id: id, case: \.goals],
                  child.id == owner, child.sessionGeneration == generation,
                  generation == state.sessionGeneration else { return .none }
            return .send(.delegate(.sessionExpired))

        case let .path(.element(id, .mealSlots(.delegate(.sessionExpired(owner, generation))))):
            guard let child = state.path[id: id, case: \.mealSlots],
                  child.id == owner, child.sessionGeneration == generation,
                  generation == state.sessionGeneration else { return .none }
            return .send(.delegate(.sessionExpired))

        case .path(.element(_, .accountSettings(.delegate(.sessionExpired)))):
            return .send(.delegate(.sessionExpired))

        case let .path(.popFrom(id)):
            if case var .accountSettings(child)? = state.path[id: id] {
                SettingsApiKeys().clearOnDismiss(&child)
                state.path[id: id] = .accountSettings(child)
            }
            return .none

        case let .todayChanged(today):
            state.today = today
            return .concatenate(state.path.ids.compactMap { id in
                guard case .goals? = state.path[id: id] else { return nil }
                return .send(.path(.element(id: id, action: .goals(.todayChanged(today)))))
            })

        case .clearAPIKeyClipboard:
            Self.clearAPIKeyClipboards(&state)
            return .none

        case .path, .goalEditor, .mealSlotEditor, .popBlocked, .delegate:
            return .none
        }
    }
}

extension SettingsTab.Path.State: Equatable {}
extension SettingsTab.Path.State: Sendable {}
extension SettingsTab.Path.Action: Sendable {}

public extension SettingsTab {
    struct Content: View {
        @Bindable private var store: StoreOf<SettingsTab>
        private let onSignOut: () -> Void
        private let connectedServer: URL?
        @SwiftUI.State private var isSignOutPresented = false
        @Environment(\.paneLayout) private var paneLayout

        public init(
            store: StoreOf<SettingsTab>,
            onSignOut: @escaping () -> Void,
            connectedServer: URL?,
        ) {
            self.store = store
            self.onSignOut = onSignOut
            self.connectedServer = connectedServer
        }

        public var body: some View {
            if paneLayout != .stack {
                split
            } else {
                NavigationStack(path: $store.scope(state: \.path, action: \.path)) {
                    rootView(usesSelectionOpen: false)
                } destination: { pathStore in
                    destinationView(pathStore)
                }
            }
        }

        /// Regular width: root list beside the selected destination. The
        /// detail stack shares the compact path state, so its top is the
        /// current destination and rotation restores it as a push.
        private var split: some View {
            SidebarSplit {
                NavigationStack {
                    rootView(usesSelectionOpen: true)
                }
            } detail: {
                NavigationStack(path: $store.scope(state: \.path, action: \.path)) {
                    ContentState(kind: .empty(
                        title: String(localized: "settings.detail.empty.title"),
                        message: String(localized: "settings.detail.empty.message"),
                        systemImage: "gearshape",
                        action: nil,
                    ))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("settings.detail.empty")
                    .background(FamilyPalette.paper)
                } destination: { pathStore in
                    // Lone split detail: Back would only reach the empty pane.
                    destinationView(pathStore, cappedWidth: 560, hidesBack: store.path.count == 1)
                }
            }
        }

        @ViewBuilder
        private func destinationView(
            _ pathStore: StoreOf<Path>, cappedWidth: CGFloat = 560, hidesBack: Bool = false,
        ) -> some View {
            switch pathStore.case {
            case let .goals(child):
                GoalSettings.Content(store: child, hidesBack: hidesBack)
                    .adaptiveContentWidth(cappedWidth)
            case let .mealSlots(child):
                MealSlotSettings.Content(store: child, hidesBack: hidesBack)
                    .adaptiveContentWidth(cappedWidth)
            case let .accountSettings(accountStore):
                // The keys list is inset-grouped with card rows on paper;
                // keep its content at the grouped width.
                SettingsApiKeys.Content(store: accountStore, hidesBack: hidesBack)
                    .adaptiveContentWidth(cappedWidth)
            }
        }

        private var lastPathIsGoals: Bool {
            if case .goals? = store.path.last {
                return true
            }
            return false
        }

        private var lastPathIsMealSlots: Bool {
            if case .mealSlots? = store.path.last {
                return true
            }
            return false
        }

        private var lastPathIsAccountSettings: Bool {
            if case .accountSettings? = store.path.last {
                return true
            }
            return false
        }

        private func rootView(usesSelectionOpen: Bool) -> some View {
            List {
                if store.savedNotice != nil {
                    Notice(message: String(localized: "settings.saved"), tone: .success,
                           messageIdentifier: "settings.saved")
                        .listRowBackground(FamilyPalette.card)
                }
                Section(String(localized: "tab.diary")) {
                    // Split rows reuse the guarded open() selection (an
                    // already-open dirty editor is kept, not duplicated).
                    row(String(localized: "settings.goals.title"), icon: "target",
                        identifier: "settings.row.goals",
                        isSelected: usesSelectionOpen && lastPathIsGoals,
                        onSidebar: usesSelectionOpen,
                        showsChevron: !usesSelectionOpen)
                    {
                        store.send(usesSelectionOpen ? .open(.goals) : .openGoals)
                    }
                    row(String(localized: "settings.slots.title"), icon: "list.bullet",
                        identifier: "settings.row.slots",
                        isSelected: usesSelectionOpen && lastPathIsMealSlots,
                        onSidebar: usesSelectionOpen,
                        showsChevron: !usesSelectionOpen)
                    {
                        store.send(usesSelectionOpen ? .open(.mealSlots) : .openMealSlots)
                    }
                }
                .listRowBackground(FamilyPalette.card)
                Section {
                    row(String(localized: "apiKeys.title"), icon: "key",
                        identifier: "settings.apiKeys.entry",
                        isSelected: usesSelectionOpen && lastPathIsAccountSettings,
                        onSidebar: usesSelectionOpen,
                        showsChevron: !usesSelectionOpen) { store.send(.openAPIKeys) }
                    if let connectedServer {
                        LabeledContent(String(localized: "settings.server.connected"),
                                       value: connectedServer.absoluteString)
                            .sidebarSelection(false, onSidebar: usesSelectionOpen)
                            .accessibilityIdentifier("settings.server.connected")
                    }
                } header: {
                    Text(String(localized: "settings.account.title"))
                }
                .listRowBackground(FamilyPalette.card)
                Section {
                    Button(role: .destructive) { isSignOutPresented = true } label: {
                        Label(String(localized: "auth.signOut"), systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .accessibilityIdentifier("auth.signOut")
                    .confirmationDialog(String(localized: "settings.signOut.confirmTitle"),
                                        isPresented: $isSignOutPresented, titleVisibility: .visible)
                    {
                        Button(String(localized: "auth.signOut"), role: .destructive) {
                            // The split sidebar can reach Sign Out while an
                            // API-key secret is revealed in the detail column;
                            // clear owned clipboards in the action path itself.
                            store.send(.clearAPIKeyClipboard)
                            onSignOut()
                        }
                        .accessibilityIdentifier("settings.signOut.confirm")
                        Button(String(localized: "diary.common.cancel"), role: .cancel) {}
                    } message: {
                        Text(String(localized: "settings.signOut.confirmMessage"))
                    }
                    .sidebarSelection(false, onSidebar: usesSelectionOpen)
                }
            }
            .scrollContentBackground(.hidden)
            .background(FamilyPalette.paper)
            .sidebarListStyle(usesSelectionOpen)
            .accessibilityIdentifier("settings.root")
            .navigationTitle(String(localized: "tab.settings"))
            .navigationBarTitleDisplayMode(.inline)
        }

        private func row(
            _ title: String, icon: String, identifier: String,
            isSelected: Bool = false, onSidebar: Bool = false,
            showsChevron: Bool = true,
            action: @escaping () -> Void,
        ) -> some View {
            Button(action: action) {
                HStack(spacing: 0) {
                    Label(title, systemImage: icon)
                    Spacer()
                    if showsChevron {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(identifier)
            .sidebarSelection(isSelected, onSidebar: onSidebar)
        }
    }
}
