import CalCoCore
import SwiftUI

enum WindowTab: Hashable {
    case diary
    case library
    case settings
    case assistant

    init(_ root: TabRoot) {
        self = switch root {
        case .diary: .diary
        case .foods, .meals: .library
        case .settings: .settings
        case .assistant: .assistant
        }
    }
}

struct WindowRoot: View {
    @Environment(AppCore.self) private var core
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    /// iOS 26 sets only the search tab apart from the others. iOS 27 draws
    /// that one inside the bar and has a role of its own for this. A regular
    /// width has a top bar, where the role would drop the title.
    private var assistantRole: TabRole? {
        if horizontalSizeClass == .regular {
            nil
        } else if #available(iOS 27, *) {
            .prominent
        } else {
            .search
        }
    }

    private var selection: Binding<WindowTab> {
        Binding(get: { WindowTab(core.current) }, set: { tab in
            guard tab != WindowTab(core.current) else { return }
            switch tab {
            case .diary: core.select(.diary)
            case .library: core.select(core.library)
            case .settings: core.select(.settings)
            case .assistant: core.select(.assistant)
            }
        })
    }

    var body: some View {
        GeometryReader { geometry in
            TabView(selection: selection) {
                Tab(String(localized: "tab.diary"), systemImage: "book.closed", value: .diary) {
                    DiaryTab()
                }
                .accessibilityIdentifier("app.tab.diary")

                Tab(String(localized: "library.title"), systemImage: "books.vertical", value: .library) {
                    LibraryTab()
                }
                .accessibilityIdentifier("app.tab.library")

                Tab(String(localized: "tab.settings"), systemImage: "gearshape", value: .settings) {
                    SettingsTab()
                }
                .accessibilityIdentifier("app.tab.settings")

                Tab(value: .assistant, role: assistantRole) {
                    AssistantTab()
                } label: {
                    Label {
                        Text(String(localized: "chat.title"))
                    } icon: {
                        RingoTabIcon.image(colorScheme: colorScheme, scale: displayScale)
                    }
                }
                .accessibilityIdentifier("app.tab.assistant")
            }
            .environment(\.paneLayout, .resolve(
                width: geometry.size.width,
                isRegular: horizontalSizeClass == .regular,
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            ))
        }
        .alert(
            core.model.startError?.title ?? "",
            isPresented: Binding(get: { core.model.startError != nil }, set: { _ in core.send(.dismissError) }),
        ) {
            Button(String(localized: "auth.common.ok")) { core.send(.dismissError) }
        } message: {
            Text(core.model.startError?.message ?? "")
        }
    }
}
