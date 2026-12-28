import Foundation

// MARK: - Library media cache
//
// Scoped two-level (memory + protected disk) LRU for Library bytes: decoded
// thumbnails, video poster frames and bounded original downloads. It removes
// duplicate downloads and decodes by sharing one in-flight load per key,
// cancels a load when every caller has gone, drops a stale entry when the
// host reports a different validator or a missing file, and never publishes
// a result that finished after its scope was invalidated.

enum LibraryMediaVariant: String, Codable, Sendable { case original, thumbnail, poster }

struct LibraryMediaCacheKey: Hashable, Codable, Sendable {
    let scope: String
    let artifact: String
    let variant: LibraryMediaVariant

    init(scope: String, artifact: String, variant: LibraryMediaVariant) {
        self.scope = scope
        self.artifact = artifact
        self.variant = variant
    }

    init(_ id: ArtifactIdentifier, variant: LibraryMediaVariant) {
        self.init(scope: id.scope, artifact: id.rawValue, variant: variant)
    }

    var fileStem: String { LibraryDigest.hex(scope + "|" + artifact + "|" + variant.rawValue, length: 40) }
}

/// Host evidence of a file revision: `/api/fs/stat` stamp and/or byte size.
struct LibraryMediaValidator: Codable, Equatable, Sendable {
    var etag: String?
    var size: Int?

    /// Validators agree unless a comparable field differs.
    func agrees(with other: Self) -> Bool {
        if let a = etag, let b = other.etag, a != b { return false }
        if let a = size, let b = other.size, a != b { return false }
        return true
    }

    /// `/api/fs/stat` → `{path, size, stamp, mtimeMs?}`.
    static func stat(_ data: Data) throws -> Self {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["error"] == nil || object["error"] is NSNull else { throw LibraryReadError.failed }
        let stamp = (object["stamp"] as? String) ?? (object["stamp"] as? NSNumber)?.stringValue
        let size = (object["size"] as? NSNumber)?.intValue
        guard stamp != nil || size != nil else { throw LibraryReadError.failed }
        return Self(etag: stamp, size: size)
    }
}

enum LibraryMediaFetch: Sendable {
    case bytes(Data, LibraryMediaValidator?)
    /// The host reported the file absent (404) or moved.
    case missing
}

enum LibraryMediaCacheError: Error, Equatable {
    case missing, tooLarge, invalidated
}

