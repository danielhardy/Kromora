import Foundation

var failures = 0
@MainActor func check(_ name: String, _ ok: @autoclosure () -> Bool, _ detail: String = "") {
    let pass = ok()
    if !pass { failures += 1 }
    print("\(pass ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
}

final class Recorder: SessionCheckpointing {
    var events: [String] = []
    func checkpoint(reason: String) { events.append(reason) }
}

let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("kromora-jobs-\(ProcessInfo.processInfo.processIdentifier)")
try? FileManager.default.removeItem(at: root)
defer { try? FileManager.default.removeItem(at: root) }
var n = 0
@MainActor func makeRunner(_ tier: TierBudget, dir: URL? = nil, rec: Recorder = Recorder()) throws -> (JobRunner, Recorder, URL) {
    n += 1
    let d = dir ?? root.appendingPathComponent("run\(n)")
    return (try JobRunner(policy: AdmissionPolicy(budget: tier), journalDirectory: d.appendingPathComponent("journal"),
                          outputs: d.appendingPathComponent("out"), checkpointer: rec), rec, d)
}
func exportJob(_ id: String, count: Int, mp: Int = 48, kind: JobKind = .export, tiled: Bool = false) -> JobSpec {
    // 4:3 sensor at the requested megapixels.
    let h = Int((Double(mp * 1_000_000) * 3 / 4).squareRoot()), w = h * 4 / 3
    return JobSpec(id: id, kind: kind, items: (1...count).map { JobItem(id: "i\($0)", width: w, height: h, tiled: tiled) })
}
@MainActor func runToQuiescence(_ r: JobRunner, max: Int = 200) throws {
    for _ in 0..<max { try r.reschedule(); try r.step() }
}
let small = TierBudget.tiers[0], mid = TierBudget.tiers[1], big = TierBudget.tiers[2]

// 1. Tier selection and cost model.
check("tier selection", TierBudget.tier(forPhysicalMemory: 4 << 30).name == "ram6" &&
      TierBudget.tier(forPhysicalMemory: 8 << 30).name == "ram8" &&
      TierBudget.tier(forPhysicalMemory: 16 << 30).name == "ram12plus")
let mp48 = exportJob("probe", count: 1, mp: 48).peakBytes / MiB
let mp100 = exportJob("probe", count: 1, mp: 100).peakBytes / MiB
print("INFO 48 MP peak \(mp48) MiB; 100 MP peak \(mp100) MiB")
print("INFO 48 MP tiled peak \(exportJob("probe", count: 1, mp: 48, tiled: true).peakBytes / MiB) MiB; 100 MP tiled peak \(exportJob("probe", count: 1, mp: 100, tiled: true).peakBytes / MiB) MiB")
for t in TierBudget.tiers {
    let p = AdmissionPolicy(budget: t)
    check("48MP untiled export on \(t.name) is \(t.name == "ram6" ? "rejected (needs tiling)" : "admitted")",
          p.decide(exportJob("a", count: 1, mp: 48), conditions: .init(), reserved: 0, runningHeavy: 0)
          == (t.name == "ram6" ? .rejected(.itemExceedsTierBudget) : .admit))
    check("48MP and 100MP tiled exports admitted on \(t.name) at full resolution",
          p.decide(exportJob("a", count: 1, mp: 100, tiled: true), conditions: .init(), reserved: 0, runningHeavy: 0) == .admit)
}
check("100MP export rejected, never downscaled, on ram6",
      AdmissionPolicy(budget: small).decide(exportJob("a", count: 1, mp: 100), conditions: .init(),
                                            reserved: 0, runningHeavy: 0) == .rejected(.itemExceedsTierBudget))
check("100MP export admitted on ram12plus",
      AdmissionPolicy(budget: big).decide(exportJob("a", count: 1, mp: 100), conditions: .init(),
                                          reserved: 0, runningHeavy: 0) == .admit)

// 2. Admission matrix.
do {
    let p = AdmissionPolicy(budget: mid)
    let e = exportJob("e", count: 1), a = exportJob("a", count: 1, kind: .analysis)
    var c = SystemConditions()
    check("heavy concurrency cap", p.decide(e, conditions: c, reserved: 0, runningHeavy: 1) == .deferred(.concurrency))
    check("memory reservation defers", p.decide(e, conditions: c, reserved: 1200 * MiB, runningHeavy: 0) == .deferred(.memory))
    c.osAvailableMemory = 300 * MiB
    check("OS available memory defers", p.decide(e, conditions: c, reserved: 0, runningHeavy: 0) == .deferred(.memory))
    c = .init(); c.lowPower = true
    check("low power defers analysis", p.decide(a, conditions: c, reserved: 0, runningHeavy: 0) == .deferred(.speculativeUnderPressure))
    check("low power keeps export", p.decide(e, conditions: c, reserved: 0, runningHeavy: 0) == .admit)
    c = .init(); c.thermal = .fair
    check("fair thermal defers analysis", p.decide(a, conditions: c, reserved: 0, runningHeavy: 0) == .deferred(.speculativeUnderPressure))
    c.thermal = .critical
    check("critical thermal defers export", p.decide(e, conditions: c, reserved: 0, runningHeavy: 0) == .deferred(.thermal))
    c = .init(); c.scene = .background
    check("background without grant defers export", p.decide(e, conditions: c, reserved: 0, runningHeavy: 0) == .deferred(.needsForeground))
    c.grant = .continued(gpu: false)
    check("background CPU-only grant defers GPU export", p.decide(e, conditions: c, reserved: 0, runningHeavy: 0) == .deferred(.needsForeground))
    check("background CPU-only grant admits import",
          p.decide(exportJob("i", count: 1, kind: .importOriginals), conditions: c, reserved: 0, runningHeavy: 0) == .admit)
    c.grant = .continued(gpu: true)
    check("background GPU grant admits export", p.decide(e, conditions: c, reserved: 0, runningHeavy: 0) == .admit)
    check("background never admits speculative work", p.decide(a, conditions: c, reserved: 0, runningHeavy: 0) == .deferred(.speculativeUnderPressure))
}

// 3. Cache eviction order and active frame protection.
do {
    var l = CacheLedger()
    l.add("active", .activeFrame, bytes: 100 * MiB)
    l.add("render", .renderIntermediate, bytes: 100 * MiB)
    l.add("thumb", .derivedThumbnail, bytes: 50 * MiB)
    l.add("prefetch", .prefetch, bytes: 80 * MiB)
    l.add("analysis", .analysis, bytes: 60 * MiB)
    check("eviction order is prefetch, analysis, thumbnails", l.evict(toFree: 150 * MiB) == ["prefetch", "analysis", "thumb"])
    let rest = l.evictAllReclaimable()
    check("memory warning keeps the active frame", rest == ["render"] && l.entries.map(\.id) == ["active"])
}

// 4. State machine legality.
do {
    check("legal transitions", JobState.queued.canMove(to: .running) && JobState.running.canMove(to: .suspended(.thermal)) &&
          JobState.suspended(.thermal).canMove(to: .queued))
    check("terminal states are final", !JobState.completed.canMove(to: .running) && !JobState.cancelled.canMove(to: .queued) &&
          !JobState.failed("x").canMove(to: .queued))
    check("cannot skip admission", !JobState.queued.canMove(to: .completed) && !JobState.suspended(.thermal).canMove(to: .running))
    let (r, _, _) = try makeRunner(mid)
    try r.submit(exportJob("j", count: 1)); try r.cancel("j")
    var threw = false
    do { try r.cancel("j") } catch is StateError { threw = true }
    check("illegal move throws", threw)
}

// 5. Foreground completion retains full resolution.
do {
    let (r, _, d) = try makeRunner(mid)
    try r.submit(exportJob("j", count: 4)); try runToQuiescence(r, max: 40)
    let outs = try FileManager.default.contentsOfDirectory(atPath: d.appendingPathComponent("out").path).filter { $0.hasSuffix(".out") }
    check("foreground export completes", r.state("j") == .completed && outs.count == 4)
    let spec = exportJob("j", count: 1).items[0]
    check("outputs are full resolution", r.item("j", "i1") == .done(width: spec.width, height: spec.height))
}

// 6. Fake expiration of a background grant: foreground fallback, no loss or duplication.
do {
    let (r, rec, d) = try makeRunner(big)
    r.conditions.scene = .background; r.conditions.grant = .continued(gpu: true)
    try r.submit(exportJob("j", count: 6))
    for _ in 0..<7 { try r.reschedule(); try r.step() }   // 3 items done, item 4 mid-flight
    let done = (1...6).filter { if case .done = r.item("j", "i\($0)") { true } else { false } }.count
    check("background grant runs work", done == 3, "done=\(done)")
    try r.expireBackgroundGrant()
    check("expiration suspends job with checkpoint", r.state("j") == .suspended(.backgroundExpired) && rec.events.contains("expiration j"))
    let partial = try FileManager.default.contentsOfDirectory(atPath: d.appendingPathComponent("out").path).filter { $0.hasSuffix(".partial") }
    check("expiration discards the in-flight partial", partial.isEmpty)
    try r.reschedule()
    check("background without grant does not restart", r.state("j") == .suspended(.backgroundExpired))
    r.conditions.scene = .foreground; try runToQuiescence(r, max: 40)
    let outs = try FileManager.default.contentsOfDirectory(atPath: d.appendingPathComponent("out").path).filter { $0.hasSuffix(".out") }.sorted()
    check("foreground fallback finishes remaining items exactly once", r.state("j") == .completed && outs.count == 6, outs.joined(separator: ","))
    let w = exportJob("j", count: 1).items[0]
    check("all outputs full resolution after fallback", (1...6).allSatisfy { r.item("j", "i\($0)") == .done(width: w.width, height: w.height) })
}

// 7. Background with no grant suspends at the next item boundary (the qualified default).
do {
    let (r, rec, _) = try makeRunner(mid)
    try r.submit(exportJob("j", count: 5))
    for _ in 0..<3 { try r.reschedule(); try r.step() }   // item 1 done, item 2 mid
    r.conditions.scene = .background
    try runToQuiescence(r, max: 6)
    check("no grant: suspended at boundary needing foreground", r.state("j") == .suspended(.needsForeground))
    let done = (1...5).filter { if case .done = r.item("j", "i\($0)") { true } else { false } }.count
    check("no grant: in-flight item finished before suspension", done == 2, "done=\(done)")
    check("no grant: session checkpointed before suspension", rec.events.contains("suspend j"))
}

// 8. Thermal: serious limits concurrency, critical pauses at boundary and resumes on cooling.
do {
    let (r, _, _) = try makeRunner(big)
    try r.submit(exportJob("a", count: 3)); try r.submit(exportJob("b", count: 3))
    r.conditions.thermal = .serious
    try r.reschedule()
    check("serious thermal admits one heavy job on ram12plus", [r.state("a"), r.state("b")].filter { $0 == .running }.count == 1)
    r.conditions.thermal = .critical
    try runToQuiescence(r, max: 6)
    check("critical thermal pauses export", [r.state("a"), r.state("b")].contains(.suspended(.thermal)))
    r.conditions.thermal = .nominal; try runToQuiescence(r, max: 60)
    check("cooling resumes and completes both", r.state("a") == .completed && r.state("b") == .completed)
}

// 9. Process death mid-job: relaunch resumes from the journal.
do {
    let (r1, _, d) = try makeRunner(mid)
    try r1.submit(exportJob("j", count: 5))
    for _ in 0..<5 { try r1.reschedule(); try r1.step() }   // 2 done, item 3 mid-flight (partial on disk)
    let before = (1...5).filter { if case .done = r1.item("j", "i\($0)") { true } else { false } }
    // r1 is abandoned without teardown, as in a jetsam kill.
    let (r2, _, _) = try makeRunner(mid, dir: d)
    check("relaunch marks job interrupted and removes partial",
          r2.state("j") == .suspended(.interrupted) && r2.log.contains { $0.hasPrefix("recover removed") }, "\(r2.log)")
    try runToQuiescence(r2, max: 40)
    let outs = try FileManager.default.contentsOfDirectory(atPath: d.appendingPathComponent("out").path).filter { $0.hasSuffix(".out") }
    check("relaunch resumes without redoing finished items", r2.state("j") == .completed && outs.count == 5 && before.count == 2)
}

// 10. Oversize in a queued job fails explicitly rather than degrading.
do {
    let (r, _, _) = try makeRunner(small)
    try r.submit(exportJob("big", count: 1, mp: 100)); try r.reschedule()
    if case .failed(let why)? = r.state("big") { check("oversize job fails as unsupported", why.contains("itemExceedsTierBudget")) }
    else { check("oversize job fails as unsupported", false) }
}

print(failures == 0 ? "RESULT PASS" : "RESULT FAIL \(failures)")
exit(failures == 0 ? 0 : 1)
