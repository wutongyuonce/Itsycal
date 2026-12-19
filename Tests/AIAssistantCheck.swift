import Foundation
import Security

private final class OfflineAIProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var scripts: [String] = []
    nonisolated(unsafe) private static var requests = 0
    nonisolated(unsafe) private static var onStart: (() -> Void)?

    static func configure(_ scripts: [String], onStart: (() -> Void)? = nil) {
        lock.lock()
        defer { lock.unlock() }
        self.scripts = scripts
        self.onStart = onStart
        requests = 0
    }

    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.requests += 1
        let script = Self.scripts.isEmpty ? nil : Self.scripts.removeFirst()
        let onStart = Self.onStart
        Self.onStart = nil
        Self.lock.unlock()
        if let onStart {
            onStart() // Hold the response until the awaiting task is explicitly cancelled.
            return
        }
        guard request.url?.host == "ai-check.invalid", let script else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let data = try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": script]]]])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class MemoryKeychainStore: AIKeychainStoring {
    var storage: [String: String] = [:]
    func readKey(account: String) -> String { storage[account] ?? "" }
    func writeKey(_ value: String, account: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { storage.removeValue(forKey: account) }
        else { storage[account] = trimmed }
    }
}

@main
enum AIAssistantCheck {
    static func main() async throws {
        try checkConfigStoreAndProtocolSwitch()
        try checkKeychainFailures()
        try checkMultiProtocolRequestsAndParsing()
        try checkQueryEndpoints()
        try checkCodeModeSandboxAndConflicts()
        try checkSessionIsolationAndFailures()
        try checkProposalBoundaries()
        try await checkEngineCancellationAndRetry()
        try await checkViewModelSessionRace()
        print("AIAssistant checks passed: config/Keychain errors, protocol URLs, sandbox boundaries, draft round trips, session isolation/caps, cancellation, retry and ViewModel session race")
    }

    @discardableResult
    static func expectError(_ operation: () throws -> Void) -> Error {
        do { try operation() }
        catch { return error }
        fatalError("Expected the operation to fail")
    }

    static func checkConfigStoreAndProtocolSwitch() throws {
        let suiteName = "com.wutongyuonce.Itsycal.AICheck.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = MemoryKeychainStore()
        let store = AIConfigStore(defaults: defaults, keychain: keychain)

        var cfg = store.load()
        assert(cfg.protocolKind == .openAICompatible)
        assert(cfg.baseURL == "https://api.openai.com/v1")
        assert(cfg.model == "gpt-4o-mini")
        assert(!cfg.isConfigured)

        // Switching protocol while using default URL/model updates to the new protocol's defaults.
        cfg.switchProtocol(to: .anthropic)
        assert(cfg.baseURL == "https://api.anthropic.com/v1")
        assert(cfg.model == "claude-3-5-sonnet-latest")

        // Custom URL is preserved across protocol switches.
        cfg.baseURL = "https://my-proxy.example.com/v1"
        cfg.switchProtocol(to: .gemini)
        assert(cfg.baseURL == "https://my-proxy.example.com/v1")
        assert(cfg.model == "gemini-2.0-flash")

        cfg.apiKey = "sk-test-secret-123"
        cfg.customInstructions = "Default 45m meetings"
        try store.save(cfg)

        // API key is stored in keychain only, never in UserDefaults.
        assert(keychain.readKey(account: "default") == "sk-test-secret-123")
        assert(defaults.string(forKey: "AIAPIKey") == nil)

        let loaded = store.load()
        assert(loaded == cfg && loaded.isConfigured)
    }

