import UIKit

/// Spike keyboard: no typing keys. Buttons run the Foundation Models probe inside this extension
/// process and insert one JSON line per step into the host field ("KFM {...}").
final class KeyboardViewController: UIInputViewController {
  private let sampler = Sampler()
  private let status = UILabel()
  private var buttons: [UIButton] = []
  private var running = false
  private var liveTimer: Timer?
  private var idleWindowStart = Date()

  override func viewDidLoad() {
    super.viewDidLoad()
    _ = Probe.processStart
    sampler.start()

    status.numberOfLines = 3
    status.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    status.textAlignment = .center

    let row1 = row([("Idle", #selector(idle)), ("Cold 1", #selector(cold1)), ("Run 5", #selector(run5))])
    let row2 = row([("Next kbd", #selector(nextKeyboard)), ("Newline", #selector(newline))])
    let stack = UIStackView(arrangedSubviews: [status, row1, row2])
    stack.axis = .vertical; stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    let h = view.heightAnchor.constraint(equalToConstant: 260); h.priority = .defaultHigh
    NSLayoutConstraint.activate([
      h,
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
      stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
      stack.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -10),
    ])
    liveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    refresh()
  }

  private func row(_ items: [(String, Selector)]) -> UIStackView {
    let r = UIStackView()
    r.distribution = .fillEqually; r.spacing = 8
    for (title, sel) in items {
      var c = UIButton.Configuration.filled(); c.title = title
      let b = UIButton(configuration: c)
      b.accessibilityIdentifier = "kfm." + title.replacingOccurrences(of: " ", with: "")
      b.heightAnchor.constraint(equalToConstant: 56).isActive = true
      b.addTarget(self, action: sel, for: .touchUpInside)
      r.addArrangedSubview(b); buttons.append(b)
    }
    return r
  }

  private func refresh() {
    guard !running else { return }
    let m = MemSnapshot.now()
    status.text = "pid \(getpid()) FA=\(hasFullAccess) fp \(mib(m.footprint)) MiB\navail \(mib(m.available)) MiB peak \(mib(m.lifetimePeak))\nready"
  }

  private func emit(_ line: String) {
    DispatchQueue.main.async { self.textDocumentProxy.insertText("KFM " + line + "\n") }
  }

  @objc private func newline() { textDocumentProxy.insertText("\n") }
  @objc private func nextKeyboard() { advanceToNextInputMode() }

  @objc private func idle() {
    var d = Probe.base("idle", "keyboard")
    d["fullAccess"] = hasFullAccess
    d["sinceLastWindowS"] = Int(Date().timeIntervalSince(idleWindowStart))
    for (k, v) in sampler.window() { d[k] = v }
    idleWindowStart = Date()
    emit(Probe.json(d))
  }
  @objc private func cold1() { start(count: 1, prewarm: false) }
  @objc private func run5() { start(count: 5, prewarm: true) }

  private func start(count: Int, prewarm: Bool) {
    guard !running else { return }
    running = true
    buttons.forEach { $0.isEnabled = false }
    status.text = "running \(count)…"
    let fa = hasFullAccess
    Task { @MainActor in
      await Probe.run(host: "keyboard", count: count, prewarm: prewarm, extra: ["fullAccess": fa],
                      sampler: sampler) { [weak self] line in self?.emit(line) }
      self.running = false
      self.buttons.forEach { $0.isEnabled = true }
      self.idleWindowStart = Date()
      self.refresh()
    }
  }
}
