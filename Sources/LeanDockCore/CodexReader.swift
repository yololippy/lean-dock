import CPlatform
import Darwin
import Foundation

/// Holds at most one bounded, incomplete JSONL record, never a whole log file.
public struct JSONLDecoder {
    public var maximumLineBytes = 1_048_576
    private var pending = Data()
    private var dropping = false
    public init() {}
    public var bufferedBytes: Int { pending.count }
    public mutating func feed(_ chunk: Data, line: (Data) -> Void) {
        let parts = chunk.split(separator: 10, omittingEmptySubsequences: false)
        for (index, part) in parts.enumerated() {
            if !dropping {
                if pending.count + part.count <= maximumLineBytes { pending.append(contentsOf: part) }
                else { pending.removeAll(keepingCapacity: false); dropping = true }
            }
            if index < parts.count - 1 {
                if !dropping, !pending.isEmpty { line(pending) }
                pending.removeAll(keepingCapacity: false); dropping = false
            }
        }
    }
}

public struct QuotaRecord: Codable, Equatable {
    public var timestamp: String
    public var date: Date
    public var weeklyUsed: Double
    public var weeklyResetsAt: Date?

    private enum CodingKeys: String, CodingKey { case timestamp, date, weeklyUsed, weeklyResetsAt, primaryUsed, secondaryUsed }

    public init(timestamp: String, date: Date, weeklyUsed: Double, weeklyResetsAt: Date?) {
        self.timestamp = timestamp; self.date = date; self.weeklyUsed = weeklyUsed; self.weeklyResetsAt = weeklyResetsAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        timestamp = try values.decode(String.self, forKey: .timestamp)
        date = try values.decode(Date.self, forKey: .date)
        // Accept the previous cache format, where the weekly limit was `secondaryUsed`.
        weeklyUsed = try values.decodeIfPresent(Double.self, forKey: .weeklyUsed)
            ?? values.decodeIfPresent(Double.self, forKey: .secondaryUsed)
            ?? values.decode(Double.self, forKey: .primaryUsed)
        weeklyResetsAt = try values.decodeIfPresent(Date.self, forKey: .weeklyResetsAt)
    }

    public func metric(now: Date) -> MetricValue {
        let remaining = max(0, min(100, Int((100 - weeklyUsed).rounded(.toNearestOrEven))))
        let age = now.timeIntervalSince(date)
        let reset = weeklyResetsAt.map { Self.resetText($0, now: now) } ?? "--"
        return .init("周 \(remaining)%\n\(reset) 重置", age < 3600 ? "normal" : age < 86400 ? "attention" : "alert")
    }

    private static func resetText(_ date: Date, now: Date) -> String {
        let seconds = Int(ceil(date.timeIntervalSince(now)))
        guard seconds > 0 else { return "即将" }
        let days = seconds / 86_400, hours = seconds / 3_600 % 24, minutes = seconds / 60 % 60
        if days > 0 { return "\(days)天\(hours)时" }
        if hours > 0 { return "\(hours)时\(minutes)分" }
        return "\(max(1, minutes))分"
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(timestamp, forKey: .timestamp); try values.encode(date, forKey: .date)
        try values.encode(weeklyUsed, forKey: .weeklyUsed); try values.encodeIfPresent(weeklyResetsAt, forKey: .weeklyResetsAt)
    }
}

public final class CodexUsageReader {
    private struct Cursor {
        var inode: UInt64
        var offset: UInt64 = 0
        var decoder = JSONLDecoder()
    }
    private let roots: [URL]
    private let cacheURL: URL?
    private var cursors: [String: Cursor] = [:]
    public private(set) var latest: QuotaRecord?
    public private(set) var lastError: String?
    public init(roots: [URL]? = nil, cacheURL: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.roots = roots ?? [home.appendingPathComponent(".codex/sessions"), home.appendingPathComponent(".codex/archived_sessions")]
        self.cacheURL = cacheURL
        if let cacheURL, let data = try? Data(contentsOf: cacheURL) { latest = try? JSONDecoder().decode(QuotaRecord.self, from: data) }
    }

