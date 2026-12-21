import Foundation

// MARK: Conditions and budgets

enum Thermal: Int, Codable, Comparable, Sendable {
    case nominal, fair, serious, critical
    static func < (a: Thermal, b: Thermal) -> Bool { a.rawValue < b.rawValue }
}

enum SceneState: Sendable { case foreground, background }

/// What the OS granted for background execution. `none` is the default and the only value
/// that is qualified in Phase 0.
enum BackgroundGrant: Sendable, Equatable {
    case none
    case continued(gpu: Bool)
}

struct SystemConditions: Sendable {
    var thermal: Thermal = .nominal
    var lowPower = false
    var scene: SceneState = .foreground
    var grant: BackgroundGrant = .none
    /// Models `os_proc_available_memory()`: bytes before the dirty-memory limit.
    var osAvailableMemory = Int.max
}

let MiB = 1 << 20

/// Provisional, conservative budgets keyed by RAM class (not by marketing model).
/// Sources and derivation are in docs/research/mobile-resource-budgets.md.
struct TierBudget: Sendable {
    let name: String
    let physicalMemory: Int
    /// Ceiling for this process's summed reservations plus caches.
    let footprintCeiling: Int
    /// Reserved for the interactive session so a job can never starve the editor.
    let interactiveReserve: Int
    let cacheCeiling: Int
    let maxHeavyJobs: Int

    static let tiers: [TierBudget] = [
        TierBudget(name: "ram6", physicalMemory: 6 << 30, footprintCeiling: 1400 * MiB,
                   interactiveReserve: 500 * MiB, cacheCeiling: 300 * MiB, maxHeavyJobs: 1),
        TierBudget(name: "ram8", physicalMemory: 8 << 30, footprintCeiling: 2200 * MiB,
                   interactiveReserve: 700 * MiB, cacheCeiling: 500 * MiB, maxHeavyJobs: 1),
        TierBudget(name: "ram12plus", physicalMemory: 12 << 30, footprintCeiling: 3500 * MiB,
                   interactiveReserve: 1000 * MiB, cacheCeiling: 900 * MiB, maxHeavyJobs: 2),
    ]

    /// Largest tier whose physical memory does not exceed the device's; unknown small devices
    /// get the smallest tier.
    static func tier(forPhysicalMemory bytes: Int) -> TierBudget {
        tiers.last { $0.physicalMemory <= bytes } ?? tiers[0]
    }
}

// MARK: Jobs

enum JobKind: String, Codable, CaseIterable, Sendable {
    case interactive, export, importOriginals, derive, analysis, prefetch
    var speculative: Bool { self == .analysis || self == .prefetch }
    var usesGPU: Bool { self == .interactive || self == .export || self == .derive }
    var heavy: Bool { self == .export || self == .derive || self == .importOriginals }
}

struct JobItem: Codable, Sendable, Equatable {
    var id: String
    var width: Int
    var height: Int
    /// Strip/tile rendering: output is still full resolution, but only a bounded tile of
    /// half-float intermediates is resident.
    var tiled = false
    static let tileWorkingSet = 256 * MiB
    /// Untiled: full-resolution half-float RGBA source, intermediate and output.
    /// Tiled: 16-bit decoded source plus 8-bit RGBA output plus one tile working set.
    var peakBytes: Int { tiled ? width * height * 6 + Self.tileWorkingSet : width * height * 8 * 3 }
}

struct JobSpec: Codable, Sendable {
    var id: String
    var kind: JobKind
    var items: [JobItem]
    var peakBytes: Int { items.map(\.peakBytes).max() ?? 0 }
}

enum JobState: Codable, Equatable, Sendable {
    case queued
    case running
    case suspended(SuspendReason)
    case completed
    case failed(String)
    case cancelled
}

enum SuspendReason: String, Codable, Sendable {
    case needsForeground, thermal, backgroundExpired, interrupted
}

enum ItemState: Codable, Equatable, Sendable {
    case pending, done(width: Int, height: Int), failed(String)
}

struct StateError: Error, Equatable { let from: JobState; let to: JobState }

extension JobState {
    var terminal: Bool {
        switch self { case .completed, .failed, .cancelled: true; default: false }
    }
    func canMove(to next: JobState) -> Bool {
        switch (self, next) {
        case (.queued, .running), (.queued, .cancelled), (.queued, .failed): true
        case (.running, .suspended), (.running, .completed), (.running, .failed),
             (.running, .cancelled): true
        case (.suspended, .queued), (.suspended, .cancelled), (.suspended, .failed): true
        default: false
        }
    }
}

// MARK: Admission

