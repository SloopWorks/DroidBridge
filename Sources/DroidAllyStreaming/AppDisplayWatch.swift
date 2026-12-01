import DroidAllyCore
import Foundation

/// Tracks an Android task, not frame color, frame rate, or package presence
/// alone. An idle app or a second instance on the phone is not a display move.
struct AppDisplayWatch {
    struct TaskID: Hashable {
        let user: Int32
        let id: Int32
    }

    struct Move: Equatable {
        let task: TaskID
        let display: Int32
    }

    struct Snapshot {
        let displays: Set<Int32>
        let placements: [TaskID: Set<Int32>]
        let drawnDisplays: Set<Int32>

        init?(_ output: String, package: String) {
            guard output.hasPrefix("ACTIVITY MANAGER ACTIVITIES (dumpsys activity activities)") else { return nil }
            var displays = Set<Int32>()
            var placements: [TaskID: Set<Int32>] = [:]
            var drawnDisplays = Set<Int32>()
            var current: Int32?
            var matchingActivity = false
            for line in output.split(whereSeparator: \.isNewline) {
                if line.hasPrefix("Display #") {
                    matchingActivity = false
                    current = Int32(line.dropFirst("Display #".count).prefix(while: \.isNumber))
                    if let current { displays.insert(current) }
                    continue
                }
                guard let current else { continue }
                let detail = line.drop(while: \.isWhitespace)
                if detail.hasPrefix("* Task{") { matchingActivity = false }
                if !detail.hasPrefix("* Hist") {
                    // This optional Android diagnostic is only meaningful within
                    // the exact activity record we just matched on this display.
                    if matchingActivity, detail.hasPrefix("mVisibleRequested="),
                       detail.split(whereSeparator: \.isWhitespace).contains("reportedDrawn=true") {
                        drawnDisplays.insert(current)
                    }
                    continue
                }
                matchingActivity = false
                guard let range = detail.range(of: #"^\* Hist\s+#[0-9]+: ActivityRecord\{"#, options: .regularExpression),
                      let end = detail[range.upperBound...].firstIndex(of: "}") else { continue }
                let fields = detail[range.upperBound..<end].split(whereSeparator: \.isWhitespace)
                guard fields.count == 4, fields[1].hasPrefix("u"), fields[3].hasPrefix("t"),
                      fields[2].hasPrefix(package + "/"),
                      let user = Int32(fields[1].dropFirst()), user >= 0,
                      let task = Int32(fields[3].dropFirst()), task >= 0 else { continue }
                placements[TaskID(user: user, id: task), default: []].insert(current)
                matchingActivity = true
            }
            guard !displays.isEmpty else { return nil }
            self.displays = displays
            self.placements = placements
            self.drawnDisplays = drawnDisplays
        }
    }

    private var ownedTasks = Set<TaskID>()
    var hasObservedOwnedTask: Bool { !ownedTasks.isEmpty }
    private(set) var candidate: Move?

    mutating func observe(_ snapshot: Snapshot?, ownedDisplay: Int32) -> Move? {
        guard let snapshot, snapshot.displays.contains(ownedDisplay) else { candidate = nil; return nil }
        let here = Set(snapshot.placements.filter { $0.value.contains(ownedDisplay) }.keys)
        if !here.isEmpty { ownedTasks = here; candidate = nil; return nil }
        let moves = ownedTasks.compactMap { task -> Move? in
            guard let displays = snapshot.placements[task], displays.count == 1, let display = displays.first else { return nil }
            return Move(task: task, display: display)
        }
        let next = moves.count == 1 ? moves.first : nil
        let confirmed = candidate == next ? next : nil
        candidate = next
        return confirmed
    }

