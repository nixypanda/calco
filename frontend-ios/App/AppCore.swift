import CalCoCore
import CalCoFFI
import Foundation
import Observation

/// One window's copy of the shared Rust core, and the only way to reach it. The core decides
/// everything the app does; this passes events in, carries out the effects that come back, and
/// publishes what to show.
@MainActor
@Observable
final class AppCore {
    private(set) var model: ViewModel
    /// The pages open in each tab. The core only describes the tab on screen, so the others are
    /// kept as they were last seen.
    private(set) var stacks: [TabRoot: [PaneView]] = [:]
    private(set) var current = TabRoot.diary
    /// The Library segment last on screen.
    private(set) var library = TabRoot.foods
    let device: DeviceEffects

    /// Every page seen this session: SwiftUI still draws one while it animates away.
    @ObservationIgnored private var seen: [UInt32: PaneView] = [:]
    @ObservationIgnored private nonisolated(unsafe) let handle = calco_new()
    @ObservationIgnored private let network: Network
    @ObservationIgnored private var timers: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored private var needsRender = false
    private static let windows = NSHashTable<AppCore>.weakObjects()

    init(network: Network = Network()) {
        self.network = network
        device = DeviceEffects()
        model = Self.read(calco_view(handle), as: ViewModel.bincodeDeserialize)!
        device.send = { [weak self] event in self?.sendToCurrentPage(event) }
        Self.windows.add(self)
    }

    deinit {
        calco_drop(handle)
    }

    func start(server: URL?, keepsWidget: Bool) {
        send(.start(Start(
            apiBase: server?.absoluteString ?? "",
            language: .english,
            clock: DeviceEffects.clock(),
            path: TabRoot.diary.path,
            native: true,
            widget: keepsWidget,
        )))
    }

    func send(_ event: Event) {
        guard let input = try? event.bincodeSerialize() else { return }
        perform(calco_update(handle, input, input.count))
        render()
    }

    func send(_ pane: UInt32, _ event: PageEvent) {
        send(.page(pane: pane, event: event))
    }

    func pane(_ id: UInt32) -> PaneView? {
        stacks[current]?.first { $0.id == id } ?? seen[id]
    }

    func select(_ root: TabRoot) {
        guard root != current else { return }
        send(.select(root.path))
    }

    /// Returns to the page below this one.
    func close(_ pane: UInt32) {
        guard let panes = stacks[current], let index = panes.firstIndex(where: { $0.id == pane }), index > 0
        else { return }
        send(.back(panes[index - 1].id))
    }

    private func sendToCurrentPage(_ event: ScannerEvent) {
        guard let pane = model.panes.last else { return }
        switch pane.page {
        case .search: send(pane.id, .search(.scanner(event)))
        case .chat: send(pane.id, .chat(.attachments(.scanner(event))))
        default: break
        }
    }

    // MARK: - Effects

    private func perform(_ output: CalCoBytes) {
        for request in Self.read(output, as: Requests.bincodeDeserialize)?.value ?? [] {
            switch request.effect {
            case .render:
                needsRender = true
            case let .http(call):
                Task { [weak self, network] in
                    let result = await network.perform(call)
                    self?.answer(request.id, try? result.bincodeSerialize())
                }
            case let .time(operation):
                perform(operation, for: request.id)
            case let .shell(operation):
                device.perform(operation, network: network) { [weak self] reply in
                    self?.answer(request.id, try? reply.bincodeSerialize())
                }
            }
        }
    }

    private func perform(_ operation: TimeRequest, for request: UInt32) {
        switch operation {
        case .now:
            answer(request, try? TimeResponse.now(instant: Instant(.now)).bincodeSerialize())
        case let .notifyAt(id, instant):
            let delay = max(0, instant.date.timeIntervalSinceNow)
            wait(.seconds(delay), id: id, thenAnswer: .instantArrived(id: id), to: request)
        case let .notifyAfter(id, duration):
            wait(
                .nanoseconds(Int64(clamping: duration.nanos)),
                id: id,
                thenAnswer: .durationElapsed(id: id),
                to: request,
            )
        case let .clear(id):
            timers.removeValue(forKey: id.value)?.cancel()
            answer(request, try? TimeResponse.cleared(id: id).bincodeSerialize())
        }
    }

    private func wait(
        _ duration: Swift.Duration, id: TimerId, thenAnswer response: TimeResponse, to request: UInt32,
    ) {
        timers[id.value] = Task { [weak self] in
            guard await (try? Task.sleep(for: duration)) != nil else { return }
            self?.timers[id.value] = nil
            self?.answer(request, try? response.bincodeSerialize())
        }
    }

    private func answer(_ request: UInt32, _ reply: [UInt8]?) {
        guard let reply else { return }
        perform(calco_resolve(handle, request, reply, reply.count))
        render()
    }

    // MARK: - Showing

    private func render() {
        guard needsRender else { return }
        needsRender = false
        guard let next = Self.read(calco_view(handle), as: ViewModel.bincodeDeserialize), next != model
        else { return }
        let before = model.user
        if next.user != before {
            stacks = [:]
            seen = [:]
            current = .diary
            library = .foods
            device.forgetSession()
        }
        model = next
        for pane in next.panes {
            // A key's secret isn't kept once its page closes.
            if case .newApiKey = pane.page {
                continue
            }
            seen[pane.id] = pane
        }
        if let root = next.panes.first.flatMap({ TabRoot(path: $0.path) }) {
            stacks[root] = next.panes
            current = root
            if root == .foods || root == .meals {
                library = root
            }
        }
        if before != nil, next.user == nil {
            Self.tellOtherWindows(besides: self)
        }
    }

    /// The windows share one cookie, so the others find out that their session is over.
    private static func tellOtherWindows(besides window: AppCore) {
        for other in windows.allObjects where other !== window && other.model.user != nil {
            Task { other.send(.foreground) }
        }
    }

    private static func read<Value>(
        _ bytes: CalCoBytes, as decode: ([UInt8]) throws -> Value,
    ) -> Value? {
        defer { calco_free(bytes) }
        guard let data = bytes.data else { return nil }
        return try? decode(Array(UnsafeBufferPointer(start: data, count: bytes.len)))
    }
}

/// The first page of a stack. Library keeps one for each of its segments.
enum TabRoot: String, CaseIterable, Hashable {
    case diary = "/home"
    case foods = "/foods/custom"
    case meals = "/meals"
    case settings = "/settings"
    case assistant = "/ai"

    var path: String {
        rawValue
    }

    init?(path: String) {
        self.init(rawValue: String(path.prefix { $0 != "?" }))
    }
}

private extension Instant {
    init(_ date: Date) {
        let time = date.timeIntervalSince1970
        self.init(seconds: UInt64(time), nanos: UInt32((time - time.rounded(.down)) * 1_000_000_000))
    }

    var date: Date {
        Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanos) / 1_000_000_000)
    }
}