    static func checkMultiProtocolRequestsAndParsing() throws {
        let messages = [AIChatMessage(role: .user, content: "Schedule team sync tomorrow at 10am")]

        // 1. OpenAI Compatible
        let openAICfg = AIConfig(protocolKind: .openAICompatible, baseURL: "https://api.deepseek.com/v1/", model: "deepseek-chat", apiKey: "sk-oa")
        let openAIReq = try AILLMClient.buildRequest(config: openAICfg, systemPrompt: "SYS", messages: messages)
        assert(openAIReq.url?.absoluteString == "https://api.deepseek.com/v1/chat/completions")
        assert(openAIReq.value(forHTTPHeaderField: "Authorization") == "Bearer sk-oa")
        let openAIRespData = #"{"choices":[{"message":{"content":"Here is the code:\n```javascript\ncalendar.reply('ok');\n```"}}]}"#.data(using: .utf8)!
        let openAIText = try AILLMClient.parseResponse(data: openAIRespData, protocolKind: .openAICompatible)
        assert(AILLMClient.extractJSCode(from: openAIText) == "calendar.reply('ok');")

        // 2. Anthropic
        let claudeCfg = AIConfig(protocolKind: .anthropic, baseURL: "https://api.anthropic.com/v1", model: "claude-3-5-sonnet-latest", apiKey: "sk-ant")
        let claudeReq = try AILLMClient.buildRequest(config: claudeCfg, systemPrompt: "SYS", messages: messages)
        assert(claudeReq.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        assert(claudeReq.value(forHTTPHeaderField: "x-api-key") == "sk-ant")
        let claudeRespData = #"{"content":[{"type":"text","text":"```js\ncalendar.proposeEvent({title:'A',start:'2026-11-15T10:00:00'});\n```"}]}"#.data(using: .utf8)!
        let claudeText = try AILLMClient.parseResponse(data: claudeRespData, protocolKind: .anthropic)
        assert(AILLMClient.extractJSCode(from: claudeText).contains("calendar.proposeEvent"))

        // 3. Gemini
        let geminiCfg = AIConfig(protocolKind: .gemini, baseURL: "https://generativelanguage.googleapis.com/v1beta", model: "gemini-2.0-flash", apiKey: "gk-123")
        let geminiReq = try AILLMClient.buildRequest(config: geminiCfg, systemPrompt: "SYS", messages: messages)
        assert(geminiReq.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.0-flash:generateContent?key=gk-123")
        let geminiRespData = #"{"candidates":[{"content":{"parts":[{"text":"calendar.reply('done');"}]}}]}"#.data(using: .utf8)!
        let geminiText = try AILLMClient.parseResponse(data: geminiRespData, protocolKind: .gemini)
        assert(AILLMClient.extractJSCode(from: geminiText) == "calendar.reply('done');")

        // 4. Error payload surfaces as AICodeModeError.llmError
        let errData = #"{"error":{"message":"Invalid API key"}}"#.data(using: .utf8)!
        var caughtLLMError = false
        do {
            _ = try AILLMClient.parseResponse(data: errData, protocolKind: .openAICompatible)
        } catch AICodeModeError.llmError(let msg) {
            caughtLLMError = msg.contains("Invalid API key")
        }
        assert(caughtLLMError, "Error JSON must throw AICodeModeError.llmError")
    }

    static func checkCodeModeSandboxAndConflicts() throws {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 14, hour: 9, minute: 0))!
        let existingStart = cal.date(from: DateComponents(year: 2026, month: 11, day: 16, hour: 15, minute: 0))!
        let existingEnd = cal.date(from: DateComponents(year: 2026, month: 11, day: 16, hour: 16, minute: 0))!

        let host = AICodeModeHostContext(
            now: now,
            selectedDate: now,
            timeZone: tz,
            calendars: [
                AICalendarDescriptor(id: "cal-work", title: "工作", source: "iCloud", allowsEvents: true, allowsReminders: false, isDefaultEvent: true),
                AICalendarDescriptor(id: "rem-todo", title: "待办", source: "iCloud", allowsEvents: false, allowsReminders: true, isDefaultReminder: true),
            ],
            existingEvents: [
                AIExistingEventSnapshot(id: "ev-weekly-1", title: "产品周会", start: existingStart, end: existingEnd, isAllDay: false, calendarID: "cal-work", calendarTitle: "工作", kind: .event),
                AIExistingEventSnapshot(id: "rem-old-1", title: "报销发票", start: now, end: now, isAllDay: true, calendarID: "rem-todo", calendarTitle: "待办", kind: .reminder),
            ]
        )

        let script = """
        const ctx = calendar.getContext();
        const existing = calendar.queryEvents('2026-11-16', '2026-11-17');
        for (let i = 0; i < 3; i++) {
            const day = 16 + i;
            calendar.proposeEvent({
                title: `算法复习 #${i + 1}`,
                start: `2026-11-${day}T15:00:00`,
                durationMinutes: 60,
                calendar: '工作',
                location: '书房',
                url: 'https://example.com/review',
                alertMinutes: 15
            });
        }
        calendar.proposeReminder({
            title: '提交周报',
            due: '2026-11-15',
            hasTime: false,
            list: '待办'
        });
        calendar.proposeDelete({ id: existing[0].id, span: 'this' });
        calendar.proposeDelete({ title: '报销发票', kind: 'reminder' });
        calendar.reply(`已根据 ${ctx.today} 生成计划（检测到当天已有 ${existing.length} 个日程）`);
        """

        let result = try AICodeModeRunner.run(script: script, host: host)
        assert(result.items.count == 6, "Should propose 3 events, 1 reminder, and 2 deletes (event + reminder)")
        assert(result.reply.contains("2026-11-14") && result.reply.contains("已有 1 个日程"))

        let firstEvent = result.items[0]
        assert(firstEvent.operation == .create && firstEvent.kind == .event && firstEvent.title == "算法复习 #1")
        assert(firstEvent.calendarID == "cal-work")
        assert(firstEvent.urlString == "https://example.com/review")
        assert(firstEvent.conflictTitles == ["产品周会"], "Overlapping event on Nov 16 15:00 must report conflict")
        assert(result.items[1].conflictTitles.isEmpty, "Nov 17 event has no conflict")

        let reminder = result.items[3]
        assert(reminder.operation == .create && reminder.kind == .reminder && reminder.title == "提交周报")
        assert(!reminder.hasTime && reminder.isAllDay)
        assert(reminder.calendarID == "rem-todo")

        let deleted = result.items[4]
        assert(deleted.operation == .delete && deleted.kind == .event)
        assert(deleted.targetIdentifier == "ev-weekly-1" && deleted.title == "产品周会")

        let deletedRem = result.items[5]
        assert(deletedRem.operation == .delete && deletedRem.kind == .reminder)
        assert(deletedRem.targetIdentifier == "rem-old-1" && deletedRem.title == "报销发票")

        // On-demand range query provider check (historical events outside initial cached window).
        let histDate = cal.date(from: DateComponents(year: 2022, month: 5, day: 10, hour: 14, minute: 0))!
        let hostWithProvider = AICodeModeHostContext(
            now: now,
            selectedDate: now,
            timeZone: tz,
            calendars: host.calendars,
            existingEvents: [],
            queryRangeProvider: { start, end in
                if histDate >= start && histDate < end {
                    return [AIExistingEventSnapshot(id: "hist-2022", title: "2022 架构复盘", start: histDate, end: histDate.addingTimeInterval(3600), isAllDay: false, calendarID: "cal-work", calendarTitle: "工作", kind: .event)]
                }
                return []
            }
        )
        let histRes = try AICodeModeRunner.run(script: """
        const old = calendar.queryEvents('2022-05-01', '2022-05-31');
        calendar.proposeDelete({ id: old[0].id });
        calendar.reply(`found ${old.length}`);
        """, host: hostWithProvider)
        assert(histRes.reply == "found 1" && histRes.items.count == 1 && histRes.items[0].targetIdentifier == "hist-2022")

        // Cap check: proposing 100 items is capped at maxProposedItems (50).
        let capScript = """
        for (let i = 0; i < 80; i++) {
            calendar.proposeEvent({ title: `Item ${i}`, start: '2026-11-20T10:00:00' });
        }
        """
        let capped = try AICodeModeRunner.run(script: capScript, host: host)
        assert(capped.items.count == AICodeModeRunner.maxProposedItems)

        // Exception handling check.
        var didThrow = false
        do {
            _ = try AICodeModeRunner.run(script: "throw new Error('boom');", host: host)
        } catch AICodeModeError.scriptException(let msg) {
            didThrow = msg.contains("boom")
        }
        assert(didThrow, "JS exception must surface as AICodeModeError.scriptException")

        // Multi-session persistence + listSessions / readSession sandbox tools + hasMeaningfulChanges check.
        let tempSessionFile = FileManager.default.temporaryDirectory.appendingPathComponent("ai-session-test-\(UUID().uuidString).json")
        AISessionStore.overrideFileURL = tempSessionFile
        defer {
            AISessionStore.overrideFileURL = nil
            try? FileManager.default.removeItem(at: tempSessionFile)
        }

        try AISessionStore.save(AISessionSnapshot(
            history: [
                AIChatMessage(role: .user, content: "帮我安排下周二下午三点健身"),
                AIChatMessage(role: .assistant, content: "✅ 已确认执行：「健身」（共 1 项）"),
            ],
            bubbles: [
                .init(isUser: true, text: "帮我安排下周二下午三点健身", isError: false),
                .init(isUser: false, text: "✅ 已确认执行：「健身」（共 1 项）", isError: false),
            ],
            drafts: []
        ))
        let firstArchive = AISessionStore.loadArchive()
        assert(firstArchive.sessions.count == 1 && firstArchive.sessions[0].title == "帮我安排下周二下午三点健身")

        // Start a new session, verify previous session remains in archive and can be inspected via JS tools.
        let secondArchive = try AISessionStore.startNewSession()
        assert(secondArchive.sessions.count == 2 && secondArchive.activeSessionID == secondArchive.sessions[0].id)
        // Starting another new session while the current one is still empty does not pile up empty sessions.
        let stillSecondArchive = try AISessionStore.startNewSession()
        assert(stillSecondArchive.sessions.count == 2)

        let hostWithSessions = AICodeModeHostContext(
            now: now,
            selectedDate: now,
            timeZone: tz,
            calendars: host.calendars,
            existingEvents: [],
            sessions: AISessionStore.loadArchive().sessions
        )
        let sessionRes = try AICodeModeRunner.run(script: """
        const list = calendar.listSessions();
        const detail = calendar.readSession('健身');
        calendar.reply(`${list.length}:${detail.messages[1].content}`);
        """, host: hostWithSessions)
        assert(sessionRes.reply == "1:✅ 已确认执行：「健身」（共 1 项）")

        // Switch back to the first session and verify its history is restored.
        try AISessionStore.switchSession(to: firstArchive.activeSessionID)
        assert(AISessionStore.load().history.count == 2)

        // Meaningful changes detection (no-op edit guard).
        let baseDraft = AIProposedItem(kind: .event, title: "周会", startDate: existingStart, endDate: existingEnd, isAllDay: false, hasTime: true, calendarID: "cal-work", calendarTitle: "工作")
        var sameDraft = baseDraft
        sameDraft.title = "  周会  "
        sameDraft.startDate = existingStart.addingTimeInterval(10) // < 30s difference
        assert(!sameDraft.hasMeaningfulChanges(comparedTo: baseDraft, calendar: cal), "Sub-minute/whitespace-only difference must not count as a meaningful edit")
        var editedDraft = baseDraft
        editedDraft.startDate = existingStart.addingTimeInterval(3600)
        assert(editedDraft.hasMeaningfulChanges(comparedTo: baseDraft, calendar: cal))
    }

