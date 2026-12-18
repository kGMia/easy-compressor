import Foundation
import Synchronization

/// Never hold the state lock across Foundation process launch/status/termination calls.
/// The main actor only updates small state and sends POSIX signals; launch runs on a worker.
public final class EncodingControl: Sendable {
    private struct State {
        var pid: Int32?
        var launching = false
        var paused = false
        var cancelled = false
        var started = ProcessInfo.processInfo.systemUptime
        var pausedAt: Double?
        var pausedSeconds: Double = 0
        var resumeWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
        var cancelObservers: [UUID: @Sendable () -> Void] = [:]
    }
    private let state = Mutex(State())
    public init() {}
    func launch(_ process: Process, using start: (Process) throws -> Void = { try $0.run() }) throws {
        try beginLaunch()
        do { try start(process) }
        catch {
            failedLaunch()
            if isCancelled { throw CancellationError() }
            throw error
        }
        // A pause/cancel requested during run() is reconciled after launch completes.
        attach(process.isRunning ? process.processIdentifier : nil)
    }
    private func beginLaunch() throws {
        try state.withLock { s in
            guard !s.cancelled else { throw CancellationError() }
            guard !s.launching, s.pid == nil else { throw CompressorError.engine("同一操作不能同时启动两个引擎进程。") }
            s.launching = true
        }
    }
    private func failedLaunch() { state.withLock { $0.launching = false } }
    private func attach(_ identifier: Int32?) {
        state.withLock { s in
            s.launching = false; s.pid = identifier
            s.started = ProcessInfo.processInfo.systemUptime; s.pausedSeconds = 0
            s.pausedAt = s.paused ? s.started : nil
            // Serialize launch-time SIGSTOP with resume/cancel so a late stop cannot strand the child.
            guard let pid = identifier else { return }
            if s.cancelled { kill(pid, SIGCONT); kill(pid, SIGTERM) }
            else if s.paused { kill(pid, SIGSTOP) }
        }
    }
    func detach(terminating: Bool = false) {
        let pid: Int32? = state.withLock { s in
            let current = s.pid
            s.pid = nil
            return terminating ? current : nil
        }
        // Covers unexpected reader/parser failures as well as normal cancellation.
        if let pid { kill(pid, SIGCONT); kill(pid, SIGKILL) }
    }
    func observeCancel(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        let alreadyCancelled = state.withLock { s -> Bool in
            if s.cancelled { return true }
            s.cancelObservers[id] = handler
            return false
        }
        if alreadyCancelled { handler() }
        return id
    }
    func removeCancelObserver(_ id: UUID) {
        _ = state.withLock { $0.cancelObservers.removeValue(forKey: id) }
    }
    @discardableResult public func setPaused(_ value: Bool) -> Bool {
        let outcome: (succeeded: Bool, waiters: [CheckedContinuation<Void, any Error>]) = state.withLock { s in
            guard !s.cancelled else { return (false, []) }
            guard s.paused != value else { return (true, []) }
            if let pid = s.pid, kill(pid, value ? SIGSTOP : SIGCONT) != 0, errno != ESRCH { return (false, []) }
            let now = ProcessInfo.processInfo.systemUptime
            if value { s.pausedAt = now }
            else if let pausedAt = s.pausedAt { s.pausedSeconds += now - pausedAt; s.pausedAt = nil }
            s.paused = value
            if !value {
                let waiters = Array(s.resumeWaiters.values)
                s.resumeWaiters.removeAll()
                return (true, waiters)
            }
            return (true, [])
        }
        for waiter in outcome.waiters { waiter.resume() }
        return outcome.succeeded
    }
    public func cancel() {
        let effect: (pid: Int32?, waiters: [CheckedContinuation<Void, any Error>], observers: [@Sendable () -> Void]) = state.withLock { s in
            s.cancelled = true
            if let pausedAt = s.pausedAt { s.pausedSeconds += ProcessInfo.processInfo.systemUptime - pausedAt; s.pausedAt = nil }
            s.paused = false
            let waiters = Array(s.resumeWaiters.values)
            s.resumeWaiters.removeAll()
            let observers = Array(s.cancelObservers.values)
            s.cancelObservers.removeAll()
            return (s.pid, waiters, observers)
        }
        if let pid = effect.pid { kill(pid, SIGCONT); kill(pid, SIGTERM) }
        for waiter in effect.waiters { waiter.resume(throwing: CancellationError()) }
        for observer in effect.observers { observer() }
    }
    public var isPaused: Bool { state.withLock { $0.paused } }
    var isCancelled: Bool { state.withLock { $0.cancelled } }
    var activeSeconds: Double {
        state.withLock { s in
            max(0, (s.pausedAt ?? ProcessInfo.processInfo.systemUptime) - s.started - s.pausedSeconds)
        }
    }
    public func waitUntilResumed() async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let immediate: Result<Void, any Error>? = state.withLock { s in
                    if s.cancelled || Task.isCancelled { return .failure(CancellationError()) }
                    if !s.paused { return .success(()) }
                    s.resumeWaiters[id] = continuation
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            let waiter = state.withLock { $0.resumeWaiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
        try Task.checkCancellation()
        if isCancelled { throw CancellationError() }
    }
}

public struct PreparationProgress: Sendable {
    public var fraction: Double
    public var message: String
    public init(fraction: Double, message: String) { self.fraction = fraction; self.message = message }
}

public enum EstimateSampling: String, CaseIterable, Sendable {
    case quick = "快速试编码", representative = "多片段试编码"
    public func windows(duration: Double, fps: Double) -> (count: Int, length: Double) {
        if self == .quick { return (1, min(duration, min(2, 60 / max(1, fps)))) }
        return (duration < 12 ? 1 : 3, min(4, duration))
    }

