import Foundation

/// Saves and loads all tasks as one JSON file. Saves are coalesced so a burst
/// of changes (a drag, a quick run of entries) writes once, and each write is
/// atomic, so a crash mid-write leaves the previous file intact.
@MainActor
public final class TaskFile {
    /// On-disk shape. The version lets a later format migrate older files.
    struct Archive: Codable {
        var version: Int
        var tasks: [TaskItem]
    }

    static let currentVersion = 1
    /// How long deleted tasks are kept before `TaskStore.purgeDeleted`
    /// erases them: long enough for undo and for the deletion to sync.
    public static let deletedRetention: TimeInterval = 30 * 86_400

    public let url: URL
    private let saveDelay: Duration
    private var pendingSave: Task<Void, Never>?
    /// A change was scheduled and hasn't been written yet.
    private var dirty = false

    /// Why the task file couldn't be loaded as it is. While there is one,
    /// nothing is written: the file on disk is the only copy of what the
    /// app couldn't read, and writing would replace it.
    public enum LoadProblem: Equatable, Sendable {
        /// The file exists but couldn't be read (permissions, a disk error).
        case unreadable
        /// The file couldn't be parsed, and couldn't be moved aside either.
        case undecodable
        /// Written by a newer version of Cookie, whose fields this one would
        /// drop on saving.
        case newerVersion(Int)
    }

    /// Set by `load` when saving has to stay off for this run.
    public private(set) var loadProblem: LoadProblem?

    public init(url: URL, saveDelay: Duration = .milliseconds(400)) {
        self.url = url
        self.saveDelay = saveDelay
    }

    /// `~/Library/Application Support/Cookie/tasks.json`, or `tasks.json` in
    /// `COOKIE_DATA_DIR` when set, so development runs can use scratch data.
    public static func defaultURL() -> URL {
        if let dir = ProcessInfo.processInfo.environment["COOKIE_DATA_DIR"], !dir.isEmpty {
            return URL(filePath: dir, directoryHint: .isDirectory).appending(path: "tasks.json")
        }
        return URL.applicationSupportDirectory
            .appending(path: "Cookie", directoryHint: .isDirectory)
            .appending(path: "tasks.json")
    }

    /// Reads the saved tasks. A missing file is an empty list. A file that
    /// can't be parsed is moved aside (never overwritten) and the list
    /// starts empty, so its contents can still be recovered by hand. A file
    /// that can't be read at all, or can't be moved aside, or comes from a
    /// newer version, is left where it is and saving stays off for this
    /// run (`loadProblem`), so it can never be replaced by what this run
    /// holds.
    public func load(now: Date = .now) -> [TaskItem] {
        loadProblem = nil
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // Only a file that is really not there starts empty. A folder
            // that can't be entered also hides the file, but reading then
            // fails with a permission error instead.
            return []
        } catch {
            print("Cookie: could not read tasks: \(error)")
            loadProblem = .unreadable
            return []
        }
        let decoder = JSONDecoder.tasks
        if let header = try? decoder.decode(VersionHeader.self, from: data),
           header.version > Self.currentVersion {
            // Show what can be read, but never write it back.
            loadProblem = .newerVersion(header.version)
            return (try? decoder.decode(Archive.self, from: data).tasks) ?? []
        }
        do {
            return try decoder.decode(Archive.self, from: data).tasks
        } catch {
            print("Cookie: could not parse tasks: \(error)")
            let stamp = Int(now.timeIntervalSince1970)
            let tag = UUID().uuidString.prefix(8)
            let aside = url.deletingLastPathComponent().appending(path: "tasks-unreadable-\(stamp)-\(tag).json")
            do {
                try FileManager.default.moveItem(at: url, to: aside)
            } catch {
                print("Cookie: could not move the unreadable task file aside: \(error)")
                loadProblem = .undecodable
            }
            return []
        }
    }

    /// Whether writes are on: false after a load that found a problem.
    public var canSave: Bool { loadProblem == nil }

    /// Schedules a write of `tasks`, replacing any write still pending.
    public func scheduleSave(_ tasks: @escaping @MainActor () -> [TaskItem]) {
        guard canSave else { return }
        dirty = true
        pendingSave?.cancel()
        pendingSave = Task { [weak self, saveDelay] in
            try? await Task.sleep(for: saveDelay)
            guard !Task.isCancelled else { return }
            self?.flush(tasks())
        }
    }

    /// Writes now if a change is waiting, cancelling the pending write.
    /// Used at quit, on the way to the background, and by sync before it
    /// records what the server holds. Returns whether the file on disk now
    /// holds `tasks`: true when there was nothing to write.
    @discardableResult
    public func flush(_ tasks: [TaskItem]) -> Bool {
        guard dirty else { return canSave }
        return saveNow(tasks)
    }

    /// Writes immediately, whether or not anything changed, cancelling any
    /// pending write. Returns false when the write failed or saving is off.
    @discardableResult
    public func saveNow(_ tasks: [TaskItem]) -> Bool {
        pendingSave?.cancel()
        pendingSave = nil
        guard canSave else { return false }
        let saved = write(tasks)
        // A failed write stays dirty, so the next flush tries again.
        if saved { dirty = false }
        return saved
    }

    private func write(_ tasks: [TaskItem]) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let data = try JSONEncoder.tasks.encode(Archive(version: Self.currentVersion, tasks: tasks))
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            print("Cookie: could not save tasks: \(error)")
            return false
        }
    }

    /// Just the version, readable whatever the rest of the file holds.
    private struct VersionHeader: Decodable {
        var version: Int
    }
}

/// ISO 8601 with milliseconds: whole seconds would tie tasks completed in
/// the same second, and the completed section is ordered by that time.
/// Written by hand because the formatter truncates rather than rounds, so
/// .578 can come out as .577.
enum TaskDateFormat {
    private static let wholeSeconds = Date.ISO8601FormatStyle()
    private static let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    static func string(from date: Date) -> String {
        let milliseconds = (date.timeIntervalSinceReferenceDate * 1000).rounded()
        let seconds = (milliseconds / 1000).rounded(.down)
        let fraction = Int(milliseconds - seconds * 1000)
        let base = Date(timeIntervalSinceReferenceDate: seconds).formatted(wholeSeconds)
        return base.dropLast() + String(format: ".%03dZ", fraction)
    }

    static func date(from string: String) throws -> Date {
        try withFraction.parse(string)
    }
}

private extension JSONEncoder {
    static var tasks: JSONEncoder {
        let encoder = JSONEncoder()
        // Readable by hand, and stable so the file diffs cleanly.
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(TaskDateFormat.string(from: date))
        }
        return encoder
    }
}

private extension JSONDecoder {
    static var tasks: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            return try TaskDateFormat.date(from: text)
        }
        return decoder
    }
}