    public static func record(from data: Data) -> QuotaRecord? {
        // JSONSerialization creates Objective-C containers. Reclaim each record,
        // rather than retaining every temporary object until a full history scan ends.
        return autoreleasepool {
        guard data.range(of: Data("rate_limits".utf8)) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "event_msg",
              let payload = object["payload"] as? [String: Any], payload["type"] as? String == "token_count",
              let limits = payload["rate_limits"] as? [String: Any],
              let stamp = object["timestamp"] as? String else { return nil }
        let candidates = [limits["primary"] as? [String: Any], limits["secondary"] as? [String: Any]].compactMap { $0 }
        guard let weekly = candidates.first(where: { ($0["window_minutes"] as? NSNumber)?.intValue == 10_080 })
                ?? (candidates.count > 1 ? candidates[1] : candidates.first),
              let used = weekly["used_percent"] as? NSNumber,
              CFGetTypeID(used) != CFBooleanGetTypeID(), used.doubleValue.isFinite else { return nil }
        let resetsAt = (weekly["resets_at"] as? NSNumber).flatMap { value -> Date? in
            guard CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return nil }
            return Date(timeIntervalSince1970: value.doubleValue)
        }
        let format = ISO8601DateFormatter(); format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = format.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
        guard let date else { return nil }
        return QuotaRecord(timestamp: stamp, date: date, weeklyUsed: used.doubleValue, weeklyResetsAt: resetsAt)
        }
    }

    public func scan() {
        var discovered = Set<String>(), readableRoots = 0, hadReadError = false
        var files: [URL] = []
        for root in roots where FileManager.default.fileExists(atPath: root.path) {
            readableRoots += 1
            if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                                               options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                for case let url as URL in enumerator where url.pathExtension == "jsonl" { files.append(url) }
            }
        }
        // Newest files first makes a recent snapshot available before older history.
        files.sort { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        let previous = latest
        for url in files {
            let path = url.path; discovered.insert(path)
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: path)
                let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
                let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
                var cursor = cursors[path] ?? Cursor(inode: inode)
                if inode != cursor.inode || size < cursor.offset { cursor = Cursor(inode: inode) }
                if size > cursor.offset {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    try handle.seek(toOffset: cursor.offset)
                    // Only read to this scan's EOF, so an active writer cannot keep us in the loop.
                    while cursor.offset < size {
                        let count = min(UInt64(65_536), size - cursor.offset)
                        let consumed = try autoreleasepool { () throws -> Int in
                            guard let chunk = try handle.read(upToCount: Int(count)), !chunk.isEmpty else { return 0 }
                            cursor.decoder.feed(chunk) { [self] line in
                                if let record = Self.record(from: line), latest == nil || record.date > latest!.date { latest = record }
                            }
                            return chunk.count
                        }
                        guard consumed > 0 else { break }
                        cursor.offset += UInt64(consumed)
                    }
                }
                cursors[path] = cursor
            } catch { hadReadError = true }
        }
        cursors = cursors.filter { discovered.contains($0.key) }
        lastError = readableRoots == 0 ? "未找到 Codex 会话日志" : hadReadError ? "部分 Codex 日志暂不可读" : nil
        if latest != previous, let latest, let cacheURL, let data = try? JSONEncoder().encode(latest) {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path)
        }
    }
}

public enum CodexStatusReader {
    public static func read(database: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/thread_history_1.sqlite")) -> MetricValue {
        read(database: database, openRollouts: liveRolloutPaths)
    }

