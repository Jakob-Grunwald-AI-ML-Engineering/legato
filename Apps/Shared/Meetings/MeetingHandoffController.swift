import Foundation
import LegatoClaude
import LegatoMeetings
import Observation
import Security
import SwiftUI

/// The one meeting handoff switch on each device; the same Apple Account is the whole setup. With it on, the Mac
/// listens with a random key it publishes to the account's private CloudKit zone, and the iPhone streams live to each
/// nearby Mac it finds there and sends finished meetings through iCloud either way. The Mac's switch is on unless
/// turned off; the iPhone's is off until turned on. Builds without a CloudKit container have neither.
@MainActor @Observable
final class MeetingHandoffController {
    private static let consentDateKey = "meetings.icloudConsentDate"
    private static let receiveOffKey = "meetings.handoffReceiveOff"
    private static let macIDKey = "meetings.handoffMacID"
    private static let legacyRemovedKey = "meetings.handoffLegacyPairingRemoved"
    private static let keychainService = "de.gruenwald.legato.meeting-handoff"

    let local: MeetingLocalHandoff
    private let cloud: MeetingCloudHandoff?
    private let role: MeetingCloudHandoff.Role
    private let store: MeetingStore
    private let defaults: UserDefaults
    @ObservationIgnored private let fixtureEndpoint: MeetingHandoffEndpoint?
    @ObservationIgnored private var endpoint: MeetingHandoffEndpoint?
    @ObservationIgnored private var endpointPublished = false
    @ObservationIgnored private var publishedRoutes: [String] = []
    @ObservationIgnored private var syncing = false
    @ObservationIgnored private var resyncRequested = false
    @ObservationIgnored private var lastRefresh: Date?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored var onImport: (() async -> Void)?

    private(set) var enabled = false
    private(set) var changing = false
    private(set) var error: String?
    /// iPhone: the Macs on this account with handoff on; nil until the first look.
    private(set) var macs: [String]?
    var available: Bool { cloud != nil || fixtureEndpoint != nil }

    /// - Parameter fixture: an isolated UI fixture; it never touches CloudKit or the Keychain.
    init(store: MeetingStore, role: MeetingCloudHandoff.Role, defaults: UserDefaults, fixture: Bool) {
        self.store = store
        self.role = role
        self.defaults = defaults
        #if LEGATO_INTERNAL
        fixtureEndpoint = MeetingHandoffEndpoint.fixture()
        #else
        fixtureEndpoint = nil
        #endif
        let isolated = fixture || fixtureEndpoint != nil
        cloud = MeetingCloudHandoff.isConfigured && !isolated
            ? MeetingCloudHandoff(root: store.root.deletingLastPathComponent().appending(path: "MeetingCloudHandoff"), role: role)
            : nil
        local = MeetingLocalHandoff(role: role == .send ? .phone : .host, defaults: isolated ? nil : defaults)
        if role == .send {
            local.onDisconnect = { [weak self] in Task { await self?.refreshSoon() } }
        } else {
            // The listener's port is known once it is ready; the iPhone needs it where Bonjour does not reach.
            local.onListening = { [weak self] in Task { await self?.sync() } }
        }
    }

    // MARK: Lifecycle