enum AdmissionDecision: Equatable, Sendable {
    case admit
    case deferred(DeferReason)
    /// Never degraded to a smaller output; reported as unsupported on this tier.
    case rejected(RejectReason)
}
enum DeferReason: String, Sendable { case speculativeUnderPressure, thermal, needsForeground, concurrency, memory }
enum RejectReason: String, Sendable { case itemExceedsTierBudget }

struct AdmissionPolicy: Sendable {
    let budget: TierBudget

    func maxHeavy(_ c: SystemConditions) -> Int {
        c.thermal >= .serious || c.lowPower ? 1 : budget.maxHeavyJobs
    }

    func decide(_ job: JobSpec, conditions c: SystemConditions, reserved: Int,
                runningHeavy: Int) -> AdmissionDecision {
        let peak = job.peakBytes
        if peak > budget.footprintCeiling - budget.interactiveReserve {
            return .rejected(.itemExceedsTierBudget)
        }
        if job.kind.speculative && (c.lowPower || c.thermal >= .fair || c.scene == .background) {
            return .deferred(.speculativeUnderPressure)
        }
        if c.thermal == .critical && job.kind != .interactive { return .deferred(.thermal) }
        if c.scene == .background {
            switch c.grant {
            case .none: return .deferred(.needsForeground)
            case .continued(let gpu):
                if job.kind.usesGPU && !gpu { return .deferred(.needsForeground) }
            }
        }
        if job.kind == .interactive { return .admit }
        if job.kind.heavy && runningHeavy >= maxHeavy(c) { return .deferred(.concurrency) }
        let headroom = Int(Double(c.osAvailableMemory) * 0.75)
        let free = budget.footprintCeiling - budget.interactiveReserve - reserved
        if peak > free || peak > headroom { return .deferred(.memory) }
        return .admit
    }
}

// MARK: Cache accounting and eviction

enum CacheClass: Int, Sendable, CaseIterable {
    // Evicted first to last.
    case prefetch, analysis, derivedThumbnail, renderIntermediate, activeFrame
}

struct CacheLedger: Sendable {
    private(set) var entries: [(id: String, cls: CacheClass, bytes: Int)] = []
    var total: Int { entries.reduce(0) { $0 + $1.bytes } }
    mutating func add(_ id: String, _ cls: CacheClass, bytes: Int) { entries.append((id, cls, bytes)) }

    /// Frees at least `bytes` (or everything evictable) in class order. The active frame is
    /// never evicted. Returns evicted ids in order.
    mutating func evict(toFree bytes: Int) -> [String] {
        var freed = 0, out: [String] = []
        for cls in CacheClass.allCases where cls != .activeFrame {
            for e in entries where e.cls == cls && freed < bytes {
                freed += e.bytes; out.append(e.id)
            }
        }
        entries.removeAll { out.contains($0.id) }
        return out
    }
    mutating func evictAllReclaimable() -> [String] { evict(toFree: Int.max) }
}

// MARK: File-backed journal

struct JobRecord: Codable, Sendable {
    var spec: JobSpec
    var state: JobState
    var items: [String: ItemState]
    var attempts = 0
}

struct JobJournal {
    let directory: URL
    var url: URL { directory.appendingPathComponent("jobs.json") }

    func load() throws -> [String: JobRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: JobRecord].self, from: Data(contentsOf: url))
    }
    /// Same-volume temp + atomic replace; the journal is never observed half written.
    func save(_ records: [String: JobRecord]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(records)
        try data.write(to: url, options: .atomic)
    }
}

// MARK: Executor (deterministic, single stepped)

protocol SessionCheckpointing { func checkpoint(reason: String) }

final class JobRunner {
    let policy: AdmissionPolicy
    let journal: JobJournal
    let outputs: URL
    let checkpointer: SessionCheckpointing
    private(set) var records: [String: JobRecord]
    var conditions = SystemConditions()
    private(set) var log: [String] = []
    /// Fake item cost in ticks; step() advances one tick. Items need `ticksPerItem` ticks to finish.
    var ticksPerItem = 2
    private var progress: [String: Int] = [:]

    init(policy: AdmissionPolicy, journalDirectory: URL, outputs: URL,
         checkpointer: SessionCheckpointing) throws {
        self.policy = policy; self.journal = JobJournal(directory: journalDirectory)
        self.outputs = outputs; self.checkpointer = checkpointer
        records = try journal.load()
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        try recover()
    }