    static func checkKeychainFailures() throws {
        // Exercise the production Security wrapper with synthetic OSStatus values only.
        for (updateStatus, addStatus) in [(errSecSuccess, errSecSuccess), (errSecItemNotFound, errSecSuccess), (errSecAuthFailed, errSecSuccess), (errSecItemNotFound, errSecNotAvailable)] {
            var calls: [String] = []
            var stored = "old"
            let keychain = SystemAIKeychainStore(
                updateItem: { _, attributes in
                    calls.append("update")
                    if updateStatus == errSecSuccess {
                        let data = (attributes as NSDictionary)[kSecValueData] as! Data
                        stored = String(decoding: data, as: UTF8.self)
                    }
                    return updateStatus
                },
                addItem: { _ in calls.append("add"); return addStatus },
                deleteItem: { _ in calls.append("delete"); return errSecSuccess }
            )
            let expected = updateStatus == errSecItemNotFound ? addStatus : updateStatus
            if expected == errSecSuccess {
                try keychain.writeKey(" new ", account: "synthetic")
            } else {
                let error = expectError { try keychain.writeKey("new", account: "synthetic") } as NSError
                assert(error.domain == NSOSStatusErrorDomain && error.code == Int(expected))
                assert(stored == "old", "Failed writes must preserve the existing secret")
            }
            assert(calls == (updateStatus == errSecItemNotFound ? ["update", "add"] : ["update"]))
            if updateStatus == errSecSuccess { assert(stored == "new") }
        }
        for deleteStatus in [errSecSuccess, errSecItemNotFound, errSecAuthFailed] {
            let keychain = SystemAIKeychainStore(
                updateItem: { _, _ in fatalError("Clearing must not update") },
                addItem: { _ in fatalError("Clearing must not add") },
                deleteItem: { _ in deleteStatus }
            )
            if deleteStatus == errSecAuthFailed {
                let error = expectError { try keychain.writeKey("", account: "synthetic") } as NSError
                assert(error.code == Int(deleteStatus))
            } else {
                try keychain.writeKey("", account: "synthetic")
            }
        }
        let suite = "Itsycal.AIConfigFailure.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("old-model", forKey: "AIModel")
        let before = defaults.dictionaryRepresentation() as NSDictionary
        let failing = SystemAIKeychainStore(updateItem: { _, _ in errSecAuthFailed }, addItem: { _ in fatalError() }, deleteItem: { _ in fatalError() })
        let store = AIConfigStore(defaults: defaults, keychain: failing)
        expectError { try store.save(AIConfig(protocolKind: .gemini, apiKey: "synthetic")) }
        assert(before == defaults.dictionaryRepresentation() as NSDictionary, "Keychain failure must not partially save preferences")
    }