    func trialWindows(plan: ResolvedPlan, settings: TranscodeSettings) -> [ResolvedQualityChunk] {
        let (count, length) = windows(duration: plan.duration, fps: plan.fps)
        let chunks = QualitySegment.resolveChunks(segments: settings.options.qualitySegments ?? [],
                                                  planStart: plan.start, planDuration: plan.duration, baseSettings: settings)
        // Give each sample its own time range. A 12 s clip can supply three distinct 4 s samples.
        let span = plan.duration / Double(count)
        var result: [ResolvedQualityChunk] = []
        for index in 0..<count {
            let left = plan.start + Double(index) * span
            let center = left + span / 2
            guard var window = chunks.first(where: { center >= $0.start && center < $0.start + $0.duration }) else { continue }
            let lower = max(left, window.start)
            let upper = min(left + span, window.start + window.duration)
            let size = min(length, upper - lower)
            guard size > 0 else { continue }
            window.start = max(lower, min(center - length / 2, upper - size))
            window.duration = size
            result.append(window)
        }
        return result
    }
}

/// Keep pixel loops and synchronous file I/O off the caller's actor, including Debug builds.
public enum BackgroundWork {
    public static func run<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .utility, operation: operation)
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

public struct EncodingProgress: Sendable, Equatable {
    public var fraction: Double
    public var fps: Double?
    public var speed: Double?
    public var eta: Double?
    public var elapsed: Double
    public var verifying = false
    public var preparation: String?
    public static func preparing(_ message: String) -> Self {
        Self(fraction: 0, elapsed: 0, preparation: message)
    }
    static func make(time: Double, frames: Double, elapsed: Double, duration: Double) -> Self {
        let speed = elapsed >= 1 && time > 0 ? time / elapsed : nil
        return Self(fraction: min(0.995, max(0, time / duration)),
                    fps: elapsed >= 1 && frames > 0 ? frames / elapsed : nil, speed: speed,
                    eta: speed.map { max(0, duration - time) / $0 }, elapsed: elapsed)
    }
}

/// A short active-time window follows scene complexity changes; pauses add no time.
/// The mutex only protects numeric samples, never process or file operations.
final class EncodingProgressTracker: Sendable {
    private struct State {
        var samples: [(elapsed: Double, time: Double, frames: Double)] = []
        var last = EncodingProgress(fraction: 0, elapsed: 0)
    }
    private let duration: Double
    private let state = Mutex(State())
    init(duration: Double) { self.duration = max(0.001, duration) }

    func updateSegment(time: Double, frames: Double, elapsed: Double, completed: Double,
                       total: Double, priorElapsed: Double) -> EncodingProgress {
        var stats = update(time: time, frames: frames, elapsed: elapsed)
        let position = completed + duration * stats.fraction
        stats.fraction = min(0.94, position / total * 0.94)
        stats.elapsed += priorElapsed
        stats.eta = stats.speed.map { max(0, total - position) / $0 }
        return stats
    }

    func update(time: Double, frames: Double, elapsed: Double) -> EncodingProgress {
        state.withLock { s in
            guard time.isFinite, frames.isFinite, elapsed.isFinite, time >= 0, frames >= 0, elapsed >= s.last.elapsed else { return s.last }
            let completed = max(s.samples.last?.time ?? 0, time)
            let frameCount = max(s.samples.last?.frames ?? 0, frames)
            var next = EncodingProgress(fraction: max(s.last.fraction, min(0.995, completed / duration)), elapsed: elapsed)
            // Don't let decoder/encoder startup skew the estimate for the whole encode.
            if frameCount > 0 || completed > 0 {
                if let previous = s.samples.last, elapsed - previous.elapsed < 0.2 { return s.last }
                s.samples.append((elapsed, completed, frameCount))
                while s.samples.count > 2 && s.samples[1].elapsed < elapsed - 8 { s.samples.removeFirst() }
                if let first = s.samples.first, elapsed - first.elapsed >= 1 {
                    let interval = elapsed - first.elapsed
                    let speed = (completed - first.time) / interval
                    next.fps = max(0, (frameCount - first.frames) / interval)
                    if speed > 0.0001 {
                        next.speed = speed
                        next.eta = max(0, duration - completed) / speed
                    }
                }
            }
            s.last = next
            return next
        }
    }
}

struct ProgressParser {
    private var pending = ""
    private var time: Double = 0
    private var frames: Double = 0
    mutating func consume(_ data: Data, emit: (Double, Double) -> Void) {
        pending += String(decoding: data, as: UTF8.self)
        while let newline = pending.firstIndex(of: "\n") {
            let line = String(pending[..<newline]); pending.removeSubrange(...newline)
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            if parts[0] == "out_time_us", let value = Double(parts[1]), value.isFinite, value >= 0 { time = value / 1_000_000 }
            if parts[0] == "frame", let value = Double(parts[1].trimmingCharacters(in: .whitespaces)), value.isFinite, value >= 0 { frames = value }
            if parts[0] == "progress" { emit(time, frames) }
        }
    }
}
