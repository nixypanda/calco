import CalCoCore
import SwiftUI

struct AssistantTab: View {
    @Environment(AppCore.self) private var core

    var body: some View {
        NavigationStack {
            if let pane = core.stacks[.assistant]?.first, case let .chat(view) = pane.page {
                AssistantChat(view: view) { core.send(pane.id, .chat($0)) }
            }
        }
    }
}
