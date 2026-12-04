import CryptoKit
import Foundation
import LegatoClaude
import LegatoMeetings
import Network
import Observation
import Security

/// One explicitly paired Mac. Bonjour only advertises an identifier; the transcript is sent over TLS
/// with a high-entropy key copied from that Mac and stored in each app's private Keychain.
@MainActor @Observable
final class MeetingLocalHandoff {
    enum Role { case host, phone }

    static let serviceType = "_legato-meet._tcp"
    private nonisolated static let maximumFrame = 32 * 1024 * 1024
    // TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256. The Swift SDK has no named PSK case.
    private static let pairedCipher = tls_ciphersuite_t(rawValue: 0xCCAC)!
    private static let unreceivedKey = "meetings.pairedMacUnreceived"
    private static let queue = DispatchQueue(label: "de.gruenwald.legato.meeting-handoff")

    private(set) var code: String?
    private(set) var status = "Not paired"
    private(set) var connected = false

    @ObservationIgnored var onReceive: ((MeetingHandoff.Message) async -> Bool)?
    @ObservationIgnored var onDisconnect: (() -> Void)?

    @ObservationIgnored private let keychain: KeychainKeyStore?
    @ObservationIgnored private let defaults: UserDefaults?
    private let role: Role
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var endpoint: NWEndpoint?
    @ObservationIgnored private var connection: NWConnection?
    @ObservationIgnored private var handshakes: [ObjectIdentifier: NWConnection] = [:]
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var receiving: Task<Void, Never>?
    @ObservationIgnored private var sending: Task<Void, Never>?
    @ObservationIgnored private var lastSnapshot: MeetingSnapshot?
    @ObservationIgnored private var sentSnapshot: MeetingSnapshot?
    @ObservationIgnored private var pending: [MeetingHandoff.Message] = []
    @ObservationIgnored private var finished: [UUID: MeetingHandoff.Finalized] = [:]
    @ObservationIgnored private var sentFinal: Set<UUID> = []
    @ObservationIgnored private(set) var unreceived: Set<UUID> = []

    init(role: Role, fixture: Bool, defaults: UserDefaults = .standard) {
        self.role = role
        // Isolated UI fixtures can pair without a production Keychain identity.
        keychain = fixture ? nil : KeychainKeyStore(service: "de.gruenwald.legato.meeting-handoff", account: "pairing")
        self.defaults = fixture ? nil : defaults
        code = try? keychain?.apiKey()
        if code != nil, role == .phone, !fixture {
            unreceived = Set((defaults.stringArray(forKey: Self.unreceivedKey) ?? []).compactMap(UUID.init(uuidString:)))
        }
    }

    func startHosting() throws {
        if let code {
            try start(code)
        } else {
            var bytes = Data(count: 32)
            let result = bytes.withUnsafeMutableBytes { pointer in
                SecRandomCopyBytes(kSecRandomDefault, pointer.count, pointer.baseAddress!)
            }
            guard result == errSecSuccess else { throw Failure.unavailable }
            try pair(Self.code(for: bytes))
        }
    }

    func resume() {
        guard let code, listener == nil, browser == nil else { return }
        do { try start(code) }
        catch { status = error.localizedDescription }
    }

    func pair(_ text: String) throws {
        guard let secret = Self.secret(from: text) else { throw Failure.invalidCode }
        let canonical = Self.code(for: secret)
        if canonical != code {
            try keychain?.save(apiKey: canonical)
            reset()
            lastSnapshot = nil
            pending = []
            clearQueue()
            code = canonical
        }
        try start(canonical)
    }

    func disconnect() throws {
        try keychain?.deleteKey()
        reset()
        code = nil
        lastSnapshot = nil
        pending = []
        clearQueue()
        status = "Not paired"
    }

    func publish(_ snapshot: MeetingSnapshot) {
        guard code != nil else { return }
        track(snapshot.meeting.id)
        lastSnapshot = snapshot
        drain()
    }

    func stop(_ id: UUID) {
        if lastSnapshot?.meeting.id == id { lastSnapshot = nil }
        publish(.stopped(id))
    }

    func publish(_ handoff: MeetingHandoff.Finalized) {
        guard unreceived.contains(handoff.meeting.id) else { return }
        finished[handoff.meeting.id] = handoff
        drain()
    }

