import Foundation
import JavaScriptCore
import Security

public enum AIProtocolKind: String, CaseIterable, Codable, Sendable {
    case openAICompatible = "openai"
    case anthropic = "anthropic"
    case gemini = "gemini"

    public var label: String {
        switch self {
        case .openAICompatible: return "OpenAI Compatible"
        case .anthropic: return "Anthropic (Claude)"
        case .gemini: return "Google Gemini"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .openAICompatible: return "https://api.openai.com/v1"
        case .anthropic: return "https://api.anthropic.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        }
    }

    public var defaultModel: String {
        switch self {
        case .openAICompatible: return "gpt-4o-mini"
        case .anthropic: return "claude-3-5-sonnet-latest"
        case .gemini: return "gemini-2.0-flash"
        }
    }
}

public struct AIConfig: Equatable, Sendable {
    public var protocolKind: AIProtocolKind
    public var baseURL: String
    public var model: String
    public var apiKey: String
    public var customInstructions: String

    public init(
        protocolKind: AIProtocolKind = .openAICompatible,
        baseURL: String? = nil,
        model: String? = nil,
        apiKey: String = "",
        customInstructions: String = ""
    ) {
        self.protocolKind = protocolKind
        let trimmedBase = (baseURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseURL = trimmedBase.isEmpty ? protocolKind.defaultBaseURL : trimmedBase
        self.model = trimmedModel.isEmpty ? protocolKind.defaultModel : trimmedModel
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.customInstructions = customInstructions
    }

    public mutating func switchProtocol(to newKind: AIProtocolKind) {
        let oldKind = protocolKind
        protocolKind = newKind
        if baseURL == oldKind.defaultBaseURL || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            baseURL = newKind.defaultBaseURL
        }
        if model == oldKind.defaultModel || model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            model = newKind.defaultModel
        }
    }

    public var isConfigured: Bool {
        !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public protocol AIKeychainStoring {
    func readKey(account: String) -> String
    func writeKey(_ value: String, account: String) throws
}

public struct SystemAIKeychainStore: AIKeychainStoring {
    private let service = "com.wutongyuonce.Itsycal.AI"

    private let updateItem: (CFDictionary, CFDictionary) -> OSStatus
    private let addItem: (CFDictionary) -> OSStatus
    private let deleteItem: (CFDictionary) -> OSStatus

    public init() {
        self.init(updateItem: SecItemUpdate, addItem: { SecItemAdd($0, nil) }, deleteItem: SecItemDelete)
    }

    // Exercise Security failure paths without touching the real Keychain.
    init(
        updateItem: @escaping (CFDictionary, CFDictionary) -> OSStatus,
        addItem: @escaping (CFDictionary) -> OSStatus,
        deleteItem: @escaping (CFDictionary) -> OSStatus
    ) {
        self.updateItem = updateItem
        self.addItem = addItem
        self.deleteItem = deleteItem
    }

    public func readKey(account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text
    }

    public func writeKey(_ value: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let status: OSStatus
        if trimmed.isEmpty {
            let deleted = deleteItem(query as CFDictionary)
            status = deleted == errSecItemNotFound ? errSecSuccess : deleted
        } else {
            let data = Data(trimmed.utf8)
            let updated = updateItem(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if updated == errSecItemNotFound {
                var addQuery = query
                addQuery[kSecValueData as String] = data
                addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                status = addItem(addQuery as CFDictionary)
            } else {
                status = updated
            }
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)",
            ])
        }
    }
}

public final class AIConfigStore {
    public static let shared = AIConfigStore()

    private let defaults: UserDefaults
    private let keychain: AIKeychainStoring

    private let kProtocol = "AIProtocolKind"
    private let kBaseURL = "AIBaseURL"
    private let kModel = "AIModel"
    private let kCustomInstructions = "AICustomInstructions"

    public init(defaults: UserDefaults = .standard, keychain: AIKeychainStoring = SystemAIKeychainStore()) {
        self.defaults = defaults
        self.keychain = keychain
    }

    public func load() -> AIConfig {
        let rawKind = defaults.string(forKey: kProtocol) ?? AIProtocolKind.openAICompatible.rawValue
        let kind = AIProtocolKind(rawValue: rawKind) ?? .openAICompatible
        let baseURL = defaults.string(forKey: kBaseURL)
        let model = defaults.string(forKey: kModel)
        let instructions = defaults.string(forKey: kCustomInstructions) ?? ""
        let apiKey = keychain.readKey(account: "default")
        return AIConfig(protocolKind: kind, baseURL: baseURL, model: model, apiKey: apiKey, customInstructions: instructions)
    }

    public func save(_ config: AIConfig) throws {
        try keychain.writeKey(config.apiKey, account: "default")
        defaults.set(config.protocolKind.rawValue, forKey: kProtocol)
        defaults.set(config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kBaseURL)
        defaults.set(config.model.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kModel)
        defaults.set(config.customInstructions, forKey: kCustomInstructions)
    }
}

// MARK: - CodeMode Data Models

public enum AIProposedOperation: String, Codable, Sendable {
    case create
    case delete
}

public enum AIProposedKind: String, Codable, Sendable {
    case event
    case reminder
}

public enum AIRepeatFrequency: String, Codable, CaseIterable, Sendable {
    case none
    case daily
    case weekly
    case biweekly
    case monthly
    case yearly

    public var label: String {
        switch self {
        case .none: return ""
        case .daily: return "每天"
        case .weekly: return "每周"
        case .biweekly: return "每两周"
        case .monthly: return "每月"
        case .yearly: return "每年"
        }
    }
}