    static func checkQueryEndpoints() throws {
        for (kind, endpoint) in [(AIProtocolKind.openAICompatible, "/chat/completions"), (.anthropic, "/messages"), (.gemini, "/models/test-model:generateContent")] {
            for path in ["/v1/", "/v1" + endpoint] {
                let config = AIConfig(protocolKind: kind, baseURL: "https://proxy.example\(path)?tenant=a%2Fb", model: "test-model", apiKey: "key +&")
                let request = try AILLMClient.buildRequest(config: config, systemPrompt: "SYS", messages: [])
                let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                assert(components.path == "/v1" + endpoint)
                assert(components.queryItems?.first(where: { $0.name == "tenant" })?.value == "a/b")
                if kind == .gemini { assert(components.queryItems?.first(where: { $0.name == "key" })?.value == "key +&") }
            }
        }
        let config = AIConfig(protocolKind: .gemini, baseURL: "https://proxy.example/v1/models?tenant=x&key=existing", model: "test-model", apiKey: "unused")
        let request = try AILLMClient.buildRequest(config: config, systemPrompt: "SYS", messages: [])
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        assert(components.path == "/v1/models/test-model:generateContent")
        assert(components.queryItems?.filter { $0.name == "key" }.map(\.value) == ["existing"])
    }

    static func checkSessionIsolationAndFailures() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("ai-store-check-\(UUID().uuidString)")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { AISessionStore.overrideFileURL = nil; try! fm.removeItem(at: directory) }
        let file = directory.appendingPathComponent("session.json")
        let cache = URLCache(memoryCapacity: 0, diskCapacity: 0, diskPath: nil)
        AISessionStore.overrideFileURL = file
        func snapshot(_ text: String) -> AISessionSnapshot {
            AISessionSnapshot(history: [.init(role: .user, content: text)])
        }
        func expectMissing(_ id: String) {
            let error = expectError { try AISessionStore.save(snapshot("stale"), sessionID: id) }
            assert(error as? AISessionStoreError == .sessionNotFound(id))
        }
        assert(AISessionStore.loadArchive() == AISessionArchive())
        assert(AISessionStore.load() == AISessionSnapshot())
        assert(AISessionStore.cacheSizeDescription() == "0 KB" && !fm.fileExists(atPath: file.path))
        let a = try AISessionStore.startNewSession().activeSessionID
        try AISessionStore.save(snapshot("A"), sessionID: a)
        let b = try AISessionStore.startNewSession().activeSessionID
        try AISessionStore.save(snapshot("B"), sessionID: b)
        try AISessionStore.save(snapshot("A updated"), sessionID: a)
        let archive = AISessionStore.loadArchive()
        assert(archive.activeSessionID == b)
        assert(archive.sessions.first { $0.id == a }?.history.first?.content == "A updated")
        assert(archive.sessions.first { $0.id == b }?.history.first?.content == "B")
        let beforeMissing = try Data(contentsOf: file)
        expectMissing("deleted")
        let afterMissing = try Data(contentsOf: file)
        assert(afterMissing == beforeMissing)

