import CalCoCore
import Foundation
import Observation
import WidgetKit

/// What the core asks of the device: the camera, photos, the clipboard, the clock and the widget.
@MainActor
@Observable
final class DeviceEffects {
    struct Scroll: Equatable {
        let id = UUID()
        let target: String
    }

    typealias PhotoSource = @Sendable () async throws -> Data

    private(set) var scroll: Scroll?
    /// A new value for each scan, so every scan gets a fresh camera.
    private(set) var scan: UUID?
    private(set) var isCameraDenied = false
    private(set) var photos: [String: AssistantPhoto] = [:]
    @ObservationIgnored var send: (ScannerEvent) -> Void = { _ in }
    @ObservationIgnored private var chosenPhotos: [PhotoSource] = []
    @ObservationIgnored private var chat: Task<Void, Never>?
    @ObservationIgnored private let clipboard = SecretClipboard()
    @ObservationIgnored private let widget = WidgetSummaryStore(
        appGroup: WidgetSummaryStore.appGroupFromInfoPlist(),
    )

    func perform(
        _ operation: ShellOp, network: Network, answer: @escaping @MainActor (ShellReply) -> Void,
    ) {
        switch operation {
        // The tabs and stacks follow the core's panes, and the app has one language.
        case .navigate, .setLanguage:
            break
        case let .copyText(text):
            clipboard.copy(text)
            answer(.done)
        case .startScanner:
            startScanner()
        case .stopScanner:
            scan = nil
        case let .preparePhotos(limit):
            let sources = chosenPhotos.prefix(Int(limit))
            chosenPhotos = []
            Task { await answer(prepare(Array(sources))) }
        case let .forgetPhotos(ids):
            ids.forEach { photos[$0] = nil }
        case let .sendChat(url, request, ids):
            chat = Task { [photos] in
                let photos = ids.compactMap { photos[$0]?.jpegData }
                let reply = await Self.sendChat(url, request: request, photos: photos, network: network)
                if !Task.isCancelled {
                    answer(reply)
                }
            }
        case .cancelChat:
            chat?.cancel()
        case .readClock:
            answer(.clock(clock: Self.clock(), freshId: UUID().uuidString.lowercased()))
        case let .scrollTo(target):
            scroll = Scroll(target: target)
        case let .saveWidget(day):
            if widget?.save(WidgetDaySummary(day)) == true {
                Self.reloadWidget()
            }
        case .clearWidget:
            if widget?.clear() == true {
                Self.reloadWidget()
            }
        }
    }

    static func clock(now: Date = Date(), timeZone: TimeZone = .current) -> DeviceClock {
        let parts = Calendar.gregorian(in: timeZone)
            .dateComponents([.year, .month, .day, .hour, .minute], from: now)
        func part(_ value: Int?, _ format: String = "%02d") -> String {
            String(format: format, value ?? 0)
        }
        return DeviceClock(
            today: "\(part(parts.year, "%04d"))-\(part(parts.month))-\(part(parts.day))",
            localTime: "\(part(parts.hour)):\(part(parts.minute))",
            timezone: timeZone.identifier,
            country: Locale.current.region?.identifier,
        )
    }

    func forgetSession() {
        chat?.cancel()
        scan = nil
        photos = [:]
        chosenPhotos = []
        clearCopiedSecret()
    }

    func clearCopiedSecret() {
        clipboard.clear()
    }

    // MARK: - Camera

    private func startScanner() {
        let id = UUID()
        scan = id
        isCameraDenied = false
        Task {
            let availability = await BarcodeCameraClient.live.prepare()
            guard scan == id else { return }
            isCameraDenied = availability == .denied
            switch availability {
            case .ready: send(.started)
            case .unsupported: failScan(String(localized: "barcode.camera.unsupported"))
            case .unavailable: failScan(String(localized: "barcode.camera.unavailable"))
            case .denied: failScan(String(localized: "barcode.camera.denied"))
            case .restricted: failScan(String(localized: "barcode.camera.restricted"))
            }
        }
    }

    func detected(_ code: String, in id: UUID) {
        guard scan == id else { return }
        send(.detected(code))
    }

    func cameraFailed(_ failure: BarcodeCameraFailure, in id: UUID) {
        guard scan == id else { return }
        failScan(failure == .couldNotStart
            ? String(localized: "barcode.camera.failed")
            : String(localized: "barcode.camera.unavailable"))
    }

    private func failScan(_ message: String) {
        scan = nil
        send(.failed(message))
    }

    // MARK: - Photos

    /// Holds photos until the core says how many it takes.
    func choosePhotos(_ sources: [PhotoSource]) {
        chosenPhotos = sources
    }

    private func prepare(_ sources: [PhotoSource]) async -> ShellReply {
        var ids: [String] = []
        for source in sources {
            guard let photo = try? await AssistantPhoto.transcoded(from: source()) else { continue }
            let id = photo.id.uuidString
            photos[id] = photo
            ids.append(id)
        }
        return .photos(ids: ids, unreadable: UInt32(sources.count - ids.count))
    }

    private static func sendChat(
        _ url: String, request: String, photos: [Data], network: Network,
    ) async -> ShellReply {
        guard let url = URL(string: url) else { return .failed }
        do {
            let upload = ChatUpload(request: request, photos: photos).urlRequest(to: url)
            let (data, response) = try await network.send(upload)
            return .http(
                status: UInt16(response.statusCode),
                retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(UInt32.init),
                body: [UInt8](data),
            )
        } catch URLError.timedOut {
            return .timedOut
        } catch {
            return .failed
        }
    }

    private static func reloadWidget() {
        WidgetCenter.shared.reloadTimelines(ofKind: CalCoWidgetKind.daySummary)
    }
}

private extension WidgetDaySummary {
    init(_ day: WidgetDay) {
        self.init(
            version: Self.schemaVersion,
            date: day.date,
            generatedAt: Date(),
            eaten: Macros(day.eaten),
            target: Macros(day.target),
            pastDays: day.past.map { Day(date: $0.date, kcal: $0.kcal) },
        )
    }
}

private extension WidgetDaySummary.Macros {
    init(_ macros: WidgetMacros) {
        self.init(kcal: macros.kcal, proteinG: macros.protein, carbsG: macros.carbs, fatG: macros.fat)
    }
}