public struct AIProposedItem: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var operation: AIProposedOperation
    public var kind: AIProposedKind
    public var selected: Bool
    public var targetIdentifier: String?
    public var deleteFutureOccurrences: Bool
    public var title: String
    public var startDate: Date
    public var endDate: Date
    public var isAllDay: Bool
    public var hasTime: Bool
    public var calendarID: String
    public var calendarTitle: String
    public var calendarColorRGB: [Double]
    public var location: String?
    public var urlString: String?
    public var notes: String?
    public var repeatFrequency: AIRepeatFrequency
    public var repeatEndDate: Date?
    public var alertMinutesBefore: Int?
    public var priority: Int
    public var conflictTitles: [String]

    public init(
        id: UUID = UUID(),
        operation: AIProposedOperation = .create,
        kind: AIProposedKind,
        selected: Bool = true,
        targetIdentifier: String? = nil,
        deleteFutureOccurrences: Bool = false,
        title: String,
        startDate: Date,
        endDate: Date,
        isAllDay: Bool = false,
        hasTime: Bool = true,
        calendarID: String,
        calendarTitle: String,
        calendarColorRGB: [Double] = [0.2, 0.5, 0.95],
        location: String? = nil,
        urlString: String? = nil,
        notes: String? = nil,
        repeatFrequency: AIRepeatFrequency = .none,
        repeatEndDate: Date? = nil,
        alertMinutesBefore: Int? = nil,
        priority: Int = 0,
        conflictTitles: [String] = []
    ) {
        self.id = id
        self.operation = operation
        self.kind = kind
        self.selected = selected
        self.targetIdentifier = targetIdentifier
        self.deleteFutureOccurrences = deleteFutureOccurrences
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.isAllDay = isAllDay
        self.hasTime = hasTime
        self.calendarID = calendarID
        self.calendarTitle = calendarTitle
        self.calendarColorRGB = calendarColorRGB
        self.location = location
        self.urlString = urlString
        self.notes = notes
        self.repeatFrequency = repeatFrequency
        self.repeatEndDate = repeatEndDate
        self.alertMinutesBefore = alertMinutesBefore
        self.priority = priority
        self.conflictTitles = conflictTitles
    }

    public func hasMeaningfulChanges(comparedTo other: AIProposedItem, calendar: Calendar = .current) -> Bool {
        let trim = { (s: String?) in (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        if kind != other.kind ||
           trim(title) != trim(other.title) ||
           calendarID != other.calendarID ||
           isAllDay != other.isAllDay ||
           hasTime != other.hasTime ||
           trim(location) != trim(other.location) ||
           trim(urlString) != trim(other.urlString) ||
           trim(notes) != trim(other.notes) ||
           repeatFrequency != other.repeatFrequency ||
           alertMinutesBefore != other.alertMinutesBefore ||
           priority != other.priority {
            return true
        }
        if isAllDay {
            if !calendar.isDate(startDate, inSameDayAs: other.startDate) { return true }
            if kind == .event && !calendar.isDate(endDate, inSameDayAs: other.endDate) { return true }
        } else {
            if abs(startDate.timeIntervalSince(other.startDate)) >= 30 { return true }
            if kind == .event && abs(endDate.timeIntervalSince(other.endDate)) >= 30 { return true }
        }
        if repeatFrequency != .none {
            switch (repeatEndDate, other.repeatEndDate) {
            case (nil, nil): break
            case (let d1?, let d2?):
                if !calendar.isDate(d1, inSameDayAs: d2) { return true }
            default:
                return true
            }
        }
        return false
    }
}

public struct AICalendarDescriptor: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let source: String
    public let allowsEvents: Bool
    public let allowsReminders: Bool
    public let isDefaultEvent: Bool
    public let isDefaultReminder: Bool
    public let colorRGB: [Double]

    public init(
        id: String,
        title: String,
        source: String,
        allowsEvents: Bool,
        allowsReminders: Bool,
        isDefaultEvent: Bool = false,
        isDefaultReminder: Bool = false,
        colorRGB: [Double] = [0.2, 0.5, 0.95]
    ) {
        self.id = id
        self.title = title
        self.source = source
        self.allowsEvents = allowsEvents
        self.allowsReminders = allowsReminders
        self.isDefaultEvent = isDefaultEvent
        self.isDefaultReminder = isDefaultReminder
        self.colorRGB = colorRGB
    }
}

public struct AIExistingEventSnapshot: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let start: Date
    public let end: Date
    public let isAllDay: Bool
    public let calendarID: String
    public let calendarTitle: String
    public let colorRGB: [Double]
    public let kind: AIProposedKind

    public init(
        id: String = "",
        title: String,
        start: Date,
        end: Date,
        isAllDay: Bool,
        calendarID: String = "",
        calendarTitle: String,
        colorRGB: [Double] = [0.2, 0.5, 0.95],
        kind: AIProposedKind = .event
    ) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.calendarID = calendarID
        self.calendarTitle = calendarTitle
        self.colorRGB = colorRGB
        self.kind = kind
    }
}

public struct AICodeModeHostContext: Sendable {
    public let now: Date
    public let selectedDate: Date
    public let timeZone: TimeZone
    public let calendars: [AICalendarDescriptor]
    public let existingEvents: [AIExistingEventSnapshot]
    public let currentDrafts: [AIProposedItem]
    public let sessions: [AISessionRecord]
    public let queryRangeProvider: (@Sendable (Date, Date) -> [AIExistingEventSnapshot])?

    public init(
        now: Date,
        selectedDate: Date,
        timeZone: TimeZone = .current,
        calendars: [AICalendarDescriptor],
        existingEvents: [AIExistingEventSnapshot],
        currentDrafts: [AIProposedItem] = [],
        sessions: [AISessionRecord] = [],
        queryRangeProvider: (@Sendable (Date, Date) -> [AIExistingEventSnapshot])? = nil
    ) {
        self.now = now
        self.selectedDate = selectedDate
        self.timeZone = timeZone
        self.calendars = calendars
        self.existingEvents = existingEvents
        self.currentDrafts = currentDrafts
        self.sessions = sessions
        self.queryRangeProvider = queryRangeProvider
    }
}

public struct AICodeModeResult: Equatable, Sendable {
    public let reply: String
    public let items: [AIProposedItem]
}

public typealias AIRoundExecutor = (String, AIConfig, [AIChatMessage], AICodeModeHostContext) async throws -> AICodeModeResult

public enum AICodeModeError: LocalizedError, Equatable {
    case notConfigured
    case invalidEndpoint(String)
    case scriptException(String)
    case emptyScript
    case llmError(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "请先在“设置 › AI”中填写 API URL、Model 和 API Key。"
        case .invalidEndpoint(let url):
            return "无效的 API 地址：\(url)"
        case .scriptException(let msg):
            return "AI 工具脚本执行出错：\(msg)"
        case .emptyScript:
            return "AI 未返回可执行的日程脚本。"
        case .llmError(let msg):
            return msg
        }
    }
}

// MARK: - JavaScriptCore CodeMode Sandbox Runner

public enum AICodeModeRunner {
    public static let maxProposedItems = 50