        let records = (0..<21).map { AISessionRecord(id: "s\($0)", history: [.init(role: .user, content: "\($0)")]) }
        try AISessionStore.saveArchive(AISessionArchive(activeSessionID: "s20", sessions: records))
        let bounded = AISessionStore.loadArchive()
        assert(bounded.sessions.count == 20 && bounded.sessions.contains { $0.id == bounded.activeSessionID })
        expectMissing("s20")
        let messages = (0..<65).map { AIChatMessage(role: .user, content: "message \($0)") }
        let bubbles = (0..<65).map { AISessionSnapshot.BubbleRecord(isUser: true, text: "bubble \($0)", isError: false) }
        try AISessionStore.save(AISessionSnapshot(history: messages, bubbles: bubbles), sessionID: bounded.activeSessionID)
        assert(AISessionStore.load().history.count == 60 && AISessionStore.load().bubbles.count == 60)
        assert(AISessionStore.load().history.first?.content == "message 5")
        let newArchive = try AISessionStore.startNewSession()
        assert(newArchive == AISessionStore.loadArchive() && newArchive.sessions.count == 20)

        let beforeInvalid = try Data(contentsOf: file)
        var invalid = newArchive
        invalid.sessions[0].drafts = [AIProposedItem(kind: .event, title: "bad", startDate: Date(timeIntervalSinceReferenceDate: .infinity), endDate: Date(), calendarID: "c", calendarTitle: "C")]
        expectError { try AISessionStore.saveArchive(invalid) }
        let afterInvalid = try Data(contentsOf: file)
        assert(afterInvalid == beforeInvalid, "Encoding failures must leave the previous archive intact")
        try AISessionStore.clearCache(urlCache: cache)
        expectMissing(newArchive.activeSessionID)
        assert(AISessionStore.loadArchive() == AISessionArchive() && AISessionStore.cacheSizeDescription() == "0 KB")
        try AISessionStore.clearCache(urlCache: cache)
        assert(!fm.fileExists(atPath: file.path), "Reading and clearing must not recreate an empty cache")
        try Data("invalid JSON".utf8).write(to: file)
        assert(AISessionStore.loadArchive() == AISessionArchive())
        try AISessionStore.clearCache(urlCache: cache)
        try AISessionStore.save(snapshot("legacy nil save"))
        assert(AISessionStore.load().history.first?.content == "legacy nil save")
        let legacy = snapshot("legacy migration")
        try JSONEncoder().encode(legacy).write(to: file)
        let migrated = AISessionStore.loadArchive()
        assert(migrated.activeSessionID == AISessionStore.loadArchive().activeSessionID)
        try AISessionStore.save(snapshot("migrated"), sessionID: migrated.activeSessionID)
        assert(AISessionStore.load().history.first?.content == "migrated")

