import SwiftUI
import UIKit

/// Host for the spike keyboard. The field asks iOS for the spike keyboard and mirrors its text to
/// Documents/field.txt so results can be pulled with `devicectl device copy from`.
@main
struct HostApp: App {
  var body: some Scene { WindowGroup { RootView() } }
}

struct RootView: View {
  @StateObject private var model = HostModel()
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("FM Keyboard Spike").font(.headline)
      Text(model.status).font(.caption.monospaced()).accessibilityIdentifier("host.status")
      HStack {
        Button("In-app run 5") { model.runInApp() }.buttonStyle(.borderedProminent)
          .accessibilityIdentifier("host.run")
        Button("Clear") { model.clear() }.buttonStyle(.bordered).accessibilityIdentifier("host.clear")
        Button("Done") { model.dismiss() }.buttonStyle(.bordered).accessibilityIdentifier("host.done")
      }
      FieldView(model: model).border(Color.secondary)
    }
    .padding()
  }
}

@MainActor
final class HostModel: ObservableObject {
  @Published var status = "idle"
  weak var textView: UITextView?
  private let sampler = Sampler()
  private var saveTimer: Timer?
  private var lastSaved = ""
  static let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("field.txt")

  init() {
    _ = Probe.processStart
    sampler.start()
    saveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.save() }
    }
  }

  func save() {
    guard let t = textView?.text, t != lastSaved else { return }
    try? t.write(to: Self.file, atomically: true, encoding: .utf8)
    lastSaved = t
  }

  func append(_ line: String) {
    guard let tv = textView else { return }
    tv.text += "HFM " + line + "\n"
    save()
  }

  func clear() { textView?.text = ""; save() }
  func dismiss() { textView?.resignFirstResponder() }

  func runInApp() {
    status = "in-app running…"
    Task { @MainActor in
      await Probe.run(host: "app", count: 5, prewarm: true, sampler: sampler) { line in
        Task { @MainActor in self.append(line) }
      }
      status = "in-app done"
    }
  }
}

final class SpikeTextView: UITextView {
  /// Prefer the spike keyboard when it is enabled, so the harness need not cycle keyboards.
  override var textInputMode: UITextInputMode? {
    for m in UITextInputMode.activeInputModes {
      if let id = m.value(forKey: "identifier") as? String, id.contains("fmspike") { return m }
    }
    return super.textInputMode
  }
}

struct FieldView: UIViewRepresentable {
  let model: HostModel
  func makeUIView(context: Context) -> SpikeTextView {
    let tv = SpikeTextView()
    tv.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
    tv.autocorrectionType = .no
    tv.autocapitalizationType = .none
    tv.smartQuotesType = .no
    tv.smartDashesType = .no
    tv.smartInsertDeleteType = .no
    tv.spellCheckingType = .no
    tv.accessibilityIdentifier = "host.field"
    if let saved = try? String(contentsOf: HostModel.file, encoding: .utf8) { tv.text = saved }
    model.textView = tv
    return tv
  }
  func updateUIView(_ uiView: SpikeTextView, context: Context) {}
}