    fileprivate static func draftFields(_ items: [AIProposedItem], timeZone: TimeZone) -> [[String: Any]] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX"
        let day = DateFormatter()
        day.locale = formatter.locale
        day.calendar = formatter.calendar
        day.timeZone = timeZone
        day.dateFormat = "yyyy-MM-dd"
        return items.map { item in
            var fields: [String: Any] = [
                "operation": item.operation.rawValue,
                "kind": item.kind.rawValue,
                "targetId": item.targetIdentifier ?? "",
                "span": item.deleteFutureOccurrences ? "future" : "this",
                "selected": item.selected,
                "title": item.title,
                "start": (item.isAllDay ? day : formatter).string(from: item.startDate),
                "end": (item.isAllDay ? day : formatter).string(from: item.endDate),
                "isAllDay": item.isAllDay,
                "hasTime": item.hasTime,
                "calendarId": item.calendarID,
                "calendar": item.calendarTitle,
                "location": item.location ?? "",
                "url": item.urlString ?? "",
                "notes": item.notes ?? "",
                "repeat": item.repeatFrequency.rawValue,
                "priority": item.priority,
            ]
            if let end = item.repeatEndDate { fields["repeatEnd"] = formatter.string(from: end) }
            if let alert = item.alertMinutesBefore { fields["alertMinutes"] = alert }
            return fields
        }
    }

    public static func run(script: String, host: AICodeModeHostContext) throws -> AICodeModeResult {
        try Task.checkCancellation()
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AICodeModeError.emptyScript }

        guard let jsContext = JSContext() else {
            throw AICodeModeError.scriptException("无法创建 JavaScriptContext")
        }

        var capturedException: String?
        jsContext.exceptionHandler = { _, exception in
            capturedException = exception?.toString() ?? "Unknown JS error"
        }

        var proposed: [AIProposedItem] = []
        var assistantMessage = ""

        var calFormat = Calendar(identifier: .gregorian)
        calFormat.timeZone = host.timeZone

        let localISO = DateFormatter()
        localISO.locale = Locale(identifier: "en_US_POSIX")
        localISO.calendar = calFormat
        localISO.timeZone = host.timeZone
        localISO.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"

        let dayOnlyISO = DateFormatter()
        dayOnlyISO.locale = Locale(identifier: "en_US_POSIX")
        dayOnlyISO.calendar = calFormat
        dayOnlyISO.timeZone = host.timeZone
        dayOnlyISO.dateFormat = "yyyy-MM-dd"

        let shortTime = DateFormatter()
        shortTime.locale = Locale(identifier: "en_US_POSIX")
        shortTime.calendar = calFormat
        shortTime.timeZone = host.timeZone
        shortTime.dateFormat = "yyyy-MM-dd'T'HH:mm"

        let isoWithOffset = ISO8601DateFormatter()
        isoWithOffset.formatOptions = [.withInternetDateTime]

        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let validationISO = DateFormatter()
        validationISO.locale = localISO.locale
        validationISO.calendar = calFormat
        validationISO.timeZone = TimeZone(secondsFromGMT: 0)
        validationISO.dateFormat = localISO.dateFormat

        func parseDate(_ raw: Any?) -> (date: Date, hasExplicitTime: Bool)? {
            guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                return nil
            }
            let normalized = text.replacingOccurrences(of: " ", with: "T")
            for formatter in [dayOnlyISO, localISO, shortTime] {
                if let date = formatter.date(from: normalized),
                   date.timeIntervalSinceReferenceDate.isFinite,
                   formatter.string(from: date) == normalized {
                    return (date, formatter !== dayOnlyISO)
                }
            }
            let offsetPattern = #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})$"#
            guard normalized.range(of: offsetPattern, options: .regularExpression) != nil else { return nil }
            // ISO8601DateFormatter also normalizes invalid civil dates, so validate before parsing offsets.
            let civil = String(normalized.prefix(19))
            guard let checked = validationISO.date(from: civil), validationISO.string(from: checked) == civil,
                  let date = isoWithOffset.date(from: normalized) ?? isoWithFractional.date(from: normalized),
                  date.timeIntervalSinceReferenceDate.isFinite else { return nil }
            return (date, true)
        }

        func integer(_ raw: Any?) -> Int? {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else { return nil }
            return Int(exactly: number.doubleValue)
        }

        func validOptionalFields(_ dict: [String: Any]) -> Bool {
            if let raw = dict["repeatEnd"] ?? dict["repeatEndDate"], parseDate(raw) == nil { return false }
            if let raw = dict["alertMinutes"] {
                guard let minutes = integer(raw), minutes >= -(Int.max / 60), minutes <= Int.max / 60 else { return false }
            }
            if let raw = dict["priority"] {
                guard let priority = integer(raw), (0...9).contains(priority) else { return false }
            }
            if let raw = dict["durationMinutes"] {
                guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.isFinite, number.doubleValue > 0,
                      (number.doubleValue * 60).isFinite else { return false }
            }
            return true
        }

        func resolveEventCalendar(_ requested: String?) -> AICalendarDescriptor {
            let eventCals = host.calendars.filter { $0.allowsEvents }
            if let req = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty {
                if let exact = eventCals.first(where: { $0.id == req || $0.title.caseInsensitiveCompare(req) == .orderedSame }) {
                    return exact
                }
                if let partial = eventCals.first(where: { $0.title.localizedCaseInsensitiveContains(req) }) {
                    return partial
                }
            }
            if let def = eventCals.first(where: { $0.isDefaultEvent }) { return def }
            return eventCals.first ?? AICalendarDescriptor(id: "default-event", title: "日历", source: "Local", allowsEvents: true, allowsReminders: false)
        }

        func resolveReminderCalendar(_ requested: String?) -> AICalendarDescriptor {
            let remCals = host.calendars.filter { $0.allowsReminders }
            if let req = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty {
                if let exact = remCals.first(where: { $0.id == req || $0.title.caseInsensitiveCompare(req) == .orderedSame }) {
                    return exact
                }
                if let partial = remCals.first(where: { $0.title.localizedCaseInsensitiveContains(req) }) {
                    return partial
                }
            }
            if let def = remCals.first(where: { $0.isDefaultReminder }) { return def }
            return remCals.first ?? AICalendarDescriptor(id: "default-reminder", title: "提醒事项", source: "Local", allowsEvents: false, allowsReminders: true)
        }

        var queriedPool: [AIExistingEventSnapshot] = []

        func mergePool(_ items: [AIExistingEventSnapshot]) {
            for item in items {
                if !queriedPool.contains(where: {
                    $0.kind == item.kind && $0.start == item.start &&
                    ((!item.id.isEmpty && $0.id == item.id) ||
                     (item.id.isEmpty && $0.id.isEmpty && $0.title == item.title))
                }) {
                    queriedPool.append(item)
                }
            }
        }
        mergePool(host.existingEvents)

        func fetchAndMergePool(start: Date, end: Date) -> [AIExistingEventSnapshot] {
            guard start.timeIntervalSinceReferenceDate.isFinite,
                  end.timeIntervalSinceReferenceDate.isFinite, start < end else { return [] }
            if let provider = host.queryRangeProvider {
                let fetched = provider(start, end)
                mergePool(fetched)
                return fetched
            }
            return host.existingEvents.filter { ev in
                ev.start < end && ev.end >= start
            }
        }

        func detectConflicts(start: Date, end: Date, isAllDay: Bool) -> [String] {
            guard !isAllDay else { return [] }
            let dayStart = calFormat.startOfDay(for: start)
            let dayEnd = calFormat.date(byAdding: .day, value: 2, to: calFormat.startOfDay(for: end)) ?? end.addingTimeInterval(86400)
            let pool = fetchAndMergePool(start: dayStart, end: dayEnd)
            var conflicts: [String] = []
            for ev in pool where ev.kind == .event && !ev.isAllDay {
                if start < ev.end && end > ev.start {
                    if !conflicts.contains(ev.title) {
                        conflicts.append(ev.title)
                    }
                }
            }
            return conflicts
        }

        let getContextBlock: @convention(block) () -> NSDictionary = {
            let weekdaySymbols = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
            let wd = max(1, min(7, calFormat.component(.weekday, from: host.now)))
            return [
                "now": localISO.string(from: host.now),
                "today": dayOnlyISO.string(from: host.now),
                "selectedDate": dayOnlyISO.string(from: host.selectedDate),
                "weekday": weekdaySymbols[wd - 1],
                "timeZone": host.timeZone.identifier,
            ]
        }

        let listCalendarsBlock: @convention(block) () -> NSArray = {
            let mapped = host.calendars.map { cal -> [String: Any] in
                [
                    "id": cal.id,
                    "title": cal.title,
                    "source": cal.source,
                    "allowsEvents": cal.allowsEvents,
                    "allowsReminders": cal.allowsReminders,
                    "isDefaultEvent": cal.isDefaultEvent,
                    "isDefaultReminder": cal.isDefaultReminder,
                ]
            }
            return mapped as NSArray
        }

        let queryEventsBlock: @convention(block) (JSValue?, JSValue?) -> NSArray = { startVal, endVal in
            let startText = startVal?.isUndefined == false ? startVal?.toString() : nil
            let endText = endVal?.isUndefined == false ? endVal?.toString() : nil
            if let startText, parseDate(startText) == nil { return [] }
            if let endText, parseDate(endText) == nil { return [] }
            let startDate = parseDate(startText)?.date ?? calFormat.startOfDay(for: host.now)
            let endDate = parseDate(endText)?.date ?? calFormat.date(byAdding: .day, value: 14, to: startDate)!
            let matches = fetchAndMergePool(start: startDate, end: endDate).map { ev -> [String: Any] in
                [
                    "id": ev.id,
                    "title": ev.title,
                    "start": ev.isAllDay ? dayOnlyISO.string(from: ev.start) : isoWithFractional.string(from: ev.start),
                    "end": ev.isAllDay ? dayOnlyISO.string(from: ev.end) : isoWithFractional.string(from: ev.end),
                    "isAllDay": ev.isAllDay,
                    "calendarId": ev.calendarID,
                    "calendar": ev.calendarTitle,
                    "kind": ev.kind.rawValue,
                ]
            }
            return matches as NSArray
        }

        let getDraftsBlock: @convention(block) () -> NSArray = {
            Self.draftFields(host.currentDrafts, timeZone: host.timeZone) as NSArray
        }

        let proposeEventBlock: @convention(block) (JSValue?) -> Bool = { rawVal in
            guard proposed.count < Self.maxProposedItems,
                  let dict = rawVal?.toDictionary() as? [String: Any] else {
                return false
            }
            let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty, validOptionalFields(dict) else { return false }

            guard let parsedStart = parseDate(dict["start"] ?? dict["startDate"]) else {
                return false
            }
            let explicitAllDay = (dict["isAllDay"] as? Bool) ?? (dict["allDay"] as? Bool)
            let isAllDay = explicitAllDay ?? (!parsedStart.hasExplicitTime)
            let startDate = isAllDay ? calFormat.startOfDay(for: parsedStart.date) : parsedStart.date

            let rawEnd = dict["end"] ?? dict["endDate"]
            if let rawEnd, parseDate(rawEnd) == nil { return false }
            let endDate: Date
            if let parsedEnd = parseDate(rawEnd) {
                let candidate = isAllDay ? calFormat.startOfDay(for: parsedEnd.date) : parsedEnd.date
                guard candidate >= startDate else { return false }
                endDate = candidate
            } else if let durationMinutes = (dict["durationMinutes"] as? NSNumber)?.doubleValue {
                endDate = isAllDay ? startDate : startDate.addingTimeInterval(durationMinutes * 60)
            } else {
                endDate = isAllDay ? startDate : startDate.addingTimeInterval(3600)
            }
            guard startDate.timeIntervalSinceReferenceDate.isFinite, endDate.timeIntervalSinceReferenceDate.isFinite else { return false }

            let calDesc = resolveEventCalendar((dict["calendarId"] as? String) ?? (dict["calendar"] as? String))
            let location = (dict["location"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let urlString = (dict["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = (dict["notes"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let repeatRaw = ((dict["repeat"] as? String) ?? "none").lowercased()
            let repeatFreq = AIRepeatFrequency(rawValue: repeatRaw) ?? .none
            let repeatEnd = parseDate(dict["repeatEnd"] ?? dict["repeatEndDate"])?.date
            let alertMinutes = (dict["alertMinutes"] as? NSNumber)?.intValue

            let item = AIProposedItem(
                operation: .create,
                kind: .event,
                selected: (dict["selected"] as? Bool) ?? true,
                title: title,
                startDate: startDate,
                endDate: endDate,
                isAllDay: isAllDay,
                hasTime: !isAllDay,
                calendarID: calDesc.id,
                calendarTitle: calDesc.title,
                calendarColorRGB: calDesc.colorRGB,
                location: (location?.isEmpty == false) ? location : nil,
                urlString: (urlString?.isEmpty == false) ? urlString : nil,
                notes: (notes?.isEmpty == false) ? notes : nil,
                repeatFrequency: repeatFreq,
                repeatEndDate: repeatEnd,
                alertMinutesBefore: alertMinutes,
                priority: 0,
                conflictTitles: detectConflicts(start: startDate, end: endDate, isAllDay: isAllDay)
            )
            proposed.append(item)
            return true
        }

        let proposeReminderBlock: @convention(block) (JSValue?) -> Bool = { rawVal in
            guard proposed.count < Self.maxProposedItems,
                  let dict = rawVal?.toDictionary() as? [String: Any] else {
                return false
            }
            let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty, validOptionalFields(dict) else { return false }

            let rawDue = dict["due"] ?? dict["dueDate"] ?? dict["start"]
            let parsedDue = parseDate(rawDue)
            if rawDue != nil && parsedDue == nil { return false }
            let explicitHasTime = dict["hasTime"] as? Bool
            let hasTime = explicitHasTime ?? (parsedDue?.hasExplicitTime ?? false)
            let baseDue = parsedDue?.date ?? calFormat.startOfDay(for: host.selectedDate)
            let dueDate = hasTime ? baseDue : calFormat.startOfDay(for: baseDue)

            guard dueDate.timeIntervalSinceReferenceDate.isFinite else { return false }
            let calDesc = resolveReminderCalendar((dict["listId"] as? String) ?? (dict["calendarId"] as? String) ?? (dict["list"] as? String) ?? (dict["calendar"] as? String))
            let urlString = (dict["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = (dict["notes"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let repeatRaw = ((dict["repeat"] as? String) ?? "none").lowercased()
            let repeatFreq = AIRepeatFrequency(rawValue: repeatRaw) ?? .none
            let repeatEnd = parseDate(dict["repeatEnd"] ?? dict["repeatEndDate"])?.date
            let alertMinutes = (dict["alertMinutes"] as? NSNumber)?.intValue
            let priority = (dict["priority"] as? NSNumber)?.intValue ?? 0

            let item = AIProposedItem(
                operation: .create,
                kind: .reminder,
                selected: (dict["selected"] as? Bool) ?? true,
                title: title,
                startDate: dueDate,
                endDate: dueDate,
                isAllDay: !hasTime,
                hasTime: hasTime,
                calendarID: calDesc.id,
                calendarTitle: calDesc.title,
                calendarColorRGB: calDesc.colorRGB,
                location: nil,
                urlString: (urlString?.isEmpty == false) ? urlString : nil,
                notes: (notes?.isEmpty == false) ? notes : nil,
                repeatFrequency: repeatFreq,
                repeatEndDate: repeatEnd,
                alertMinutesBefore: alertMinutes,
                priority: priority,
                conflictTitles: []
            )
            proposed.append(item)
            return true
        }

        let proposeDeleteBlock: @convention(block) (JSValue?) -> Bool = { rawVal in
            guard proposed.count < Self.maxProposedItems,
                  let dict = rawVal?.toDictionary() as? [String: Any] else {
                return false
            }
            let rawIDValue = dict["id"] ?? dict["targetId"] ?? dict["targetIdentifier"]
            if let rawIDValue, !(rawIDValue is String) { return false }
            let rawID = (rawIDValue as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawTitle = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawStart = dict["start"] ?? dict["startDate"] ?? dict["due"]
            let parsedStart = parseDate(rawStart)
            if rawStart != nil && parsedStart == nil { return false }
            let spanStr = ((dict["span"] as? String) ?? "this").lowercased()
            let deleteFuture = spanStr == "future" || spanStr == "all"

            let rawKind = ((dict["kind"] as? String) ?? "").lowercased()
            let wantKind = AIProposedKind(rawValue: rawKind)
            if !rawKind.isEmpty && rawKind != "delete" && wantKind == nil { return false }
            let calendarID = dict["calendarId"] as? String

            if let targetDate = parsedStart?.date {
                let dayStart = calFormat.startOfDay(for: targetDate)
                let dayEnd = calFormat.date(byAdding: .day, value: 2, to: dayStart) ?? dayStart.addingTimeInterval(86400)
                _ = fetchAndMergePool(start: dayStart, end: dayEnd)
            }
            let candidates = queriedPool.filter { item in
                guard wantKind == nil || item.kind == wantKind,
                      calendarID == nil || item.calendarID == calendarID else { return false }
                if let parsedStart {
                    let matchesDate = parsedStart.hasExplicitTime
                        ? item.start == parsedStart.date
                        : calFormat.isDate(item.start, inSameDayAs: parsedStart.date)
                    guard matchesDate else { return false }
                }
                if let rawID, !rawID.isEmpty { return item.id == rawID }
                guard let rawTitle, !rawTitle.isEmpty else { return false }
                return item.title.caseInsensitiveCompare(rawTitle) == .orderedSame || item.title.localizedCaseInsensitiveContains(rawTitle)
            }
            guard candidates.count == 1, let target = candidates.first else { return false }

            let item = AIProposedItem(
                operation: .delete,
                kind: target.kind,
                selected: (dict["selected"] as? Bool) ?? true,
                targetIdentifier: target.id,
                deleteFutureOccurrences: deleteFuture,
                title: target.title,
                startDate: target.start,
                endDate: target.end,
                isAllDay: target.isAllDay,
                hasTime: !target.isAllDay,
                calendarID: target.calendarID,
                calendarTitle: target.calendarTitle,
                calendarColorRGB: target.colorRGB
            )
            proposed.append(item)
            return true
        }

        let setReplyBlock: @convention(block) (JSValue?) -> Void = { val in
            if let text = val?.toString(), text != "undefined", text != "null" {
                assistantMessage = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        let listSessionsBlock: @convention(block) () -> NSArray = {
            let nonEmpty = host.sessions.filter { !$0.history.isEmpty || !$0.bubbles.isEmpty }
            let mapped = nonEmpty.map { session -> [String: Any] in
                let lastMsg = session.history.last?.content ?? session.bubbles.last?.text ?? ""
                return [
                    "id": session.id,
                    "title": session.title,
                    "updatedAt": localISO.string(from: session.updatedAt),
                    "messageCount": session.history.count,
                    "preview": String(lastMsg.prefix(120)),
                ]
            }
            return mapped as NSArray
        }

        let readSessionBlock: @convention(block) (JSValue?) -> Any = { rawVal in
            let nonEmpty = host.sessions.filter { !$0.history.isEmpty || !$0.bubbles.isEmpty }
            let query = (rawVal?.toString() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let matched: AISessionRecord?
            if query.isEmpty || query == "undefined" || query == "null" {
                matched = nonEmpty.first
            } else {
                matched = nonEmpty.first(where: { $0.id == query })
                    ?? nonEmpty.first(where: { $0.title.localizedCaseInsensitiveContains(query) })
            }
            guard let s = matched else { return NSNull() }
            let messages = s.history.map { m -> [String: String] in
                ["role": m.role.rawValue, "content": m.content]
            }
            return [
                "id": s.id,
                "title": s.title,
                "updatedAt": localISO.string(from: s.updatedAt),
                "messages": messages,
            ] as NSDictionary
        }

        jsContext.setObject(getContextBlock, forKeyedSubscript: "__itsycalGetContext" as NSString)
        jsContext.setObject(listCalendarsBlock, forKeyedSubscript: "__itsycalListCalendars" as NSString)
        jsContext.setObject(queryEventsBlock, forKeyedSubscript: "__itsycalQueryEvents" as NSString)
        jsContext.setObject(getDraftsBlock, forKeyedSubscript: "__itsycalGetDrafts" as NSString)
        jsContext.setObject(listSessionsBlock, forKeyedSubscript: "__itsycalListSessions" as NSString)
        jsContext.setObject(readSessionBlock, forKeyedSubscript: "__itsycalReadSession" as NSString)
        jsContext.setObject(proposeEventBlock, forKeyedSubscript: "__itsycalProposeEvent" as NSString)
        jsContext.setObject(proposeReminderBlock, forKeyedSubscript: "__itsycalProposeReminder" as NSString)
        jsContext.setObject(proposeDeleteBlock, forKeyedSubscript: "__itsycalProposeDelete" as NSString)
        jsContext.setObject(setReplyBlock, forKeyedSubscript: "__itsycalSetReply" as NSString)

        let prelude = """
        const calendar = {
            getContext: () => __itsycalGetContext(),
            listCalendars: () => __itsycalListCalendars(),
            queryEvents: (start, end) => __itsycalQueryEvents(start, end),
            getDrafts: () => __itsycalGetDrafts(),
            listSessions: () => __itsycalListSessions(),
            readSession: (id) => __itsycalReadSession(id),
            proposeEvent: (item) => __itsycalProposeEvent(item),
            proposeReminder: (item) => __itsycalProposeReminder(item),
            proposeDelete: (item) => __itsycalProposeDelete(item),
            proposeBatch: (items) => {
                if (!Array.isArray(items)) return 0;
                let count = 0;
                for (const it of items) {
                    if (it && (it.operation === 'delete' || it.kind === 'delete')) {
                        if (__itsycalProposeDelete(it)) count++;
                    } else if (it && it.kind === 'reminder') {
                        if (__itsycalProposeReminder(it)) count++;
                    } else if (it) {
                        if (__itsycalProposeEvent(it)) count++;
                    }
                }
                return count;
            },
            reply: (msg) => __itsycalSetReply(msg)
        };
        """
        try Task.checkCancellation()
        jsContext.evaluateScript(prelude)
        try Task.checkCancellation()
        let evalResult = jsContext.evaluateScript(trimmed)
        try Task.checkCancellation()

        if let err = capturedException {
            throw AICodeModeError.scriptException(err)
        }

        if assistantMessage.isEmpty,
           let str = evalResult?.toString(),
           str != "undefined", str != "null", str != "true", str != "false",
           !str.hasPrefix("[object ") {
            assistantMessage = str.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if assistantMessage.isEmpty {
            if proposed.isEmpty {
                assistantMessage = "未生成待办变更，请补充具体时间或事件内容。"
            } else {
                let createEventCount = proposed.filter { $0.operation == .create && $0.kind == .event }.count
                let createRemCount = proposed.filter { $0.operation == .create && $0.kind == .reminder }.count
                let deleteCount = proposed.filter { $0.operation == .delete }.count
                var parts: [String] = []
                if createEventCount > 0 { parts.append("新增 \(createEventCount) 个日程") }
                if createRemCount > 0 { parts.append("新增 \(createRemCount) 个提醒事项") }
                if deleteCount > 0 { parts.append("删除 \(deleteCount) 项") }
                assistantMessage = "已为您准备 " + parts.joined(separator: "、") + "，请确认或继续微调："
            }
        }

        return AICodeModeResult(reply: assistantMessage, items: proposed)
    }
}

// MARK: - Multi-Protocol LLM Client

public struct AIChatMessage: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable {
        case user
        case assistant
    }
    public let role: Role
    public let content: String

    public init(role: Role, content: String) {
        self.role = role
        self.content = content
    }
}

public struct AISessionSnapshot: Codable, Equatable, Sendable {
    public struct BubbleRecord: Codable, Equatable, Sendable {
        public let isUser: Bool
        public let text: String
        public let isError: Bool

        public init(isUser: Bool, text: String, isError: Bool) {
            self.isUser = isUser
            self.text = text
            self.isError = isError
        }
    }

    public var history: [AIChatMessage]
    public var bubbles: [BubbleRecord]
    public var drafts: [AIProposedItem]

    public init(history: [AIChatMessage] = [], bubbles: [BubbleRecord] = [], drafts: [AIProposedItem] = []) {
        self.history = history
        self.bubbles = bubbles
        self.drafts = drafts
    }
}

public struct AISessionRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var updatedAt: Date
    public var history: [AIChatMessage]
    public var bubbles: [AISessionSnapshot.BubbleRecord]
    public var drafts: [AIProposedItem]

    public init(
        id: String = UUID().uuidString,
        title: String = "新对话",
        updatedAt: Date = Date(),
        history: [AIChatMessage] = [],
        bubbles: [AISessionSnapshot.BubbleRecord] = [],
        drafts: [AIProposedItem] = []
    ) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.history = history
        self.bubbles = bubbles
        self.drafts = drafts
    }

    public static func derivedTitle(from bubbles: [AISessionSnapshot.BubbleRecord], history: [AIChatMessage]) -> String {
        let firstUser = bubbles.first(where: \.isUser)?.text ?? history.first(where: { $0.role == .user })?.content ?? ""
        let cleaned = firstUser.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        guard !cleaned.isEmpty else { return "新对话" }
        return cleaned.count > 22 ? String(cleaned.prefix(22)) + "…" : cleaned
    }
}

public struct AISessionArchive: Codable, Equatable, Sendable {
    public var activeSessionID: String
    public var sessions: [AISessionRecord]

    public init(activeSessionID: String = "", sessions: [AISessionRecord] = []) {
        self.activeSessionID = activeSessionID
        self.sessions = sessions
    }
}

public enum AISessionStoreError: LocalizedError, Equatable {
    case sessionNotFound(String)
    case storageUnavailable

    public var errorDescription: String? {
        switch self {
        case .sessionNotFound:
            return "对话已被清理或移除，请新建或重新选择对话。"
        case .storageUnavailable:
            return "无法访问 AI 会话存储位置。"
        }
    }
}

public enum AISessionStore {
    public static let maxSessions = 20
    public static let maxMessagesPerSession = 60
    nonisolated(unsafe) public static var overrideFileURL: URL?

    public static func sessionFileURL() -> URL? {
        if let overrideFileURL { return overrideFileURL }
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let bundleID = Bundle.main.bundleIdentifier ?? "com.wutongyuonce.Itsycal"
        let dir = appSupport.appendingPathComponent(bundleID, isDirectory: true)
        return dir.appendingPathComponent("ai-session.json", isDirectory: false)
    }

    private static func normalized(_ archive: AISessionArchive) -> AISessionArchive {
        var result = archive
        result.sessions = Array(result.sessions.prefix(maxSessions))
        for idx in result.sessions.indices {
            result.sessions[idx].history = Array(result.sessions[idx].history.suffix(maxMessagesPerSession))
            result.sessions[idx].bubbles = Array(result.sessions[idx].bubbles.suffix(maxMessagesPerSession))
        }
        if !result.sessions.contains(where: { $0.id == result.activeSessionID }) {
            result.activeSessionID = result.sessions.first?.id ?? ""
        }
        return result
    }

    public static func loadArchive() -> AISessionArchive {
        guard let url = sessionFileURL() else { return AISessionArchive() }
        do {
            let data = try Data(contentsOf: url)
            if let archive = try? JSONDecoder().decode(AISessionArchive.self, from: data) {
                return normalized(archive)
            }
            // A stable ID lets explicit saves migrate the legacy file on the next user activity.
            let legacy = try JSONDecoder().decode(AISessionSnapshot.self, from: data)
            let rec = AISessionRecord(
                id: "legacy",
                title: AISessionRecord.derivedTitle(from: legacy.bubbles, history: legacy.history),
                history: legacy.history,
                bubbles: legacy.bubbles,
                drafts: legacy.drafts
            )
            return normalized(AISessionArchive(activeSessionID: rec.id, sessions: [rec]))
        } catch {
            // Missing, unreadable, or corrupt caches are deliberately treated as empty.
            return AISessionArchive()
        }
    }

    public static func saveArchive(_ archive: AISessionArchive) throws {
        guard let url = sessionFileURL() else { throw AISessionStoreError.storageUnavailable }
        let data = try JSONEncoder().encode(normalized(archive))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    public static func load() -> AISessionSnapshot {
        let archive = loadArchive()
        guard let rec = archive.sessions.first(where: { $0.id == archive.activeSessionID }) ?? archive.sessions.first else {
            return AISessionSnapshot()
        }
        return AISessionSnapshot(history: rec.history, bubbles: rec.bubbles, drafts: rec.drafts)
    }

    public static func save(_ snapshot: AISessionSnapshot, sessionID: String? = nil) throws {
        var archive = loadArchive()
        let targetID: String
        if let sessionID {
            guard archive.sessions.contains(where: { $0.id == sessionID }) else {
                throw AISessionStoreError.sessionNotFound(sessionID)
            }
            targetID = sessionID
        } else if archive.sessions.contains(where: { $0.id == archive.activeSessionID }) {
            targetID = archive.activeSessionID
        } else {
            let fresh = AISessionRecord()
            archive.sessions.insert(fresh, at: 0)
            archive.activeSessionID = fresh.id
            targetID = fresh.id
        }
        guard let idx = archive.sessions.firstIndex(where: { $0.id == targetID }) else {
            throw AISessionStoreError.sessionNotFound(targetID)
        }
        archive.sessions[idx].title = AISessionRecord.derivedTitle(from: snapshot.bubbles, history: snapshot.history)
        archive.sessions[idx].updatedAt = Date()
        archive.sessions[idx].history = snapshot.history
        archive.sessions[idx].bubbles = snapshot.bubbles
        archive.sessions[idx].drafts = snapshot.drafts
        try saveArchive(archive)
    }

    public static func executionSummary(for items: [AIProposedItem]) -> String {
        let titles = items.prefix(3).map { "「\($0.title)」" }.joined(separator: "、")
        let suffix = items.count > 3 ? " 等 \(items.count) 项" : "（共 \(items.count) 项）"
        return "✅ 已确认执行：\(titles)\(suffix)"
    }

    @discardableResult
    public static func startNewSession() throws -> AISessionArchive {
        var archive = loadArchive()
        if let current = archive.sessions.first(where: { $0.id == archive.activeSessionID }),
           current.history.isEmpty && current.bubbles.isEmpty && current.drafts.isEmpty {
            return archive
        }
        let fresh = AISessionRecord()
        archive.sessions.insert(fresh, at: 0)
        archive.activeSessionID = fresh.id
        archive = normalized(archive)
        try saveArchive(archive)
        return archive
    }

    @discardableResult
    public static func switchSession(to id: String) throws -> AISessionArchive {
        var archive = loadArchive()
        guard archive.sessions.contains(where: { $0.id == id }) else {
            throw AISessionStoreError.sessionNotFound(id)
        }
        archive.activeSessionID = id
        try saveArchive(archive)
        return archive
    }

    public static func clearCache(urlCache: URLCache = .shared) throws {
        guard let url = sessionFileURL() else { throw AISessionStoreError.storageUnavailable }
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            // Clearing an already absent archive is successful and never creates one.
        }
        urlCache.removeAllCachedResponses()
        NotificationCenter.default.post(name: Notification.Name("ItsycalAICacheDidClear"), object: nil)
    }

    public static func cacheSizeDescription() -> String {
        guard let url = sessionFileURL(),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? NSNumber,
              fileSize.int64Value > 0 else {
            return "0 KB"
        }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: fileSize.int64Value)
    }
}

public enum AILLMClient {
    public static func systemPrompt(host: AICodeModeHostContext, customInstructions: String) -> String {
        var calFormat = Calendar(identifier: .gregorian)
        calFormat.timeZone = host.timeZone

        let localISO = DateFormatter()
        localISO.locale = Locale(identifier: "en_US_POSIX")
        localISO.calendar = calFormat
        localISO.timeZone = host.timeZone
        localISO.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"

        let dayOnly = DateFormatter()
        dayOnly.locale = Locale(identifier: "en_US_POSIX")
        dayOnly.calendar = calFormat
        dayOnly.timeZone = host.timeZone
        dayOnly.dateFormat = "yyyy-MM-dd"

        let weekdaySymbols = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        let wd = max(1, min(7, calFormat.component(.weekday, from: host.now)))

        let calLines = host.calendars.map { c in
            var tags: [String] = []
            if c.allowsEvents { tags.append("event") }
            if c.allowsReminders { tags.append("reminder") }
            if c.isDefaultEvent { tags.append("defaultEvent") }
            if c.isDefaultReminder { tags.append("defaultReminder") }
            return "- \(c.title) (id: \(c.id), types: \(tags.joined(separator: ",")))"
        }.joined(separator: "\n")

        var draftsSection = ""
        if !host.currentDrafts.isEmpty {
            let draftFields = AICodeModeRunner.draftFields(host.currentDrafts, timeZone: host.timeZone)
            // The shared projection contains only JSON strings, integers, and booleans.
            let draftJSON = String(decoding: try! JSONSerialization.data(withJSONObject: draftFields, options: [.sortedKeys]), as: UTF8.self)
            draftsSection = """

            Current pending drafts (when the user asks to modify/adjust/delete items, output a complete updated draft list using calendar.proposeEvent / calendar.proposeReminder / calendar.proposeDelete):
            \(draftJSON)
            """
        }

        let extra = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraSection = extra.isEmpty ? "" : "\nUser custom preferences:\n\(extra)\n"

        return """
        You are Itsycal's calendar & reminders CodeMode assistant.
        Respond with a single ```javascript code block that uses the built-in `calendar` sandbox object to propose creating or deleting events and reminders.

        Context:
        - Current local time: \(localISO.string(from: host.now)) (\(weekdaySymbols[wd - 1]), TimeZone: \(host.timeZone.identifier))
        - Selected calendar date in UI: \(dayOnly.string(from: host.selectedDate))
        - Available calendars & reminder lists:
        \(calLines.isEmpty ? "(default system calendar)" : calLines)\(draftsSection)\(extraSection)

        Available synchronous JS APIs on `calendar`:
        - `calendar.getContext()` -> `{ now, today, selectedDate, weekday, timeZone }`
        - `calendar.listCalendars()` -> `Array<{ id, title, source, allowsEvents, allowsReminders, isDefaultEvent, isDefaultReminder }>`
        - `calendar.queryEvents(startISO, endISO)` -> `Array<{ id, title, start, end, isAllDay, calendar, kind }>`
        - `calendar.getDrafts()` -> current staged drafts array
        - `calendar.listSessions()` -> `Array<{ id, title, updatedAt, messageCount, preview }>` (past & current AI sessions stored in cache)
        - `calendar.readSession(sessionIdOrTitle)` -> `{ id, title, updatedAt, messages: Array<{ role, content }> } | null` (inspect what the user asked or executed in an earlier session)
        - `calendar.proposeEvent({ title, start, end, durationMinutes, isAllDay, calendarId, calendar, location, url, notes, repeat, repeatEnd, alertMinutes, selected })`
          - `start` / `end`: local ISO string `"YYYY-MM-DDTHH:mm:ss"` (or `"YYYY-MM-DD"` for all-day).
          - `repeat`: `"none" | "daily" | "weekly" | "biweekly" | "monthly" | "yearly"`.
        - `calendar.proposeReminder({ title, due, hasTime, calendarId, list, url, notes, repeat, repeatEnd, alertMinutes, priority, selected })`
          - `due`: `"YYYY-MM-DDTHH:mm:ss"` when `hasTime: true`, or `"YYYY-MM-DD"` when `hasTime: false`.
        - `calendar.proposeDelete({ id, targetId, kind, title, start, calendarId, span, selected })`
          - Propose deleting an existing event or reminder (call `calendar.queryEvents(startISO, endISO)` to inspect items, or pass `id` or `title` + `start`). `span` can be `"this"` (default) or `"future"`.
        - `calendar.reply("short summary in user's language")`

        Rules:
        1. Output ONLY valid JavaScript inside a ```javascript ... ``` block. Do not use external imports or async/await.
        2. Use loops or date arithmetic in JS when the user asks for multiple or batch events.
        3. Use `calendar.proposeReminder` for reminders/todos (提醒/待办), `calendar.proposeEvent` for calendar events (日程/会议/安排), and `calendar.proposeDelete` when the user asks to delete existing events or reminders.
        4. Always call `calendar.reply(...)` with a concise, friendly confirmation message in the user's language.
        5. Preserve every unchanged draft field, including calendarId, selected, repeatEnd, alertMinutes, priority, targetId and span. Never reselect a deselected draft unless the user asks.
        """
    }

    public static func buildRequest(
        config: AIConfig,
        systemPrompt: String,
        messages: [AIChatMessage]
    ) throws -> URLRequest {
        guard config.isConfigured else { throw AICodeModeError.notConfigured }
        let base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let baseComponents = URLComponents(string: base),
              let scheme = baseComponents.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = baseComponents.host, !host.isEmpty else {
            throw AICodeModeError.invalidEndpoint(config.baseURL)
        }
        let basePath = baseComponents.path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        func endpoint(appending suffix: String) throws -> URL {
            var components = baseComponents
            components.path = basePath.hasSuffix(suffix) ? basePath : basePath + suffix
            if config.protocolKind == .gemini {
                var query = components.queryItems ?? []
                if !query.contains(where: { $0.name == "key" }) {
                    query.append(URLQueryItem(name: "key", value: config.apiKey))
                }
                components.queryItems = query
            }
            guard let url = components.url else { throw AICodeModeError.invalidEndpoint(config.baseURL) }
            return url
        }

        switch config.protocolKind {
        case .openAICompatible:
            let url = try endpoint(appending: "/chat/completions")
            var req = URLRequest(url: url, timeoutInterval: 45)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")

            var payloadMessages: [[String: String]] = [["role": "system", "content": systemPrompt]]
            for m in messages {
                payloadMessages.append(["role": m.role.rawValue, "content": m.content])
            }
            let body: [String: Any] = [
                "model": config.model,
                "messages": payloadMessages,
                "temperature": 0.1,
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            return req

        case .anthropic:
            let url = try endpoint(appending: "/messages")
            var req = URLRequest(url: url, timeoutInterval: 45)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(config.apiKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

            let payloadMessages = messages.map { ["role": $0.role.rawValue, "content": $0.content] }
            let body: [String: Any] = [
                "model": config.model,
                "max_tokens": 2048,
                "system": systemPrompt,
                "messages": payloadMessages,
                "temperature": 0.1,
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            return req

        case .gemini:
            let suffix: String
            if basePath.hasSuffix(":generateContent") {
                suffix = ""
            } else if basePath.hasSuffix("/models") {
                suffix = "/\(config.model):generateContent"
            } else {
                suffix = "/models/\(config.model):generateContent"
            }
            let url = try endpoint(appending: suffix)
            var req = URLRequest(url: url, timeoutInterval: 45)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let contents = messages.map { m -> [String: Any] in
                [
                    "role": m.role == .assistant ? "model" : "user",
                    "parts": [["text": m.content]],
                ]
            }
            let body: [String: Any] = [
                "systemInstruction": ["parts": [["text": systemPrompt]]],
                "contents": contents,
                "generationConfig": ["temperature": 0.1],
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            return req
        }
    }

    public static func parseResponse(data: Data, protocolKind: AIProtocolKind) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let raw = String(data: data, encoding: .utf8) ?? "Invalid JSON"
            throw AICodeModeError.llmError("无法解析接口响应：\(raw.prefix(200))")
        }
        if let errDict = json["error"] as? [String: Any],
           let msg = errDict["message"] as? String {
            throw AICodeModeError.llmError("接口返回错误：\(msg)")
        }

        switch protocolKind {
        case .openAICompatible:
            if let choices = json["choices"] as? [[String: Any]],
               let first = choices.first,
               let message = first["message"] as? [String: Any],
               let content = message["content"] as? String {
                return content
            }
        case .anthropic:
            if let contentArr = json["content"] as? [[String: Any]] {
                let texts = contentArr.compactMap { $0["text"] as? String }
                if !texts.isEmpty { return texts.joined(separator: "\n") }
            }
        case .gemini:
            if let candidates = json["candidates"] as? [[String: Any]],
               let first = candidates.first,
               let content = first["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
                let texts = parts.compactMap { $0["text"] as? String }
                if !texts.isEmpty { return texts.joined(separator: "\n") }
            }
        }
        throw AICodeModeError.llmError("接口未返回有效文本内容。")
    }

    public static func extractJSCode(from responseText: String) -> String {
        let pattern = "```(?:javascript|js)?\\s*\\n([\\s\\S]*?)```"
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let nsRange = NSRange(responseText.startIndex..<responseText.endIndex, in: responseText)
            if let match = regex.firstMatch(in: responseText, options: [], range: nsRange),
               let codeRange = Range(match.range(at: 1), in: responseText) {
                return String(responseText[codeRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return responseText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func executeCodeModeRound(
        userText: String,
        config: AIConfig,
        history: [AIChatMessage],
        hostContext: AICodeModeHostContext
    ) async throws -> AICodeModeResult {
        try Task.checkCancellation()
        let sysPrompt = systemPrompt(host: hostContext, customInstructions: config.customInstructions)
        var msgs = history
        msgs.append(AIChatMessage(role: .user, content: userText))

        let firstRaw = try await sendRequest(config: config, systemPrompt: sysPrompt, messages: msgs)
        try Task.checkCancellation()
        let firstScript = extractJSCode(from: firstRaw)

        do {
            return try AICodeModeRunner.run(script: firstScript, host: hostContext)
        } catch let firstErr as AICodeModeError {
            if case .scriptException(let jsError) = firstErr {
                try Task.checkCancellation()
                var retryMsgs = msgs
                retryMsgs.append(AIChatMessage(role: .assistant, content: firstRaw))
                retryMsgs.append(AIChatMessage(
                    role: .user,
                    content: "Your JavaScript threw a runtime error: \(jsError). Please fix the script and output ONLY the corrected ```javascript block."
                ))
                try Task.checkCancellation()
                let retryRaw = try await sendRequest(config: config, systemPrompt: sysPrompt, messages: retryMsgs)
                try Task.checkCancellation()
                let retryScript = extractJSCode(from: retryRaw)
                return try AICodeModeRunner.run(script: retryScript, host: hostContext)
            }
            throw firstErr
        }
    }

    public static func sendRequest(
        config: AIConfig,
        systemPrompt: String,
        messages: [AIChatMessage]
    ) async throws -> String {
        try Task.checkCancellation()
        let request = try buildRequest(config: config, systemPrompt: systemPrompt, messages: messages)
        try Task.checkCancellation()
        let (data, response) = try await URLSession.shared.data(for: request)
        try Task.checkCancellation()
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            _ = try parseResponse(data: data, protocolKind: config.protocolKind)
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            throw AICodeModeError.llmError("HTTP \(http.statusCode): \(bodyText.prefix(240))")
        }
        return try parseResponse(data: data, protocolKind: config.protocolKind)
    }
}