    func track(_ id: UUID) {
        guard role == .phone, code != nil, unreceived.insert(id).inserted else { return }
        saveQueue()
    }

    private func acknowledge(_ id: UUID) {
        guard unreceived.remove(id) != nil else { return }
        finished[id] = nil
        sentFinal.remove(id)
        saveQueue()
    }

    private func clearQueue() {
        unreceived.removeAll()
        finished.removeAll()
        saveQueue()
    }

    private func saveQueue() {
        defaults?.set(unreceived.map(\.uuidString), forKey: Self.unreceivedKey)
    }

    private func publish(_ message: MeetingHandoff.Message) {
        guard code != nil else { return }
        pending.append(message)
        drain()
    }

    private func start(_ code: String) throws {
        guard let secret = Self.secret(from: code) else { throw Failure.invalidCode }
        guard listener == nil, browser == nil else { return }
        status = "Waiting for \(role == .host ? "iPhone" : "Mac")"
        switch role {
        case .host:
            let listener = try NWListener(using: Self.parameters(secret))
            listener.service = .init(name: Self.identity(secret), type: Self.serviceType)
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { connection.cancel(); return }
                    self.accept(connection)
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .failed(let error): self.listener = nil; self.status = error.localizedDescription
                    case .waiting(let error): self.status = error.localizedDescription
                    case .ready where !self.connected: self.status = "Waiting for iPhone"
                    default: break
                    }
                }
            }
            self.listener = listener
            listener.start(queue: Self.queue)
        case .phone:
            let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: .tcp)
            browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
                let match = results.first {
                    if case .service(let name, _, _, _) = $0.endpoint { return name == Self.identity(secret) }
                    return false
                }?.endpoint
                Task { @MainActor in
                    guard let self, let browser, self.browser === browser else { return }
                    self.endpoint = match
                    self.connect()
                }
            }
            browser.stateUpdateHandler = { [weak self, weak browser] state in
                Task { @MainActor in
                    guard let self, let browser, self.browser === browser, !self.connected else { return }
                    switch state {
                    case .failed(let error): self.browser = nil; self.status = error.localizedDescription
                    case .waiting(let error): self.status = error.localizedDescription
                    case .ready: self.status = "Waiting for Mac"
                    default: break
                    }
                }
            }
            self.browser = browser
            browser.start(queue: Self.queue)
        }
    }

    private func connect() {
        guard connection == nil, let endpoint, let code, let secret = Self.secret(from: code) else { return }
        let connection = NWConnection(to: endpoint, using: Self.parameters(secret))
        self.connection = connection
        monitor(connection, pairing: code)
    }

    private func accept(_ connection: NWConnection) {
        guard let code else { connection.cancel(); return }
        handshakes[ObjectIdentifier(connection)] = connection
        monitor(connection, pairing: code)
    }

    private func monitor(_ candidate: NWConnection, pairing: String) {
        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            Task { @MainActor in
                guard let self, let candidate, self.code == pairing else { return }
                switch state {
                case .ready:
                    guard let metadata = candidate.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                          sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata.securityProtocolMetadata) == Self.pairedCipher
                    else { self.lost(candidate); return }
                    self.handshakes[ObjectIdentifier(candidate)] = nil
                    if self.connection !== candidate { self.closeConnection() }
                    self.connection = candidate
                    self.connected = true
                    self.status = self.role == .host ? "iPhone connected" : "Mac connected"
                    self.receiving = Task { [weak self] in await self?.receive(from: candidate) }
                    self.drain()
                case .failed, .cancelled, .waiting:
                    self.lost(candidate)
                default: break
                }
            }
        }
        candidate.start(queue: Self.queue)
    }

    private func lost(_ candidate: NWConnection) {
        handshakes[ObjectIdentifier(candidate)] = nil
        guard connection === candidate else { candidate.cancel(); return }
        closeConnection()
        status = "Waiting for \(role == .host ? "iPhone" : "Mac")"
        guard role == .phone else { return }
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    private func closeConnection() {
        let current = connection
        connection = nil
        current?.cancel()
        receiving?.cancel(); receiving = nil
        sending?.cancel(); sending = nil
        sentSnapshot = nil
        sentFinal.removeAll()
        if connected { onDisconnect?() }
        connected = false
    }

    private func reset() {
        retry?.cancel(); retry = nil
        browser?.cancel(); browser = nil
        listener?.cancel(); listener = nil
        for candidate in handshakes.values { candidate.cancel() }
        handshakes.removeAll()
        endpoint = nil
        closeConnection()
    }

    private func drain() {
        guard role == .phone, connected, let connection, sending == nil else { return }
        sending = Task { [weak self] in
            await self?.send(to: connection)
        }
    }

    private func send(to candidate: NWConnection) async {
        defer { if connection === candidate { sending = nil } }
        do {
            while !Task.isCancelled && connection === candidate {
                if let message = pending.first {
                    try await Self.write(message, to: candidate)
                    guard connection === candidate else { return }
                    pending.removeFirst()
                } else if let id = finished.keys.first(where: { !sentFinal.contains($0) }), let handoff = finished[id] {
                    sentFinal.insert(id)
                    try await Self.write(.finalized(handoff), to: candidate)
                } else if let snapshot = lastSnapshot, snapshot != sentSnapshot {
                    let includeSegments = sentSnapshot?.meeting.id != snapshot.meeting.id || sentSnapshot?.segments != snapshot.segments
                    try await Self.write(.live(.init(snapshot, includeSegments: includeSegments)), to: candidate)
                    guard connection === candidate else { return }
                    sentSnapshot = snapshot
                } else { return }
            }
        } catch { lost(candidate) }
    }

    private func receive(from candidate: NWConnection) async {
        do {
            while !Task.isCancelled && connection === candidate {
                let header = try await Self.read(4, from: candidate)
                let length = header.reduce(0) { ($0 << 8) | Int($1) }
                guard length > 0, length <= Self.maximumFrame else { throw Failure.invalidFrame }
                let data = try await Self.read(length, from: candidate)
                let message = try JSONDecoder().decode(MeetingHandoff.Message.self, from: data)
                guard !Task.isCancelled, connection === candidate else { return }
                switch (role, message) {
                case (.phone, .received(let id)):
                    acknowledge(id)
                case (.host, .finalized(let handoff)):
                    guard await onReceive?(message) == true else { throw Failure.unavailable }
                    try await Self.write(.received(handoff.meeting.id), to: candidate)
                case (.host, .live), (.host, .stopped):
                    _ = await onReceive?(message)
                default: throw Failure.invalidFrame
                }
            }
        } catch { lost(candidate) }
    }

    private nonisolated static func write(_ message: MeetingHandoff.Message, to connection: NWConnection) async throws {
        let payload = try JSONEncoder().encode(message)
        guard payload.count <= maximumFrame else { throw Failure.invalidFrame }
        var length = UInt32(payload.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(payload)
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error { reply.resume(throwing: error) } else { reply.resume() }
            })
        }
    }

    private nonisolated static func read(_ length: Int, from connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { reply in
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, error in
                if let error { reply.resume(throwing: error) }
                else if let data, data.count == length { reply.resume(returning: data) }
                else { reply.resume(throwing: Failure.invalidFrame) }
            }
        }
    }

    private nonisolated static func identity(_ secret: Data) -> String {
        SHA256.hash(data: secret).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func code(for secret: Data) -> String {
        "legato1-" + secret.base64EncodedString()
    }

    private static func secret(from code: String) -> Data? {
        let clean = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "legato1-"
        guard clean.hasPrefix(prefix), let bytes = Data(base64Encoded: String(clean.dropFirst(prefix.count))),
              bytes.count == 32 else { return nil }
        return bytes
    }

    private static func parameters(_ secret: Data) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let key = secret.withUnsafeBytes { DispatchData(bytes: $0) }
        let name = Data(identity(secret).utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        let options = tls.securityProtocolOptions
        sec_protocol_options_add_pre_shared_key(options, key as __DispatchData, name as __DispatchData)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, pairedCipher)
        return NWParameters(tls: tls)
    }

    private enum Failure: LocalizedError {
        case invalidCode, invalidFrame, unavailable

        var errorDescription: String? {
            switch self {
            case .invalidCode: "Paste the complete pairing code from Legato on the Mac."
            case .invalidFrame: "The meeting connection closed."
            case .unavailable: "Could not create a pairing code."
            }
        }
    }
}