    package static func read(database: URL, openRollouts: () -> Set<String>?) -> MetricValue {
        let unavailable = MetricValue("Codex\n不可用", "fixed")
        guard let history = openReadOnly(database) else { return unavailable }
        defer { sqlite3_close(history) }
        let stateURL = database.deletingLastPathComponent().appendingPathComponent("state_5.sqlite")
        guard let state = openReadOnly(stateURL) else { return unavailable }
        defer { sqlite3_close(state) }

        var threads: OpaquePointer?
        guard sqlite3_prepare_v2(state, "SELECT id, rollout_path FROM threads WHERE archived = 0", -1, &threads, nil) == SQLITE_OK else {
            return unavailable
        }
        defer { sqlite3_finalize(threads) }

        // Choose the latest turn before checking its status, so unfinished rows from older turns are ignored.
        let sql = """
        SELECT (SELECT item_json FROM thread_items i WHERE i.thread_id=t.thread_id AND i.turn_id=t.turn_id
          AND i.item_type='agentMessage' ORDER BY rollout_ordinal DESC LIMIT 1)
        FROM (
          SELECT thread_id, turn_id, status, completed_at FROM thread_turns
          WHERE thread_id = ? ORDER BY rollout_ordinal DESC LIMIT 1
        ) t WHERE lower(t.status) IN ('inprogress','in_progress','running') AND t.completed_at IS NULL
        """
        var latestTurn: OpaquePointer?
        guard sqlite3_prepare_v2(history, sql, -1, &latestTurn, nil) == SQLITE_OK else { return unavailable }
        defer { sqlite3_finalize(latestTurn) }
        guard let live = openRollouts() else { return unavailable }
        let liveFilenames = Set(live.map { ($0 as NSString).lastPathComponent })
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        var countedPaths = Set<String>()
        var running = 0, waiting = 0
        while true {
            let threadResult = sqlite3_step(threads)
            if threadResult == SQLITE_DONE { break }
            guard threadResult == SQLITE_ROW,
                  let id = sqlite3_column_text(threads, 0),
                  let path = sqlite3_column_text(threads, 1) else { return unavailable }
            let rollout = String(cString: path)
            let filename = (rollout as NSString).lastPathComponent
            guard liveFilenames.contains(filename) else { continue }
            let openPath = live.contains(rollout) ? rollout : URL(fileURLWithPath: rollout).resolvingSymlinksInPath().path
            guard live.contains(openPath), countedPaths.insert(openPath).inserted else { continue }

            // After a rollout changes IDs the previous history stays indexed under the original thread ID.
            let stem = filename.dropLast(".jsonl".count)
            let suffix = stem.suffix(37)
            let rolloutID = String(suffix.dropFirst())
            let historyID = suffix.first == "_" && UUID(uuidString: rolloutID) != nil ? rolloutID : String(cString: id)
            guard sqlite3_bind_text(latestTurn, 1, historyID, -1, transient) == SQLITE_OK else { return unavailable }
            defer { sqlite3_reset(latestTurn) }
            let turnResult = sqlite3_step(latestTurn)
            if turnResult == SQLITE_DONE { continue }
            guard turnResult == SQLITE_ROW else { return unavailable }
            running += 1
            if let bytes = sqlite3_column_text(latestTurn, 0) {
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(latestTurn, 0)))
                if let item = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   item["phase"] as? String == "final_answer" { waiting += 1 }
            }
        }
        if waiting > 0 { return .init("Codex\n待确认 \(waiting)", "attention") }
        return .init(running > 0 ? "Codex\n忙 \(running)" : "Codex\n就绪")
    }

    private static func openReadOnly(_ url: URL) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 200)
        return db
    }

    private static func liveRolloutPaths() -> Set<String>? {
        let user = geteuid()
        let needed = proc_listpids(UInt32(PROC_UID_ONLY), user, nil, 0)
        guard needed > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(needed) / MemoryLayout<pid_t>.stride + 128)
        let bytes = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_UID_ONLY), user, $0.baseAddress, Int32($0.count)) }
        guard bytes > 0, Int(bytes) < pids.count * MemoryLayout<pid_t>.stride else { return nil }

        var paths = Set<String>()
        var name = [CChar](repeating: 0, count: 32)
        for pid in pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride) where pid > 0 {
            let length = name.withUnsafeMutableBytes { proc_name(pid, $0.baseAddress, UInt32($0.count)) }
            guard length > 0, String(cString: name) == "codex" else { continue }

            // Only inspect open file descriptors for this user's Codex processes.
            errno = 0
            let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            if needed <= 0 {
                if errno == 0 || errno == ESRCH { continue }
                return nil
            }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / MemoryLayout<proc_fdinfo>.stride + 32)
            errno = 0
            let bytes = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
            if bytes <= 0 {
                if errno == 0 || errno == ESRCH { continue }
                return nil
            }
            guard Int(bytes) < fds.count * MemoryLayout<proc_fdinfo>.stride else { return nil }
            for fd in fds.prefix(Int(bytes) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var info = vnode_fdinfowithpath()
                let size = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout<vnode_fdinfowithpath>.size))
                guard size == MemoryLayout<vnode_fdinfowithpath>.size else {
                    if errno == EPERM || errno == EACCES { return nil }
                    continue
                }
                guard info.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
                let path = withUnsafeBytes(of: &info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                if path.hasSuffix(".jsonl") { paths.insert(path) }
            }
        }
        return paths
    }
}
