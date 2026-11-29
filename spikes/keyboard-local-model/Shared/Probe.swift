import Foundation
import Darwin
import os
import FoundationModels

/// Process memory as the kernel accounts it for jetsam (phys_footprint) plus the remaining budget.
struct MemSnapshot {
  let footprint: UInt64
  let lifetimePeak: UInt64
  let limitRemaining: UInt64
  let available: UInt64

  static func now() -> MemSnapshot {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    let avail = UInt64(os_proc_available_memory())
    guard kr == KERN_SUCCESS else { return MemSnapshot(footprint: 0, lifetimePeak: 0, limitRemaining: 0, available: avail) }
    return MemSnapshot(footprint: info.phys_footprint, lifetimePeak: UInt64(info.ledger_phys_footprint_peak),
                       limitRemaining: info.limit_bytes_remaining, available: avail)
  }

  var dict: [String: Any] {
    ["footprintMiB": mib(footprint), "lifetimePeakMiB": mib(lifetimePeak),
     "availableMiB": mib(available), "limitRemainingMiB": mib(limitRemaining),
     "impliedLimitMiB": available > 0 ? mib(footprint + available) : NSNull()]
  }
}

func mib(_ b: UInt64) -> Double { (Double(b) / 1_048_576 * 10).rounded() / 10 }

/// Samples phys_footprint every 5 ms on a background queue; a window records the max between resets.
final class Sampler: @unchecked Sendable {
  private let lock = NSLock()
  private var maxFootprint: UInt64 = 0
  private var minAvailable: UInt64 = .max
  private var samples = 0
  private var timer: DispatchSourceTimer?

  func start() {
    let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "fmspike.sampler", qos: .userInitiated))
    t.schedule(deadline: .now(), repeating: .milliseconds(5))
    t.setEventHandler { [weak self] in self?.tick() }
    t.resume(); timer = t
  }
  private func tick() {
    let s = MemSnapshot.now()
    lock.lock()
    maxFootprint = max(maxFootprint, s.footprint)
    if s.available > 0 { minAvailable = min(minAvailable, s.available) }
    samples += 1
    lock.unlock()
  }
  /// Returns the window since the last reset and starts a new one.
  func window() -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    let d: [String: Any] = ["windowPeakFootprintMiB": mib(maxFootprint),
                            "windowMinAvailableMiB": minAvailable == .max ? NSNull() : mib(minAvailable),
                            "windowSamples": samples]
    maxFootprint = 0; minAvailable = .max; samples = 0
    return d
  }
}

enum Probe {
  static let processStart = Date()
  static let instructions = """
    You clean up dictated text. Fix punctuation, capitalization and obvious recognition errors. \
    Remove filler words. Keep the original language and meaning. Reply with the cleaned text only.
    """
  static let lines: [(String, String)] = [
    ("de", "ähm also ich wollte nur kurz sagen dass das treffen morgen um drei uhr stattfindet und äh bring bitte die unterlagen mit"),
    ("en", "so um i think we should move the deploy to friday because uh the tests are still flaky on main"),
  ]

  static func json(_ d: [String: Any]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    return String(decoding: data, as: UTF8.self)
  }

  static func base(_ kind: String, _ host: String) -> [String: Any] {
    ["kind": kind, "host": host, "pid": Int(getpid()),
     "processAgeS": (Date().timeIntervalSince(processStart) * 10).rounded() / 10,
     "mem": MemSnapshot.now().dict]
  }

  static func availabilityString(_ a: SystemLanguageModel.Availability) -> String {
    switch a {
    case .available: return "available"
    case .unavailable(let r): return "unavailable(\(r))"
    @unknown default: return "unknown(\(a))"
    }
  }

  /// count requests; the first uses a prewarmed session (when prewarm) after a settle pause; each later
  /// request uses a fresh session, as stateless cleanup would. Emits one JSON line per step.
  static func run(host: String, count: Int, prewarm: Bool, extra: [String: Any] = [:],
                  sampler: Sampler, emit: @escaping @Sendable (String) -> Void) async {
    var start = base("start", host); start["count"] = count; start["prewarm"] = prewarm
    for (k, v) in extra { start[k] = v }
    _ = sampler.window()
    emit(json(start))

    let model = SystemLanguageModel.default
    let t0 = Date()
    let avail = model.availability
    var a = base("availability", host)
    a["availability"] = availabilityString(avail)
    a["isAvailable"] = model.isAvailable
    a["supportsDE"] = model.supportsLocale(Locale(identifier: "de_DE"))
    a["supportsEN"] = model.supportsLocale(Locale(identifier: "en_US"))
    a["ms"] = Int(Date().timeIntervalSince(t0) * 1000)
    for (k, v) in sampler.window() { a[k] = v }
    emit(json(a))

    var prewarmed: LanguageModelSession?
    if prewarm {
      let tp = Date()
      let s = LanguageModelSession(model: model, instructions: instructions)
      s.prewarm()
      let callMs = Int(Date().timeIntervalSince(tp) * 1000)
      try? await Task.sleep(nanoseconds: 2_000_000_000)
      var p = base("prewarm", host)
      p["createAndPrewarmCallMs"] = callMs
      p["settleS"] = 2
      for (k, v) in sampler.window() { p[k] = v }
      emit(json(p))
      prewarmed = s
    }

    let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 120)
    for i in 0..<count {
      let (lang, text) = lines[i % lines.count]
      let tr = Date()
      let session = (i == 0 ? prewarmed : nil) ?? LanguageModelSession(model: model, instructions: instructions)
      var r = [String: Any]()
      do {
        let resp = try await session.respond(to: text, options: options)
        r["ok"] = true
        r["output"] = resp.content
      } catch {
        r["ok"] = false
        r["error"] = String(describing: error)
        r["errorLocalized"] = error.localizedDescription
      }
      let ms = Int(Date().timeIntervalSince(tr) * 1000)
      var line = base("request", host)
      for (k, v) in r { line[k] = v }
      line["i"] = i; line["lang"] = lang; line["ms"] = ms
      line["firstInProcess"] = (i == 0)
      line["usedPrewarmedSession"] = (i == 0 && prewarmed != nil)
      for (k, v) in sampler.window() { line[k] = v }
      emit(json(line))
    }
    prewarmed = nil
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    var done = base("done", host)
    done["settleS"] = 3
    for (k, v) in sampler.window() { done[k] = v }
    emit(json(done))
  }
}
