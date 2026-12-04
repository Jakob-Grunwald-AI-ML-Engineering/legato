import Foundation
import LegatoMeetings
import Observation
import SwiftUI

@MainActor @Observable
final class MeetingHandoffCloudController {
    private static let consentDateKey = "meetings.icloudConsentDate"
    private let cloud: MeetingCloudHandoff?
    private let role: MeetingCloudHandoff.Role
    private let store: MeetingStore
    private let defaults: UserDefaults
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored var onImport: (() async -> Void)?

    private(set) var enabled = false
    private(set) var changing = false
    private(set) var error: String?
    var available: Bool { cloud != nil }

    init(store: MeetingStore, role: MeetingCloudHandoff.Role, defaults: UserDefaults, fixture: Bool) {
        self.store = store
        self.role = role
        self.defaults = defaults
        cloud = MeetingCloudHandoff.isConfigured && !fixture
            ? MeetingCloudHandoff(root: store.root.deletingLastPathComponent().appending(path: "MeetingCloudHandoff"), role: role)
            : nil
    }

    /// Keep imports and durable upload retries running while Legato is running. iOS may suspend the app.
    func start() {
        guard let cloud, polling == nil else { return }
        polling = Task { [weak self] in
            self?.enabled = await cloud.isEnabled
            await self?.recoverPendingUploads()
            while !Task.isCancelled {
                await self?.sync()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func setEnabled(_ value: Bool) async {
        guard let cloud, !changing else { return }
        changing = true
        defer { changing = false }
        do {
            if value {
                try await cloud.enable()
                if role == .send { defaults.set(Date(), forKey: Self.consentDateKey) }
            } else {
                try await cloud.disable()
                defaults.removeObject(forKey: Self.consentDateKey)
            }
            enabled = value
            error = nil
            if value { await sync() }
        } catch { self.error = error.localizedDescription }
    }

    func enqueue(_ handoff: MeetingHandoff.Finalized) async {
        guard let cloud, let cutoff = defaults.object(forKey: Self.consentDateKey) as? Date,
              handoff.meeting.date >= cutoff else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try await cloud.enqueue(id: handoff.meeting.id, payload: encoder.encode(handoff))
        } catch { self.error = error.localizedDescription }
    }

    func recoverPendingUploads() async {
        guard role == .send, let cutoff = defaults.object(forKey: Self.consentDateKey) as? Date else { return }
        for meeting in (try? await store.meetings()) ?? [] where meeting.date >= cutoff {
            if let handoff = try? await store.finalizedHandoff(for: meeting.id) { await enqueue(handoff) }
        }
    }

    func sync() async {
        guard let cloud, enabled else { return }
        do {
            switch role {
            case .send:
                try await cloud.sync()
            case .receive:
                try await cloud.sync { [weak self, store] id, data in
                    let handoff = try JSONDecoder().decode(MeetingHandoff.Finalized.self, from: data)
                    guard handoff.meeting.id == id else { throw MeetingCloudHandoff.SyncError.invalidRecord }
                    if try await store.importFinalizedHandoff(handoff) { await self?.notifyImport() }
                }
            }
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func notifyImport() async { await onImport?() }

    deinit { polling?.cancel() }
}

struct MeetingCloudToggle: View {
    let controller: MeetingHandoffCloudController
    let description: String

    var body: some View {
        Toggle("Sync finished meetings with iCloud", isOn: Binding(
            get: { controller.enabled },
            set: { value in Task { await controller.setEnabled(value) } }
        ))
        .disabled(!controller.available || controller.changing)
        Text(controller.available ? description : "iCloud meeting sync is unavailable in this build.")
            .font(.caption).foregroundStyle(.secondary)
        if let error = controller.error {
            Text(error).font(.caption).foregroundStyle(.orange)
        }
    }
}
