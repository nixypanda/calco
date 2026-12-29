import CalCoCore
import SwiftUI

struct AppRoot: View {
    @State private var core = AppCore()
    @State private var hasLeft = false
    @State private var submitted: LoginCredentials?
    @Environment(\.scenePhase) private var scenePhase

    #if CALCO_E2E
        /// Journeys count the requests their fixtures serve, and the widget would add some.
        private static let keepsWidget = false
    #else
        private static let keepsWidget = true
    #endif

    var body: some View {
        content
            .environment(core)
            .task { core.start(server: LoginServer.current, keepsWidget: Self.keepsWidget) }
            .onChange(of: core.model.user) { _, user in
                if user != nil, !core.model.unsupported, let submitted {
                    KeychainLoginCredentialsStore.shared.save(submitted)
                }
                submitted = nil
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background:
                    hasLeft = true
                case .active where hasLeft:
                    hasLeft = false
                    core.send(.clockChanged(DeviceEffects.clock()))
                    core.send(.foreground)
                default:
                    break
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                core.send(.clockChanged(DeviceEffects.clock()))
            }
    }

    @ViewBuilder
    private var content: some View {
        let model = core.model
        if model.unsupported {
            UnsupportedAccount { core.send(.logout) }
        } else if model.user != nil {
            WindowRoot()
        } else if let problem = model.startError {
            AuthRestoreFailure(problem: problem)
        } else if let pane = model.panes.last, case let .signIn(view) = pane.page {
            UsersLogin(view: view, onSubmit: { submitted = $0 }, send: { core.send(pane.id, .signIn($0)) })
        } else {
            SessionStatus()
        }
    }
}