    /// Keeps imports, uploads and the Mac list current while Legato runs. iOS may suspend the app.
    func start() {
        guard available, polling == nil else { return }
        polling = Task { [weak self] in
            await self?.prepare()
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    /// The app became active or the Meetings window opened.
    func resume() {
        guard available else { return }
        local.resume()
        Task { await sync() }
    }

    private func prepare() async {
        if let fixtureEndpoint {
            if role == .receive {
                enabled = true
                local.update([fixtureEndpoint])
            }
            return
        }
        guard let cloud else { return }
        removeLegacyPairing()
        enabled = await cloud.isEnabled
        guard enabled else { return }
        switch role {
        case .send:
            // The Macs known from the last look, so streaming starts before iCloud answers (or offline).
            let known = knownMacs
            if !known.isEmpty { macs = known.map(\.name) }
            local.update(known)
            await recoverPendingUploads()
        case .receive:
            do { try listen(newKey: false) } catch { self.error = error.localizedDescription }
        }
    }

    private func tick() async {
        guard cloud != nil, !changing else { return }
        // The Mac is on by default: until the user turns it off, keep trying (signed out, offline).
        if role == .receive, !enabled, !defaults.bool(forKey: Self.receiveOffKey) {
            await change(true, byUser: false)
        } else {
            await sync()
        }
    }

    // MARK: The switch

    func setEnabled(_ value: Bool) async {
        await change(value, byUser: true)
    }

    private func change(_ value: Bool, byUser: Bool) async {
        guard available, !changing, value != enabled else { return }
        changing = true
        defer { changing = false }
        if let fixtureEndpoint {
            enabled = value
            if value {
                local.update([fixtureEndpoint])
                macs = role == .send ? [fixtureEndpoint.name] : nil
            } else {
                local.stop()
                macs = nil
            }
            return
        }
        guard let cloud else { return }
        do {
            if value {
                try await cloud.enable()
                switch role {
                case .send:
                    defaults.set(Date(), forKey: Self.consentDateKey)
                    local.update([])
                case .receive:
                    defaults.removeObject(forKey: Self.receiveOffKey)
                    try listen(newKey: byUser)
                }
                enabled = true
                error = nil
                await sync()
            } else {
                if role == .receive { defaults.set(true, forKey: Self.receiveOffKey) }
                // Off first, so a Mac list arriving meanwhile cannot restart streaming.
                enabled = false
                macs = nil
                local.stop()
                if role == .send { knownMacs = [] }
                if role == .receive {
                    // Offline, the stale record stays until the next turn-on replaces it; nothing listens with its key.
                    try? await cloud.withdraw(endpointID: macID)
                    try? keychain.deleteKey()
                    endpoint = nil
                    endpointPublished = false
                }
                try await cloud.disable()
                defaults.removeObject(forKey: Self.consentDateKey)
                error = nil
            }
        } catch { self.error = error.localizedDescription }
    }

    // MARK: Status

    /// iPhone: one line under the switch while it is on.
    var phoneStatus: String? {
        guard enabled else { return nil }
        if local.connected { return "Streaming live to \(Self.list(local.connectedNames))" }
        guard let macs else { return "Looking for your Mac…" }
        if macs.isEmpty { return "No Mac with Legato found on this Apple Account yet" }
        return "\(Self.list(macs)) not nearby — finished meetings go through iCloud"
    }

    private static func list(_ names: [String]) -> String {
        ListFormatter.localizedString(byJoining: Array(Set(names)).sorted())
    }

    // MARK: iPhone

    /// A meeting finished processing: it goes to linked Macs now and through iCloud.
    func finished(_ handoff: MeetingHandoff.Finalized) async {
        local.publish(handoff)
        await enqueue(handoff)
    }

    private func enqueue(_ handoff: MeetingHandoff.Finalized) async {
        guard let cloud, let cutoff = defaults.object(forKey: Self.consentDateKey) as? Date,
              handoff.meeting.date >= cutoff else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try await cloud.enqueue(id: handoff.meeting.id, payload: encoder.encode(handoff))
        } catch { self.error = error.localizedDescription }
    }

    private func recoverPendingUploads() async {
        guard role == .send, let cutoff = defaults.object(forKey: Self.consentDateKey) as? Date else { return }
        for meeting in (try? await store.meetings()) ?? [] where meeting.date >= cutoff {
            if let handoff = try? await store.finalizedHandoff(for: meeting.id) { await enqueue(handoff) }
        }
    }

    /// The Mac list is read again when the last link drops (a Mac may have a new key), at most every few seconds.
    private func refreshSoon() async {
        guard enabled, cloud != nil, lastRefresh.map({ Date().timeIntervalSince($0) > 5 }) ?? true else { return }
        do { try await refreshMacs() } catch { self.error = error.localizedDescription }
    }

    private func refreshMacs() async throws {
        guard let cloud, role == .send, enabled else { return }
        lastRefresh = Date()
        let found = try await cloud.endpoints()
        MeetingLocalHandoff.log.info("macs found=\(found.count) routes=\(found.map(\.routes.count))")
        guard enabled else { return }
        macs = found.map(\.name)
        local.update(found)
        if found != knownMacs || found.map(\.routes) != knownMacs.map(\.routes) { knownMacs = found }
    }

    /// iPhone: the last Mac list, kept device-only in the Keychain because it holds the Macs' keys.
    private var knownMacs: [MeetingHandoffEndpoint] {
        get {
            guard let text = try? macsKeychain.apiKey(), let data = Data(base64Encoded: text) else { return [] }
            return (try? JSONDecoder().decode([MeetingHandoffEndpoint].self, from: data)) ?? []
        }
        set {
            if newValue.isEmpty { try? macsKeychain.deleteKey(); return }
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            try? macsKeychain.save(apiKey: data.base64EncodedString())
        }
    }

    private var macsKeychain: KeychainKeyStore {
        KeychainKeyStore(service: Self.keychainService, account: "known-macs")
    }

    // MARK: Mac

    private var keychain: KeychainKeyStore {
        KeychainKeyStore(service: Self.keychainService, account: "endpoint")
    }

    /// Listens with this Mac's key, creating one when there is none or `newKey` asks for a fresh one.
    private func listen(newKey: Bool) throws {
        var secret: Data?
        if !newKey { secret = try keychain.apiKey().flatMap { Data(base64Encoded: $0) } }
        if secret?.count != 32 {
            var bytes = Data(count: 32)
            let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
            guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
            try keychain.save(apiKey: bytes.base64EncodedString())
            secret = bytes
            endpointPublished = false
        }
        guard let secret else { return }
        let endpoint = MeetingHandoffEndpoint(id: macID, name: Self.deviceName, secret: secret)
        if endpoint != self.endpoint { endpointPublished = false }
        self.endpoint = endpoint
        local.update([endpoint])
    }

    private var macID: String {
        if let id = defaults.string(forKey: Self.macIDKey) { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: Self.macIDKey)
        return id
    }

    private static var deviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        "iPhone"
        #endif
    }