        let blocker = directory.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        AISessionStore.overrideFileURL = blocker.appendingPathComponent("session.json")
        expectError { try AISessionStore.saveArchive(archive) }
        expectError { try AISessionStore.save(snapshot("write failure")) }
        expectError { _ = try AISessionStore.startNewSession() }
        expectError { _ = try AISessionStore.switchSession(to: "missing") }
    }

    static func checkProposalBoundaries() throws {
        let tz = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let first = iso.date(from: "2026-11-16T15:00:00Z")!
        let second = iso.date(from: "2026-11-23T15:00:00Z")!
        @Sendable func event(_ id: String, _ start: Date, kind: AIProposedKind = .event) -> AIExistingEventSnapshot {
            AIExistingEventSnapshot(id: id, title: "Weekly", start: start, end: start.addingTimeInterval(3600), isAllDay: false, calendarID: "c2", calendarTitle: "Work", kind: kind)
        }
        let calendars = ["c1", "c2"].map { AICalendarDescriptor(id: $0, title: "Work", source: "test", allowsEvents: true, allowsReminders: true) }
        let occurrences = [event("series", first), event("series", second), event("series", second, kind: .reminder)]
        func host(drafts: [AIProposedItem] = [], provider: (@Sendable (Date, Date) -> [AIExistingEventSnapshot])? = nil) -> AICodeModeHostContext {
            AICodeModeHostContext(now: first, selectedDate: first, timeZone: tz, calendars: calendars, existingEvents: occurrences, currentDrafts: drafts, queryRangeProvider: provider)
        }
        for start in ["2026-11-23", "2026-11-23T15:00:00"] {
            let result = try AICodeModeRunner.run(script: "calendar.proposeDelete({id:'series',kind:'event',start:'\(start)'});", host: host())
            assert(result.items.count == 1 && result.items[0].startDate == second && result.items[0].kind == .event)
        }
        for arguments in ["id:'missing',title:'Weekly',start:'2026-11-23'", "id:'series',kind:'event',title:'Weekly',start:'2026-12-01'", "id:'series',kind:'event',start:'2026-11-23T16:00:00'", "title:'Weekly',start:'bad'", "title:'Weekly'", "id:'series',kind:'unknown'", "id:'series',kind:'reminder',start:'2026-11-16'", "id:'series',start:'2026-02-30'"] {
            let result = try AICodeModeRunner.run(script: "calendar.proposeDelete({\(arguments)});", host: host())
            assert(result.items.isEmpty, "Ambiguous or mismatched deletion must fail: \(arguments)")
        }
        let merged = try AICodeModeRunner.run(script: "const items=calendar.queryEvents('2026-11-16','2026-11-17'); for(const item of items) calendar.proposeDelete({id:item.id,kind:item.kind,start:item.start});", host: host(provider: { _, _ in [event("a", first), event("b", first), event("a", first, kind: .reminder)] }))
        assert(merged.items.count == 3, "Distinct IDs and kinds must all remain targetable after merging")
        let anonymous = try AICodeModeRunner.run(script: "calendar.queryEvents('2026-11-16','2026-11-24'); calendar.proposeDelete({title:'Weekly',kind:'event',start:'2026-11-23'});", host: host(provider: { _, _ in [event("", second)] }))
        assert(anonymous.items.isEmpty, "An anonymous duplicate must not silently override an identified occurrence")
        let anonymousHost = AICodeModeHostContext(now: first, selectedDate: first, timeZone: tz, calendars: calendars, existingEvents: [event("", first), event("", second)])
        let byTitle = try AICodeModeRunner.run(script: "calendar.proposeDelete({title:'Weekly',start:'2026-11-23'});", host: anonymousHost)
        assert(byTitle.items.count == 1 && byTitle.items[0].startDate == second)
        let fractional = first.addingTimeInterval(0.125)
        let fractionalHost = AICodeModeHostContext(now: first, selectedDate: first, timeZone: tz, calendars: calendars, existingEvents: [event("fractional", fractional)])
        let fromQuery = try AICodeModeRunner.run(script: "const item=calendar.queryEvents('2026-11-16','2026-11-17')[0]; calendar.proposeDelete(item);", host: fractionalHost)
        assert(fromQuery.items.count == 1 && fromQuery.items[0].startDate == fractional, "Query timestamps must retain the precision needed to target the occurrence")

        let createStart = iso.date(from: "2026-11-20T09:00:00Z")!
        let eventDraft = AIProposedItem(kind: .event, selected: false, title: "Bounded", startDate: createStart, endDate: createStart.addingTimeInterval(3600), calendarID: "c2", calendarTitle: "Work", repeatFrequency: .weekly, repeatEndDate: second, alertMinutesBefore: 15)
        let reminderDraft = AIProposedItem(kind: .reminder, selected: false, title: "Important", startDate: createStart, endDate: createStart, calendarID: "c2", calendarTitle: "Work", repeatFrequency: .daily, repeatEndDate: second, alertMinutesBefore: 5, priority: 8)
        let deleteDraft = AIProposedItem(operation: .delete, kind: .event, selected: false, targetIdentifier: "series", deleteFutureOccurrences: true, title: "Weekly", startDate: second, endDate: second.addingTimeInterval(3600), calendarID: "c2", calendarTitle: "Work")
        let drafts = [eventDraft, reminderDraft, deleteDraft]
        let draftHost = host(drafts: drafts)
        let roundTrip = try AICodeModeRunner.run(script: "calendar.proposeBatch(calendar.getDrafts());", host: draftHost)
        assert(roundTrip.items.count == drafts.count)
        for (original, proposed) in zip(drafts, roundTrip.items) {
            var restored = proposed
            restored.id = original.id
            assert(restored == original, "A no-op round trip must preserve all draft semantics, including deselection")
        }
        let toolsJSON = try AICodeModeRunner.run(script: "calendar.reply(JSON.stringify(calendar.getDrafts()));", host: draftHost).reply
        let prompt = AILLMClient.systemPrompt(host: draftHost, customInstructions: "")
        let promptJSON = prompt.components(separatedBy: "\n").first { $0.hasPrefix("[{") }!
        let toolFields = try JSONSerialization.jsonObject(with: Data(toolsJSON.utf8)) as! NSArray
        let promptFields = try JSONSerialization.jsonObject(with: Data(promptJSON.utf8)) as! NSArray
        assert(toolFields == promptFields, "Prompt and JS tools must expose the same complete drafts")

        let invalidEvents = [
            "start:'2026-02-30T09:00:00'", "start:'2026-02-30T09:00:00Z'", "start:Infinity", "start:NaN",
            "start:'2026-11-20T09:00:00',end:'bad'", "start:'2026-11-20T09:00:00',end:'2026-11-19'",
            "start:'2026-11-20',repeat:'weekly',repeatEnd:'2026-02-30'",
            "start:'2026-11-20',durationMinutes:Infinity", "start:'2026-11-20',durationMinutes:NaN",
            "start:'2026-11-20',alertMinutes:Infinity", "start:'2026-11-20',alertMinutes:NaN", "start:'2026-11-20',alertMinutes:1e30",
        ]
        for fields in invalidEvents {
            let result = try AICodeModeRunner.run(script: "calendar.proposeEvent({title:'Invalid',\(fields)});", host: host())
            assert(result.items.isEmpty, "Invalid event input must not be coerced: \(fields)")
        }
        for fields in ["due:'bad'", "due:'2026-02-30'", "due:Infinity", "due:NaN", "repeatEnd:'bad'", "priority:Infinity", "priority:NaN", "priority:-1", "priority:10", "priority:1.5", "alertMinutes:NaN"] {
            let result = try AICodeModeRunner.run(script: "calendar.proposeReminder({title:'Invalid',\(fields)});", host: host())
            assert(result.items.isEmpty, "Invalid reminder input must not be defaulted: \(fields)")
        }
        let valid = try AICodeModeRunner.run(script: "calendar.proposeReminder({title:'Default'}); calendar.proposeEvent({title:'Leap day',start:'2028-02-29T10:00:00.123+08:00'});", host: host())
        assert(valid.items.count == 2 && !valid.items[0].hasTime)
        assert(abs(valid.items[1].startDate.timeIntervalSince(iso.date(from: "2028-02-29T02:00:00Z")!) - 0.123) < 0.001)
        let badQuery = try AICodeModeRunner.run(script: "calendar.reply(String(calendar.queryEvents('bad','2026-11-24').length));", host: host(provider: { _, _ in fatalError("Bad ranges must not reach the host") }))
        assert(badQuery.reply == "0")
    }

    static func checkEngineCancellationAndRetry() async throws {
        assert(URLProtocol.registerClass(OfflineAIProtocol.self))
        defer { URLProtocol.unregisterClass(OfflineAIProtocol.self) }
        let executor: AIRoundExecutor = AILLMClient.executeCodeModeRound
        let config = AIConfig(baseURL: "https://ai-check.invalid/v1", apiKey: "synthetic")
        let now = Date(timeIntervalSince1970: 0)
        let host = AICodeModeHostContext(now: now, selectedDate: now, calendars: [], existingEvents: [])
        OfflineAIProtocol.configure([])
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await executor("test", config, [], host)
        }
        do { _ = try await preCancelled.value; fatalError("Cancelled work must not start") }
        catch is CancellationError {}
        assert(OfflineAIProtocol.requestCount == 0)

        let (started, signal) = AsyncStream<Void>.makeStream()
        OfflineAIProtocol.configure([], onStart: { signal.yield(()) })
        let waiting = Task { try await executor("test", config, [], host) }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        waiting.cancel()
        do { _ = try await waiting.value; fatalError("An in-flight HTTP cancellation must surface") }
        catch is CancellationError {}
        catch let error as URLError { assert(error.code == .cancelled) }
        signal.finish()
        assert(OfflineAIProtocol.requestCount == 1)

        for ending in ["calendar.proposeReminder({title:'cancelled'});", "throw new Error('cancelled script');"] {
            OfflineAIProtocol.configure(["calendar.queryEvents('2026-11-16','2026-11-17');" + ending])
            let cancellableHost = AICodeModeHostContext(now: now, selectedDate: now, calendars: [], existingEvents: [], queryRangeProvider: { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return []
            })
            let task = Task { try await executor("test", config, [], cancellableHost) }
            do { _ = try await task.value; fatalError("Cancellation during JS must discard results and skip repair") }
            catch is CancellationError {}
            assert(OfflineAIProtocol.requestCount == 1)
        }
        OfflineAIProtocol.configure(["throw new Error('repair');", "calendar.reply('fixed');"])
        let result = try await executor("test", config, [], host)
        assert(result.reply == "fixed" && OfflineAIProtocol.requestCount == 2)
        OfflineAIProtocol.configure(["throw new Error('first');", "throw new Error('last');"])
        do { _ = try await executor("test", config, [], host); fatalError("Second script failure must surface") }
        catch AICodeModeError.scriptException(let message) { assert(message.contains("last")) }
        assert(OfflineAIProtocol.requestCount == 2, "The repair budget is exactly one request")
    }

    @MainActor
    static func checkViewModelSessionRace() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("ai-vm-check-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { AISessionStore.overrideFileURL = nil; try? fm.removeItem(at: dir) }
        AISessionStore.overrideFileURL = dir.appendingPathComponent("session.json")

        let suite = "com.wutongyuonce.Itsycal.AIVMCheck.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MemoryKeychainStore()
        let configStore = AIConfigStore(defaults: defaults, keychain: keychain)
        try configStore.save(AIConfig(protocolKind: .openAICompatible, baseURL: "https://ai-check.invalid/v1", model: "test", apiKey: "sk-test"))

        var startedCont: CheckedContinuation<Void, Never>?
        var releaseFirst: CheckedContinuation<AICodeModeResult, Error>?
        var releaseSecond: CheckedContinuation<AICodeModeResult, Error>?
        var callIndex = 0

        let vm = AIAssistantViewModel(configStore: configStore) { _, _, _, _ in
            callIndex += 1
            let current = callIndex
            return try await withCheckedThrowingContinuation { cont in
                if current == 1 {
                    releaseFirst = cont
                } else {
                    releaseSecond = cont
                }
                startedCont?.resume()
                startedCont = nil
            }
        }

        // Start request 1 in session A.
        vm.inputText = "Prompt A"
        var task1: Task<Void, Never>!
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            startedCont = cont
            task1 = vm.sendPrompt()
        }
        let sessionA = vm.activeSessionID
        assert(vm.isLoading && !sessionA.isEmpty)

        // Switch to a new session B (cancels request 1) and immediately start request 2.
        vm.startNewConversation()
        let sessionB = vm.activeSessionID
        assert(!vm.isLoading && sessionB != sessionA)

        vm.inputText = "Prompt B"
        var task2: Task<Void, Never>!
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            startedCont = cont
            task2 = vm.sendPrompt()
        }
        assert(vm.isLoading)

        // Complete cancelled request 1 while request 2 is still in flight.
        let draft1 = AIProposedItem(kind: .event, title: "Stale A", startDate: Date(), endDate: Date(), calendarID: "c", calendarTitle: "C")
        releaseFirst?.resume(returning: AICodeModeResult(reply: "Reply A", items: [draft1]))
        await task1.value
        assert(vm.isLoading, "Cancelled older request must not clear the newer request's isLoading state")
        assert(vm.drafts.isEmpty && !vm.bubbles.contains(where: { $0.text == "Reply A" }),
               "Cancelled older request must not pollute the new session")

        // Now complete request 2.
        let draft2 = AIProposedItem(kind: .event, title: "Fresh B", startDate: Date(), endDate: Date(), calendarID: "c", calendarTitle: "C")
        releaseSecond?.resume(returning: AICodeModeResult(reply: "Reply B", items: [draft2]))
        await task2.value
        assert(!vm.isLoading && vm.drafts == [draft2] && vm.bubbles.last?.text == "Reply B")
        let archive = AISessionStore.loadArchive()
        assert(archive.sessions.first { $0.id == sessionA }?.drafts.isEmpty == true)
        assert(archive.sessions.first { $0.id == sessionB }?.drafts == [draft2])
    }
}
