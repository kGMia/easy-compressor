import Foundation

/// Session-only identity: never reuse a queue's persisted media info as a cache entry.
struct MediaFileStamp: Equatable, Sendable {
    let bytes: UInt64
    let modified: Date
    let created: Date
    let inode: UInt64
    let device: UInt64

    static func read(_ url: URL) -> Self? {
        guard url.isFileURL, let values = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path),
              values[.type] as? FileAttributeType == .typeRegular,
              let bytes = values[.size] as? NSNumber,
              let modified = values[.modificationDate] as? Date,
              let created = values[.creationDate] as? Date,
              let inode = values[.systemFileNumber] as? NSNumber,
              let device = values[.systemNumber] as? NSNumber else { return nil }
        return Self(bytes: bytes.uint64Value, modified: modified, created: created,
                    inode: inode.uint64Value, device: device.uint64Value)
    }
}

actor ProbeCache {
    static let shared = ProbeCache()
    struct Key: Hashable, Sendable {
        let source: URL
        let probe: URL
        let frameMetadata: Bool
    }
    private struct Entry {
        let sourceStamp: MediaFileStamp
        let toolStamp: MediaFileStamp
        let info: MediaInfo
        let inserted: TimeInterval
    }
    private var entries: [Key: Entry] = [:]
    private var order: [Key] = []
    private let capacity: Int
    init(capacity: Int = 64) { self.capacity = max(1, capacity) }

    func value(for key: Key, source: MediaFileStamp, tool: MediaFileStamp,
               now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> MediaInfo? {
        guard let entry = entries[key] else { return nil }
        guard entry.sourceStamp == source, entry.toolStamp == tool,
              now >= entry.inserted, now - entry.inserted < 300 else {
            entries[key] = nil; order.removeAll { $0 == key }; return nil
        }
        order.removeAll { $0 == key }; order.append(key)
        return entry.info
    }
    func insert(_ info: MediaInfo, for key: Key, source: MediaFileStamp, tool: MediaFileStamp,
                now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        entries[key] = Entry(sourceStamp: source, toolStamp: tool, info: info, inserted: now)
        order.removeAll { $0 == key }; order.append(key)
        while order.count > capacity { entries[order.removeFirst()] = nil }
    }
    func remove(_ key: Key) { entries[key] = nil; order.removeAll { $0 == key } }
}