    static func probe(adb: String, environment: [String: String], serial: String, package: String, timeout: TimeInterval = 2) async -> Snapshot? {
        // The session validates both inputs at admission. Ask Android to scope
        // the dump to this package and retain only task/display IDs in memory.
        guard let result = try? await ProcessRunner.run(adb, arguments: ["-s", serial, "shell", "dumpsys", "activity", "-p", package, "activities"], environment: environment, timeout: timeout),
              !Task.isCancelled else { return nil }
        return await Task.detached(priority: .utility) { Snapshot(result.output, package: package) }.value
    }

    struct LaunchReadiness: Sendable, Equatable {
        var display: Int32?
        var rendered = false
    }

    /// One reader per launch. Keep only complete candidate lines and the
    /// readiness facts as the owned supervisor appends to its log.
    actor LaunchLog {
        static let bytesPerPoll = 64 * 1024
        private static let maximumLineBytes = 64 * 1024
        private enum Escape {
            case text, introducer, osc, oscEscape
        }

        private let url: URL
        private let package: String
        private var offset: UInt64 = 0
        private var line: [UInt8] = []
        private var oversizedLine = false
        private var escape = Escape.text
        private var readiness = LaunchReadiness()
        private var ambiguousDisplay = false

        init(url: URL, package: String) {
            self.url = url
            self.package = package
        }

        func poll() throws -> LaunchReadiness {
            try Task.checkCancellation()
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: offset)
            let bytes = try handle.read(upToCount: Self.bytesPerPoll) ?? Data()
            offset += UInt64(bytes.count)
            for byte in bytes { consume(byte) }

            // Finish examining the buffered output before reporting a display
            // that may conflict with another complete receipt in the same log.
            return bytes.count < Self.bytesPerPoll ? readiness : LaunchReadiness()
        }

        private func consume(_ byte: UInt8) {
            // PTY logs use CRLF and other writers use LF. Discard a malformed
            // OSC at a line break so it cannot hide following diagnostics.
            if byte == 0x0a || byte == 0x0d {
                if escape == .introducer { append(0x1b) }
                escape = .text
                finishLine()
                return
            }
            // Strip the title sequence even when it falls inside a log line.
            // OSC ends at either BEL or ST (ESC followed by backslash).
            switch escape {
            case .text:
                if byte == 0x1b { escape = .introducer }
                else { append(byte) }
            case .introducer:
                if byte == 0x5d { escape = .osc }
                else {
                    append(0x1b)
                    escape = .text
                    consume(byte)
                }
            case .osc, .oscEscape:
                if byte == 0x07 || (escape == .oscEscape && byte == 0x5c) { escape = .text }
                else { escape = byte == 0x1b ? .oscEscape : .osc }
            }
        }

        private func append(_ byte: UInt8) {
            guard !oversizedLine else { return }
            if line.count == Self.maximumLineBytes {
                oversizedLine = true
                line.removeAll(keepingCapacity: true)
            } else { line.append(byte) }
        }

        private func finishLine() {
            defer {
                line.removeAll(keepingCapacity: true)
                oversizedLine = false
            }
            guard !oversizedLine, !line.isEmpty else { return }
            let text = String(decoding: line, as: UTF8.self)
            if !ambiguousDisplay, let display = AppDisplayWatch.displayReceipt(text, package: package) {
                if let previous = readiness.display, previous != display {
                    ambiguousDisplay = true
                    readiness.display = nil
                } else { readiness.display = display }
            }
            if !readiness.rendered, text.hasPrefix("INFO: Texture"),
               text.range(of: #"^INFO: Texture(?: \(VideoToolbox\))?: [0-9]+x[0-9]+$"#, options: .regularExpression) != nil {
                readiness.rendered = true
            }
        }
    }

    private static func displayReceipt(_ line: String, package: String) -> Int32? {
        guard line.hasPrefix("[server] INFO: Starting app "),
              let range = line.range(of: "[\(package)] on display ", options: .backwards),
              line.hasSuffix("...") else { return nil }
        let text = line[range.upperBound...].dropLast(3)
        guard text.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let display = Int32(text), display > 0 else { return nil }
        return display
    }
}