    /// Relaunch: a persisted `running` job lost its process. Keep finished items, drop temp files.
    private func recover() throws {
        for (id, var r) in records where r.state == .running {
            r.state = .suspended(.interrupted); records[id] = r
            log.append("recover \(id): running -> suspended(interrupted)")
        }
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: outputs.path)) ?? [] where name.hasSuffix(".partial") {
            try fm.removeItem(at: outputs.appendingPathComponent(name))
            log.append("recover removed \(name)")
        }
        try journal.save(records)
    }

    func state(_ id: String) -> JobState? { records[id]?.state }
    func item(_ job: String, _ item: String) -> ItemState? { records[job]?.items[item] }

    private func move(_ id: String, to next: JobState) throws {
        guard var r = records[id] else { return }
        guard r.state.canMove(to: next) else { throw StateError(from: r.state, to: next) }
        r.state = next; records[id] = r
        log.append("\(id): -> \(next)")
        try journal.save(records)
    }

    func submit(_ spec: JobSpec) throws {
        records[spec.id] = JobRecord(spec: spec, state: .queued,
                                     items: Dictionary(uniqueKeysWithValues: spec.items.map { ($0.id, .pending) }))
        try journal.save(records)
    }

    func cancel(_ id: String) throws { try move(id, to: .cancelled) }

    private var reserved: Int {
        records.values.filter { $0.state == .running }.map(\.spec.peakBytes).reduce(0, +)
    }
    private var runningHeavy: Int {
        records.values.filter { $0.state == .running && $0.spec.kind.heavy }.count
    }

    /// Re-evaluates policy against current conditions: starts queued jobs, suspends running
    /// jobs at the next item boundary when no longer admissible, requeues recoverable ones.
    func reschedule() throws {
        let order = records.values.sorted { $0.spec.id < $1.spec.id }
        for r in order {
            let id = r.spec.id
            switch r.state {
            case .running:
                if progress[id, default: 0] == 0 {   // at an item boundary
                    if let reason = suspension(for: r.spec) {
                        checkpointer.checkpoint(reason: "suspend \(id)")
                        try move(id, to: .suspended(reason))
                    }
                }
            case .suspended where suspension(for: r.spec) == nil, .queued:
                if case .suspended = r.state { try move(id, to: .queued) }
                let others = reserved
                switch policy.decide(records[id]!.spec, conditions: conditions, reserved: others,
                                     runningHeavy: runningHeavy) {
                case .admit: try move(id, to: .running)
                case .deferred(let why): log.append("\(id): deferred \(why.rawValue)")
                case .rejected(let why): try move(id, to: .failed("unsupported: \(why.rawValue)"))
                }
            default: break
            }
        }
    }

    /// A running job must stop when its admission would now be denied for a non-capacity reason.
    private func suspension(for spec: JobSpec) -> SuspendReason? {
        let c = conditions
        if c.thermal == .critical && spec.kind != .interactive { return .thermal }
        if spec.kind.speculative && (c.lowPower || c.thermal >= .fair || c.scene == .background) { return .thermal }
        if c.scene == .background {
            switch c.grant {
            case .none: return .needsForeground
            case .continued(let gpu): if spec.kind.usesGPU && !gpu { return .needsForeground }
            }
        }
        return nil
    }

    /// Background grant expired: stop at once. The item in flight is discarded (partial removed),
    /// everything finished stays committed.
    func expireBackgroundGrant() throws {
        conditions.grant = .none
        for (id, r) in records where r.state == .running {
            progress[id] = 0
            try discardPartial(job: id)
            checkpointer.checkpoint(reason: "expiration \(id)")
            try move(id, to: .suspended(.backgroundExpired))
        }
    }

    private func discardPartial(job: String) throws {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: outputs.path)) ?? []
        where name.hasPrefix("\(job)-") && name.hasSuffix(".partial") {
            try fm.removeItem(at: outputs.appendingPathComponent(name))
        }
    }

    /// Advances every running job one tick; an item finishes after `ticksPerItem` ticks by
    /// writing `<job>-<item>.partial` then atomically renaming it.
    func step() throws {
        for (id, r) in records.sorted(by: { $0.key < $1.key }) where r.state == .running {
            guard let next = r.spec.items.first(where: { r.items[$0.id] == .pending }) else {
                try move(id, to: .completed); continue
            }
            let tick = progress[id, default: 0] + 1
            let partial = outputs.appendingPathComponent("\(id)-\(next.id).partial")
            if tick == 1 { try Data("\(next.width)x\(next.height)".utf8).write(to: partial) }
            if tick < ticksPerItem { progress[id] = tick; continue }
            progress[id] = 0
            try FileManager.default.moveItem(at: partial,
                to: outputs.appendingPathComponent("\(id)-\(next.id).out"))
            var rec = records[id]!
            rec.items[next.id] = .done(width: next.width, height: next.height)
            records[id] = rec
            try journal.save(records)
            if !rec.spec.items.contains(where: { rec.items[$0.id] == .pending }) {
                try move(id, to: .completed)
            } else {
                try reschedule()        // item boundary: conditions may have changed
            }
        }
    }
}
