import Foundation

/// Fixed-capacity circular buffer with O(1) append and zero memory growth over time.
/// Designed to hold months of telemetry history within a strict < 0.5 MB memory budget.
public struct RingBuffer<Element: Sendable>: Sendable {
    public let capacity: Int
    private var storage: [Element?]
    private var writeIndex: Int = 0
    public private(set) var count: Int = 0

    public init(capacity: Int) {
        let safeCap = max(1, capacity)
        self.capacity = safeCap
        self.storage = Array(repeating: nil, count: safeCap)
    }

    public var isEmpty: Bool { count == 0 }
    public var isFull: Bool { count == capacity }

    public var latest: Element? {
        guard count > 0 else { return nil }
        let idx = (writeIndex - 1 + capacity) % capacity
        return storage[idx]
    }

    public mutating func append(_ element: Element) {
        storage[writeIndex] = element
        writeIndex = (writeIndex + 1) % capacity
        if count < capacity {
            count += 1
        }
    }

    public mutating func removeAll() {
        storage = Array(repeating: nil, count: capacity)
        writeIndex = 0
        count = 0
    }

    /// Returns elements in chronological order (oldest → newest).
    public func orderedElements() -> [Element] {
        guard count > 0 else { return [] }
        var result: [Element] = []
        result.reserveCapacity(count)
        let start = isFull ? writeIndex : 0
        for offset in 0..<count {
            let idx = (start + offset) % capacity
            if let value = storage[idx] {
                result.append(value)
            }
        }
        return result
    }

    /// Approximate heap footprint of this buffer's backing storage in bytes.
    public var estimatedMemoryBytes: Int {
        capacity * MemoryLayout<Element?>.stride
    }
}

/// A single timestamped telemetry point stored in `ThermalHistoryStore`.
public struct ThermalHistoryPoint: Sendable, Equatable {
    public let timestamp: TimeInterval
    public let value: Double

    public init(timestamp: TimeInterval, value: Double) {
        self.timestamp = timestamp
        self.value = value
    }
}

/// Well-known telemetry series keys stored in `ThermalHistoryStore`.
public enum HistorySeriesID {
    public static let primaryDieCelsius = "agg:primary"
    public static let cpuCelsius = "agg:cpu"
    public static let gpuCelsius = "agg:gpu"
    public static let cpuLoadPercent = "load:cpu"
    public static let gpuLoadPercent = "load:gpu"
    public static func fanActualRPM(_ index: Int) -> String { "fan:\(index):actual" }
    public static func fanTargetRPM(_ index: Int) -> String { "fan:\(index):target" }
}

/// Bounded multi-series ring-buffer history store.
/// Default cap: 32 series × 512 samples × 24 bytes ≈ 393 KB (< 0.5 MB hard ceiling).
public struct ThermalHistoryStore: Sendable {
    public let maxSeries: Int
    public let capacityPerSeries: Int
    private var series: [String: RingBuffer<ThermalHistoryPoint>] = [:]
    private var insertionOrder: [String] = []

    public init(maxSeries: Int = 32, capacityPerSeries: Int = 512) {
        self.maxSeries = max(1, maxSeries)
        self.capacityPerSeries = max(1, capacityPerSeries)
    }

    public var seriesCount: Int { series.count }

    /// Total estimated memory footprint across all allocated ring buffers in bytes.
    public var estimatedMemoryBytes: Int {
        series.values.reduce(0) { $0 + $1.estimatedMemoryBytes }
    }

    /// Hard upper bound on memory usage even when all `maxSeries` slots are populated.
    public var maxPossibleMemoryBytes: Int {
        maxSeries * capacityPerSeries * MemoryLayout<ThermalHistoryPoint?>.stride
    }

    public mutating func record(seriesID: String, value: Double, timestamp: TimeInterval) {
        guard value.isFinite else { return }

        if var existing = series[seriesID] {
            existing.append(ThermalHistoryPoint(timestamp: timestamp, value: value))
            series[seriesID] = existing
            return
        }

        // Enforce strict maxSeries bound so memory can never grow unboundedly.
        if series.count >= maxSeries {
            guard let oldestKey = insertionOrder.first else { return }
            insertionOrder.removeFirst()
            series.removeValue(forKey: oldestKey)
        }

        var buffer = RingBuffer<ThermalHistoryPoint>(capacity: capacityPerSeries)
        buffer.append(ThermalHistoryPoint(timestamp: timestamp, value: value))
        series[seriesID] = buffer
        insertionOrder.append(seriesID)
    }

    public func points(for seriesID: String) -> [ThermalHistoryPoint] {
        series[seriesID]?.orderedElements() ?? []
    }

    public func latest(for seriesID: String) -> ThermalHistoryPoint? {
        series[seriesID]?.latest
    }

    public mutating func removeAll() {
        series.removeAll(keepingCapacity: false)
        insertionOrder.removeAll(keepingCapacity: false)
    }
}
