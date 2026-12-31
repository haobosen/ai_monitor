import Foundation

/// Muse（Meta 的个人 AI）适配器
///
/// 数据来源（只读本地缓存）：
/// - `~/Library/Caches/ConversationCache/hatch-*.json`：每段对话的消息列表，
///   包含 `isStreaming`、`activeToolCalls`、时间戳（Apple 参考日期秒）。
/// - `~/Library/Caches/com.meta.endo/HatchEmbedDurableCache/chat-*-transcript.json`：
///   同一段对话的持久缓存，带 `rootMessageExecutionId`，可用于把一轮对话的消息归组。
enum MuseAdapter {

    /// Unix → Apple 参考日期（2001-01-01）的秒数差
    private static let appleEpochOffset: TimeInterval = 978_307_200
    private static let idleThreshold: TimeInterval = 180

    private struct Message {
        let id: String
        let isUser: Bool
        let sortSeq: Double
        let text: String
        let timestamp: Date?
        let isStreaming: Bool
        let activeToolCalls: Int
        let executionTurnId: String?
        let replyToMessageId: String?
    }

    private struct TranscriptInfo {
        var rootByID: [String: String] = [:]
        var dateByID: [String: Date] = [:]
        var model: String?
    }

    static var defaultCacheDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/ConversationCache")
    }

    static func scan(cacheDirectory: URL = defaultCacheDirectory, now: Date = Date()) -> [AITask] {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return files
            .filter { url in
                let name = url.lastPathComponent
                return name.hasPrefix("hatch-") && url.pathExtension.lowercased() == "json"
            }
            .compactMap { parse(url: $0, now: now) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: - 单个对话

    private static func parse(url: URL, now: Date) -> AITask? {
        guard let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }

        let messages: [Message] = raw.enumerated().compactMap { index, object in
            parseMessage(object, fallbackOrder: Double(index))
        }
        guard !messages.isEmpty else { return nil }
        let ordered = messages.sorted { $0.sortSeq < $1.sortSeq }
        guard let latest = ordered.last else { return nil }

        let name = url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "hatch-", with: "")
        let conversationID = name.isEmpty ? "main" : name
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        let transcript = loadTranscript(conversationID: conversationID)
        let latestDate = latest.timestamp ?? transcript.dateByID[latest.id] ?? modified ?? now

        // 最新一轮是否仍在执行：优先看缓存里的实时标记；用户刚发出提问但
        // assistant 占位还没出现时，也当成正在执行（超时后转为需要关注）。
        let explicitActive = ordered.contains { $0.isStreaming || $0.activeToolCalls > 0 }
        let waitingForReply = latest.isUser
        let isOpen = explicitActive || waitingForReply
        // 流式输出时消息自身的 timestamp 可能还是本轮开始时间，
        // 要用缓存文件的写入时间判断「最近有没有进展」。
        let activityDate = max(latestDate, modified ?? latestDate)
        let idle = max(0, now.timeIntervalSince(activityDate))

        let status: TaskStatus
        let reason: String
        if isOpen {
            if idle > idleThreshold {
                status = .waiting
                reason = "长时间没有新进展，等待 Muse"
            } else {
                status = .running
                reason = waitingForReply ? "Muse 正在思考" : "Muse 正在执行"
            }
        } else {
            status = .completed
            reason = "已完成"
        }

        let updatedAt: Date
        if status.isActive {
            updatedAt = max(latestDate, modified ?? latestDate)
        } else {
            updatedAt = latestDate
        }

        // 任务标题始终取最近一条有实际内容的人类输入，“继续 / 好的”会自动跳过
        let prompt = latestMeaningfulHumanPrompt(ordered)
        let displayTitle: String
        if let prompt, !prompt.isEmpty {
            displayTitle = AITask.truncate(prompt, 90)
        } else if let assistant = ordered.last(where: { !$0.text.isEmpty })?.text {
            displayTitle = AITask.truncate(assistant, 90)
        } else {
            displayTitle = "Muse 对话"
        }

        let project = conversationID == "main" ? "主对话" : "对话 \(conversationID)"
        let detail = [transcript.model, reason]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")

        return AITask(
            id: "muse:\(conversationID)",
            provider: "Muse",
            title: displayTitle,
            project: project,
            status: status,
            detail: detail.isEmpty ? "Muse" : detail,
            updatedAt: updatedAt,
            startedAt: latestTurnStart(ordered, transcript: transcript) ?? latestDate,
            tokens: nil,
            pid: nil,
            sourcePath: url.path,
            isHistorical: status == .completed
        )
    }

    private static func parseMessage(_ object: [String: Any], fallbackOrder: Double) -> Message? {
        guard let id = object["id"] as? String, !id.isEmpty else { return nil }
        let sortSeq = (object["sortSeq"] as? NSNumber)?.doubleValue ?? fallbackOrder
        let timestamp = date(from: object["timestamp"])
        let tools = object["activeToolCalls"] as? [Any]
        let reply = (object["replyToMessageId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let exec = (object["executionTurnId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Message(
            id: id,
            isUser: (object["isUser"] as? NSNumber)?.boolValue ?? (object["isUser"] as? Bool ?? false),
            sortSeq: sortSeq,
            text: object["content"] as? String ?? "",
            timestamp: timestamp,
            isStreaming: (object["isStreaming"] as? NSNumber)?.boolValue ?? (object["isStreaming"] as? Bool ?? false),
            activeToolCalls: tools?.count ?? 0,
            executionTurnId: (exec?.isEmpty ?? true) ? nil : exec,
            replyToMessageId: (reply?.isEmpty ?? true) ? nil : reply
        )
    }

    private static func latestMeaningfulHumanPrompt(_ messages: [Message]) -> String? {
        for message in messages.reversed() where message.isUser {
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !PromptText.isFiller(text) else { continue }
            return text
        }
        return nil
    }

    // MARK: - 本轮开始时间

    /// 如果 transcript 缓存可用，按 `rootMessageExecutionId` 找到最近一轮的消息，
    /// 取组内最早的用户消息时间（没有用户消息时取最早时间）。否则根据消息顺序推断。
    private static func latestTurnStart(_ messages: [Message], transcript: TranscriptInfo) -> Date? {
        if let last = messages.last,
           let root = transcript.rootByID[last.id] {
            let memberIDs = messages.filter { transcript.rootByID[$0.id] == root }
            if let firstUser = memberIDs.first(where: { $0.isUser }),
               let date = firstUser.timestamp ?? transcript.dateByID[firstUser.id] {
                return date
            }
            if let date = memberIDs.compactMap({ $0.timestamp ?? transcript.dateByID[$0.id] }).min() {
                return date
            }
        }

        guard let last = messages.last else { return nil }
        if let reply = last.replyToMessageId,
           let user = messages.first(where: { $0.isUser && $0.id == reply }),
           let date = user.timestamp {
            return date
        }
        // 定时/主动发起的消息：replyToMessageId 等于自己的 executionTurnId
        if let reply = last.replyToMessageId, reply == last.executionTurnId {
            return last.timestamp
        }
        if last.isUser { return last.timestamp }
        if let previousUser = messages.last(where: { $0.isUser && $0.sortSeq < last.sortSeq }) {
            return previousUser.timestamp
        }
        return last.timestamp
    }

    // MARK: - transcript 持久缓存

    private static func learn(_ object: [String: Any], into info: inout TranscriptInfo) {
        guard let id = object["id"] as? String else { return }
        if let root = object["rootMessageExecutionId"] as? String, !root.isEmpty {
            info.rootByID[id] = root
        }
        if let date = isoDate(object["createdAt"]) {
            info.dateByID[id] = date
        }
    }

    private static func loadTranscript(conversationID: String) -> TranscriptInfo {
        var info = TranscriptInfo()
        let transcriptURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.meta.endo/HatchEmbedDurableCache")
            .appendingPathComponent("chat-\(conversationID)-transcript.json")
        guard let data = try? Data(contentsOf: transcriptURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let byID = root["messagesById"] as? [String: Any] else {
            return info
        }

        // 取最近一条 assistant 回复对应的模型
        let orderedIDs = (root["messageIds"] as? [String]) ?? []
        for id in orderedIDs.reversed() {
            guard let object = byID[id] as? [String: Any] else { continue }
            if let analytics = object["analytics"] as? [String: Any],
               let model = analytics["finalModel"] as? String, !model.isEmpty {
                info.model = model
                break
            }
        }

        for (_, value) in byID {
            guard let object = value as? [String: Any] else { continue }
            learn(object, into: &info)
        }
        return info
    }

    // MARK: - 日期

    private static func date(from value: Any?) -> Date? {
        guard let number = value as? NSNumber else { return nil }
        let raw = number.doubleValue
        guard raw > 0 else { return nil }
        // 兼容 Apple 参考日期秒 / Unix 毫秒时间戳
        let unix: TimeInterval
        if raw > 1_000_000_000_000 {
            unix = raw / 1000
        } else if raw > 1_000_000_000 {
            unix = raw
        } else {
            unix = raw + appleEpochOffset
        }
        return Date(timeIntervalSince1970: unix)
    }

    private static func isoDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
