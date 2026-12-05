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

    nonisolated static let currentVersion = 1
    /// How long deleted tasks are kept before `TaskStore.purgeDeleted`
    /// erases them: long enough for undo and for the deletion to sync.
    public static let deletedRetention: TimeInterval = 30 * 86_400

    public let url: URL
    private let saveDelay: Duration
    private var pendingSave: Task<Void, Never>?
    /// Counts scheduled changes; `savedGeneration` is the newest of them
    /// known to be on disk. Different while a change waits to be written.
    private var generation = 0
    private var savedGeneration = 0

    /// Where files are written: off the main thread, one write at a time,
    /// in the order they were asked for. Shared with sync, whose state is
    /// written after the task file it depends on.
    public static let queue = DispatchQueue(label: "com.psachdeva.cookie.files", qos: .utility)

    /// The queue this file is written on: `queue` unless a test gives it
    /// its own.
    public let writeQueue: DispatchQueue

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

    public init(url: URL, saveDelay: Duration = .milliseconds(400), writeQueue: DispatchQueue = TaskFile.queue) {
        self.url = url
        self.saveDelay = saveDelay
        self.writeQueue = writeQueue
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

    /// Whether a change is waiting to be written.
    public var hasUnsavedChanges: Bool { generation != savedGeneration }

    /// Schedules a write of `tasks`, replacing any write still pending. The
    /// list is taken on the main actor when the delay is up, and encoded
    /// and written on `writeQueue`, so a large list never stalls the interface.
    public func scheduleSave(_ tasks: @escaping @MainActor () -> [TaskItem]) {
        guard canSave else { return }
        generation += 1
        pendingSave?.cancel()
        pendingSave = Task { [weak self, saveDelay] in
            try? await Task.sleep(for: saveDelay)
            guard !Task.isCancelled, let self else { return }
            self.startWrite(tasks)
        }
    }

    /// Whether a scheduled write is on `writeQueue` and not yet reported back.
    private var isWriting = false
    /// The list to write once the write on its way is done. Only the
    /// newest is kept, so a slow disk holds at most one write in flight and
    /// one waiting, never a snapshot per change.
    private var writeWhenDone: (@MainActor () -> [TaskItem])?
    /// Writes started from `scheduleSave`, for tests.
    private(set) var scheduledWrites = 0

    private func startWrite(_ tasks: @escaping @MainActor () -> [TaskItem]) {
        if isWriting {
            writeWhenDone = tasks
            return
        }
        guard let write = takeWrite(tasks()) else { return }
        isWriting = true
        scheduledWrites += 1
        writeQueue.async {
            let saved = write.perform()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.isWriting = false
                    self.finish(write, saved: saved)
                    // Taken only now, so it is the newest list; nil (and
                    // nothing written) if a flush already wrote it.
                    if let next = self.writeWhenDone {
                        self.writeWhenDone = nil
                        self.startWrite(next)
                    }
                }
            }
        }
    }

    /// A write of one snapshot of the list, made on the main actor and
    /// performed on `queue`.
    public struct Write: Sendable {
        let generation: Int
        let url: URL
        let tasks: [TaskItem]

        /// Encodes and writes the snapshot. Returns whether it worked.
        public func perform() -> Bool {
            TaskFile.write(tasks, to: url)
        }
    }

    /// The write that would bring the file up to date with `tasks`, or nil
    /// when nothing is waiting (or saving is off, see `canSave`). Cancels
    /// the scheduled write, which this one replaces. Hand the result of
    /// performing it to `finish(_:saved:)`.
    public func takeWrite(_ tasks: [TaskItem]) -> Write? {
        guard canSave, hasUnsavedChanges else { return nil }
        pendingSave?.cancel()
        pendingSave = nil
        return Write(generation: generation, url: url, tasks: tasks)
    }

    /// Records how a write went. A failed one leaves its change waiting,
    /// so the next flush tries again.
    public func finish(_ write: Write, saved: Bool) {
        if saved { savedGeneration = max(savedGeneration, write.generation) }
    }

    /// Writes now if a change is waiting, after any write already queued,
    /// and waits for it. Used at quit and on the way to the background.
    /// Returns whether the file on disk now holds `tasks`: true when there
    /// was nothing to write, false when saving is off.
    @discardableResult
    public func flush(_ tasks: [TaskItem]) -> Bool {
        guard canSave else { return false }
        // Nil only when the newest change is known to be on disk. A write
        // still on its way isn't known yet, so it is written again here.
        guard let write = takeWrite(tasks) else { return true }
        let saved = writeQueue.sync { write.perform() }
        finish(write, saved: saved)
        return saved
    }

    /// Writes immediately, whether or not anything changed, and waits.
    /// Returns false when the write failed or saving is off.
    @discardableResult
    public func saveNow(_ tasks: [TaskItem]) -> Bool {
        pendingSave?.cancel()
        pendingSave = nil
        guard canSave else { return false }
        let write = Write(generation: generation, url: url, tasks: tasks)
        let saved = writeQueue.sync { write.perform() }
        finish(write, saved: saved)
        return saved
    }

    nonisolated static func write(_ tasks: [TaskItem], to url: URL) -> Bool {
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