    /// The manual pairing code of earlier builds is no longer used.
    private func removeLegacyPairing() {
        guard !defaults.bool(forKey: Self.legacyRemovedKey) else { return }
        do {
            try KeychainKeyStore(service: Self.keychainService, account: "pairing").deleteKey()
            defaults.set(true, forKey: Self.legacyRemovedKey)
        } catch {}
    }

    // MARK: Sync

    func sync() async {
        guard let cloud, enabled else { return }
        // One at a time: two overlapping Mac publishes could leave the older routes as the saved record.
        guard !syncing else { resyncRequested = true; return }
        syncing = true
        defer {
            syncing = false
            if resyncRequested { resyncRequested = false; Task { await sync() } }
        }
        do {
            switch role {
            case .send:
                try await cloud.sync()
                try await refreshMacs()
            case .receive:
                if var endpoint {
                    endpoint.routes = local.routes()
                    if !endpointPublished || endpoint.routes != publishedRoutes {
                        try await cloud.publish(endpoint)
                        MeetingLocalHandoff.log.info("published endpoint routes=\(endpoint.routes.count)")
                        if endpoint == self.endpoint {
                            endpointPublished = true
                            publishedRoutes = endpoint.routes
                        }
                    }
                }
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

/// The handoff switch with its one status line and any problem.
struct MeetingHandoffToggle: View {
    let controller: MeetingHandoffController
    let title: String
    /// While on.
    let status: String?
    /// While off.
    let description: String

    var body: some View {
        Toggle(title, isOn: Binding(
            get: { controller.enabled },
            set: { value in Task { await controller.setEnabled(value) } }
        ))
        .disabled(!controller.available || controller.changing)
        Text(controller.available ? (controller.enabled ? status : nil) ?? description : "Meeting handoff is unavailable in this build.")
            .font(.caption).foregroundStyle(.secondary)
        if controller.available, let problem = controller.error ?? (controller.enabled ? controller.local.problem : nil) {
            Text(problem).font(.caption).foregroundStyle(.orange)
        }
    }
}