actor LibraryMediaCache {
    static let shared = LibraryMediaCache(directory: FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("CocoLibraryMedia", isDirectory: true))

    struct Statistics: Equatable, Sendable {
        let memoryEntries: Int
        let memoryBytes: Int
        let diskEntries: Int
        let diskBytes: Int
        let loads: Int
        let inFlight: Int
    }

    private struct Entry {
        let data: Data
        let validator: LibraryMediaValidator?
        var tick: UInt64
    }

    private struct DiskEntry: Codable {
        let key: LibraryMediaCacheKey
        let bytes: Int
        let validator: LibraryMediaValidator?
        var tick: UInt64
    }

    private final class Flight {
        let id = UUID()
        let generation: Int
        var waiters = 0
        var task: Task<Data, Error>?
        init(generation: Int) { self.generation = generation }
    }

    let directory: URL?
    let memoryLimit: Int
    let memoryCountLimit: Int
    let diskLimit: Int
    let maxEntryBytes: Int

    private var memory: [LibraryMediaCacheKey: Entry] = [:]
    private var memoryBytes = 0
    private var disk: [LibraryMediaCacheKey: DiskEntry] = [:]
    private var diskBytes = 0
    private var diskLoaded = false
    private var flights: [LibraryMediaCacheKey: Flight] = [:]
    private var generations: [String: Int] = [:]
    private var tick: UInt64 = 0
    private var loads = 0

    init(directory: URL?, memoryLimit: Int = 32 << 20, memoryCountLimit: Int = 256,
         diskLimit: Int = 256 << 20, maxEntryBytes: Int = 24_000_000) {
        self.directory = directory
        self.memoryLimit = memoryLimit
        self.memoryCountLimit = memoryCountLimit
        self.diskLimit = diskLimit
        self.maxEntryBytes = maxEntryBytes
    }

    // MARK: Lookup

    /// Cached bytes only; never starts a load.
    func cached(_ key: LibraryMediaCacheKey, expected: LibraryMediaValidator? = nil) -> Data? {
        lookup(key, expected: expected)
    }

    /// Returns cached bytes when they agree with `expected`, joins an existing
    /// load for the same key, or starts exactly one load.
    func data(for key: LibraryMediaCacheKey, expected: LibraryMediaValidator? = nil,
              load: @escaping @Sendable () async throws -> LibraryMediaFetch) async throws -> Data {
        try Task.checkCancellation()
        if let hit = lookup(key, expected: expected) { return hit }
        let flight: Flight
        if let existing = flights[key] {
            flight = existing
        } else {
            flight = Flight(generation: generations[key.scope, default: 0])
            let id = flight.id
            loads += 1
            flight.task = Task {
                do {
                    let fetched = try await load()
                    try Task.checkCancellation()
                    return try self.finish(key, id: id, fetched: fetched)
                } catch {
                    self.abandon(key, id: id)
                    throw error
                }
            }
            flights[key] = flight
        }
        flight.waiters += 1
        let id = flight.id
        guard let task = flight.task else { throw LibraryMediaCacheError.invalidated }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.leave(key, id: id) }
        }
        try Task.checkCancellation()
        return result
    }

    private func lookup(_ key: LibraryMediaCacheKey, expected: LibraryMediaValidator?) -> Data? {
        if var entry = memory[key] {
            if let expected, let stored = entry.validator, !stored.agrees(with: expected) {
                evict(key)
                return nil
            }
            entry.tick = nextTick()
            memory[key] = entry
            touchDisk(key)
            return entry.data
        }
        loadDiskIndex()
        guard let meta = disk[key] else { return nil }
        if let expected, let stored = meta.validator, !stored.agrees(with: expected) {
            evict(key)
            return nil
        }
        guard let url = fileURL(key, ext: "bin"), let data = try? Data(contentsOf: url),
              data.count == meta.bytes else {
            evict(key)
            return nil
        }
        touchDisk(key)
        storeMemory(key, data: data, validator: meta.validator)
        return data
    }

    // MARK: Completion

    private func finish(_ key: LibraryMediaCacheKey, id: UUID, fetched: LibraryMediaFetch) throws -> Data {
        let flight = flights[key]
        if flight?.id == id { flights[key] = nil }
        guard let flight, flight.id == id, flight.generation == generations[key.scope, default: 0] else {
            throw LibraryMediaCacheError.invalidated
        }
        switch fetched {
        case .missing:
            evict(key)
            throw LibraryMediaCacheError.missing
        case let .bytes(data, validator):
            guard data.count <= maxEntryBytes else { throw LibraryMediaCacheError.tooLarge }
            storeMemory(key, data: data, validator: validator)
            storeDisk(key, data: data, validator: validator)
            return data
        }
    }

    private func abandon(_ key: LibraryMediaCacheKey, id: UUID) {
        if flights[key]?.id == id { flights[key] = nil }
    }

    private func leave(_ key: LibraryMediaCacheKey, id: UUID) {
        guard let flight = flights[key], flight.id == id else { return }
        flight.waiters -= 1
        if flight.waiters <= 0 {
            flight.task?.cancel()
            flights[key] = nil
        }
    }

    // MARK: Invalidation

    /// Profile/server switch or sign-out: cancel loads, drop memory, and
    /// fence late results. Disk data stays isolated under its own scope unless
    /// `removingDisk` is set.
    func invalidate(scope: String, removingDisk: Bool = false) {
        generations[scope, default: 0] += 1
        for (key, flight) in flights where key.scope == scope {
            flight.task?.cancel()
            flights[key] = nil
        }
        for key in memory.keys where key.scope == scope { dropMemory(key) }
        guard removingDisk else { return }
        loadDiskIndex()
        for key in disk.keys where key.scope == scope { dropDisk(key) }
        if let directory { try? FileManager.default.removeItem(at: directory.appendingPathComponent(scope)) }
    }

    /// Drops one artifact's cached variants (file changed or deleted).
    func evictArtifact(_ id: ArtifactIdentifier) {
        for variant in [LibraryMediaVariant.original, .thumbnail, .poster] {
            evict(LibraryMediaCacheKey(id, variant: variant))
        }
    }

    /// Memory warning: decoded bytes only; disk remains.
    func purgeMemory() {
        memory = [:]
        memoryBytes = 0
    }

    func statistics() -> Statistics {
        loadDiskIndex()
        return Statistics(memoryEntries: memory.count, memoryBytes: memoryBytes, diskEntries: disk.count,
                          diskBytes: diskBytes, loads: loads, inFlight: flights.count)
    }

    // MARK: Storage

    private func nextTick() -> UInt64 { tick += 1; return tick }

    private func evict(_ key: LibraryMediaCacheKey) {
        dropMemory(key)
        loadDiskIndex()
        dropDisk(key)
    }

    private func dropMemory(_ key: LibraryMediaCacheKey) {
        if let old = memory.removeValue(forKey: key) { memoryBytes -= old.data.count }
    }

    private func dropDisk(_ key: LibraryMediaCacheKey) {
        guard let old = disk.removeValue(forKey: key) else { return }
        diskBytes -= old.bytes
        if let bin = fileURL(key, ext: "bin") { try? FileManager.default.removeItem(at: bin) }
        if let meta = fileURL(key, ext: "json") { try? FileManager.default.removeItem(at: meta) }
    }

    private func storeMemory(_ key: LibraryMediaCacheKey, data: Data, validator: LibraryMediaValidator?) {
        // Admit at most half the budget per entry so one item cannot flush all.
        guard data.count <= memoryLimit / 2 else { dropMemory(key); return }
        dropMemory(key)
        memory[key] = Entry(data: data, validator: validator, tick: nextTick())
        memoryBytes += data.count
        while memoryBytes > memoryLimit || memory.count > memoryCountLimit,
              let oldest = memory.min(by: { $0.value.tick < $1.value.tick })?.key {
            dropMemory(oldest)
        }
    }

    private func storeDisk(_ key: LibraryMediaCacheKey, data: Data, validator: LibraryMediaValidator?) {
        guard let directory, data.count <= diskLimit / 2 else { return }
        loadDiskIndex()
        dropDisk(key)
        let folder = directory.appendingPathComponent(key.scope, isDirectory: true)
        let entry = DiskEntry(key: key, bytes: data.count, validator: validator, tick: nextTick())
        do {
            try LibraryProtectedDirectory.prepare(directory)
            try LibraryProtectedDirectory.prepare(folder)
            guard let bin = fileURL(key, ext: "bin"), let meta = fileURL(key, ext: "json") else { return }
            try data.write(to: bin, options: [.atomic, .completeFileProtection])
            try JSONEncoder().encode(entry).write(to: meta, options: [.atomic, .completeFileProtection])
        } catch {
            return
        }
        disk[key] = entry
        diskBytes += data.count
        while diskBytes > diskLimit, let oldest = disk.min(by: { $0.value.tick < $1.value.tick })?.key {
            dropDisk(oldest)
        }
    }

    private func touchDisk(_ key: LibraryMediaCacheKey) {
        guard var entry = disk[key] else { return }
        entry.tick = nextTick()
        disk[key] = entry
        if let meta = fileURL(key, ext: "json"), let data = try? JSONEncoder().encode(entry) {
            try? data.write(to: meta, options: [.atomic, .completeFileProtection])
        }
    }

    private func fileURL(_ key: LibraryMediaCacheKey, ext: String) -> URL? {
        directory?.appendingPathComponent(key.scope, isDirectory: true)
            .appendingPathComponent(key.fileStem + "." + ext, isDirectory: false)
    }

    /// Rebuilds the disk index from sidecars once per process. Unreadable or
    /// inconsistent entries (for example while the device is locked) are
    /// skipped, never trusted.
    private func loadDiskIndex() {
        guard !diskLoaded, let directory else { return }
        diskLoaded = true
        let manager = FileManager.default
        guard let scopes = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for folder in scopes {
            guard let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { continue }
            for meta in files where meta.pathExtension == "json" {
                guard let data = try? Data(contentsOf: meta),
                      let entry = try? JSONDecoder().decode(DiskEntry.self, from: data),
                      entry.key.scope == folder.lastPathComponent,
                      meta.deletingPathExtension().lastPathComponent == entry.key.fileStem else { continue }
                disk[entry.key] = entry
                diskBytes += entry.bytes
                tick = max(tick, entry.tick)
            }
        }
    }
}
