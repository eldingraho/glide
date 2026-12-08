import Foundation
import os

enum Log {
    static let subsystem = "com.personal.glide"

    static let connection = Logger(subsystem: subsystem, category: "connection")
    static let input = Logger(subsystem: subsystem, category: "input")
    static let cursor = Logger(subsystem: subsystem, category: "cursor")
    static let layout = Logger(subsystem: subsystem, category: "layout")
    static let updater = Logger(subsystem: subsystem, category: "updater")
    static let displays = Logger(subsystem: subsystem, category: "displays")
}

struct CrossingLog {
    struct Entry: Codable, Equatable {
        var timestampMs: UInt64
        var direction: String
        var side: String
        var epoch: UInt32
        var reason: String
        var cursorHideCalls: Int
        var cursorReassertCalls: Int
        var driftEvents: Int

        init(
            timestampMs: UInt64,
            direction: String,
            side: String,
            epoch: UInt32,
            reason: String,
            cursorHideCalls: Int = 0,
            cursorReassertCalls: Int = 0,
            driftEvents: Int = 0
        ) {
            self.timestampMs = timestampMs
            self.direction = direction
            self.side = side
            self.epoch = epoch
            self.reason = reason
            self.cursorHideCalls = cursorHideCalls
            self.cursorReassertCalls = cursorReassertCalls
            self.driftEvents = driftEvents
        }
    }

    let capacity: Int
    private var storage: [Entry?]
    private var head = 0
    private(set) var count = 0

    init(capacity: Int = 50) {
        let clamped = max(0, capacity)
        self.capacity = clamped
        self.storage = Array(repeating: nil, count: clamped)
    }

    mutating func append(_ entry: Entry) {
        guard capacity > 0 else { return }
        if count < capacity {
            storage[(head + count) % capacity] = entry
            count += 1
        } else {
            storage[head] = entry
            head = (head + 1) % capacity
        }
    }

    mutating func recordDrift(epoch: UInt32) {
        guard count > 0 else { return }
        for offset in stride(from: count - 1, through: 0, by: -1) {
            let idx = (head + offset) % capacity
            if storage[idx]?.epoch == epoch {
                storage[idx]?.driftEvents += 1
                return
            }
        }
    }

    mutating func updateCursorCounts(epoch: UInt32, hideCalls: Int, reassertCalls: Int) {
        guard count > 0 else { return }
        for offset in stride(from: count - 1, through: 0, by: -1) {
            let idx = (head + offset) % capacity
            if storage[idx]?.epoch == epoch {
                storage[idx]?.cursorHideCalls = hideCalls
                storage[idx]?.cursorReassertCalls = reassertCalls
                return
            }
        }
    }

    var entries: [Entry] {
        guard count > 0 else { return [] }
        var result: [Entry] = []
        result.reserveCapacity(count)
        for offset in 0..<count {
            if let entry = storage[(head + offset) % capacity] {
                result.append(entry)
            }
        }
        return result
    }

    mutating func reset() {
        for idx in storage.indices {
            storage[idx] = nil
        }
        head = 0
        count = 0
    }
}
