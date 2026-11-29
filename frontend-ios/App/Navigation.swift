//
//  Navigation.swift
//
//  A tiny, pure navigation / pane-context model for the CalCo native vertical
//  slice: diary -> food search -> food detail -> log -> diary. It tracks the
//  active pane and the shared diary-date / meal-slot context.
//

import Foundation

// MARK: - Context value types

public struct LocalDiaryDate: Equatable, Hashable, Codable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    public init?(_ string: String) {
        let parts = string.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              Self.isValid(year: year, month: month, day: day)
        else { return nil }
        self.year = year
        self.month = month
        self.day = day
    }

    public var formatted: String {
        Self.pad(year, width: 4) + "-" + Self.pad(month, width: 2) + "-" + Self.pad(day, width: 2)
    }

    private static func pad(_ value: Int, width: Int) -> String {
        let digits = String(abs(value))
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    private static func isValid(year: Int, month: Int, day: Int) -> Bool {
        guard (1 ... 12).contains(month), day >= 1 else { return false }
        return day <= daysInMonth(year: year, month: month)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 2: isLeapYear(year) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    private static func isLeapYear(_ year: Int) -> Bool {
        (year % 400 == 0) || (year % 4 == 0 && year % 100 != 0)
    }
}

public enum MealSlot: String, Codable, CaseIterable, Hashable, Sendable {
    case breakfast
    case lunch
    case dinner
    case snack
    case lateNightSnack = "late_night_snack"
}

// MARK: - Panes and layout

enum Pane: Equatable, Hashable, Codable, Sendable {
    case diary
    case foodSearch
    case foodDetail(foodID: String)
    case foodLog(foodID: String)
    case logEditor(logID: String)
}

enum PaneRole: String, Codable, Hashable, Sendable {
    case main
    case detail
}

struct VisiblePane: Equatable, Hashable, Sendable {
    let role: PaneRole
    let pane: Pane
}

enum PaneLayout: Equatable, Hashable, Sendable {
    case compact
    case expanded
}

enum PrimarySection: Equatable, Hashable, Sendable {
    case diary
    case search
}

// MARK: - Navigation state

struct NavigationState: Equatable, Codable, Sendable {
    private(set) var selectedDate: LocalDiaryDate

    private(set) var mealSlot: MealSlot?

    private var panesStorage: [Pane]

    init(date: LocalDiaryDate, mealSlot: MealSlot? = nil, panes: [Pane] = [.diary]) {
        selectedDate = date
        self.mealSlot = mealSlot
        panesStorage = Self.normalized(panes)
    }

    private static func normalized(_ panes: [Pane]) -> [Pane] {
        panes.isEmpty ? [.diary] : panes
    }

    private enum CodingKeys: String, CodingKey {
        case selectedDate
        case mealSlot
        case panes
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        selectedDate = try container.decode(LocalDiaryDate.self, forKey: .selectedDate)
        mealSlot = try container.decodeIfPresent(MealSlot.self, forKey: .mealSlot)
        let decodedPanes = try container.decodeIfPresent([Pane].self, forKey: .panes) ?? [.diary]
        panesStorage = Self.normalized(decodedPanes)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(selectedDate, forKey: .selectedDate)
        try container.encodeIfPresent(mealSlot, forKey: .mealSlot)
        try container.encode(panesStorage, forKey: .panes)
    }

    // MARK: Inspection

    var paneStack: [Pane] {
        panesStorage
    }

    var activePane: Pane {
        panesStorage.last!
    }

    var hasDetail: Bool {
        panesStorage.count > 1
    }

    var editingLogID: String? {
        switch activePane {
        case let .logEditor(logID): logID
        default: nil
        }
    }

    var primarySection: PrimarySection {
        switch activePane {
        case .diary, .logEditor: .diary
        case .foodSearch, .foodDetail, .foodLog: .search
        }
    }

    func visiblePanes(for layout: PaneLayout) -> [VisiblePane] {
        switch layout {
        case .compact:
            return [VisiblePane(role: hasDetail ? .detail : .main, pane: activePane)]

        case .expanded:
            guard panesStorage.count > 1 else {
                return [VisiblePane(role: .main, pane: .diary)]
            }
            return [
                VisiblePane(role: .main, pane: panesStorage[panesStorage.count - 2]),
                VisiblePane(role: .detail, pane: panesStorage[panesStorage.count - 1]),
            ]
        }
    }

    // MARK: Flow transitions

    /// Opens the log editor over the diary without touching the selected date,
    /// so backing out returns to the same day the log was tapped from.
    mutating func openLogEditor(logID: String) {
        guard activePane != .logEditor(logID: logID) else { return }
        panesStorage = [.diary, .logEditor(logID: logID)]
    }

    @discardableResult
    mutating func back() -> Bool {
        guard panesStorage.count > 1 else { return false }
        panesStorage.removeLast()
        return true
    }
}
