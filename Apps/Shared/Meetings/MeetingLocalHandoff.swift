import CryptoKit
import Foundation
import LegatoMeetings
import Network
import Observation
import os

/// One Mac's listening key. The Mac publishes it through the account's private CloudKit zone; Bonjour advertises only
/// a hash of it (`identity`), and the link is TLS with the key as pre-shared secret.
struct MeetingHandoffEndpoint: Equatable, Sendable, Codable {
    let id: String
    let name: String
    let secret: Data
    /// `address:port` of the Mac's listener on its own network interfaces, for networks where Bonjour does not reach it
    /// (an iPhone sharing its connection by cable or Personal Hotspot). Not part of the endpoint's identity.
    var routes: [String] = []

    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.name == b.name && a.secret == b.secret }

    var identity: String { MeetingLocalHandoff.identity(secret) }

    #if LEGATO_INTERNAL
    /// `-LegatoHandoffFixtureKey <base64 of 32 bytes>` and optionally `-LegatoHandoffFixtureName <name>`: one endpoint
    /// both apps use instead of iCloud, so a simulator and a VM stream live without an account.
    static func fixture(_ defaults: UserDefaults = .standard) -> Self? {
        guard let text = defaults.string(forKey: "LegatoHandoffFixtureKey"), let secret = Data(base64Encoded: text),
              secret.count == 32 else { return nil }
        return Self(id: "fixture", name: defaults.string(forKey: "LegatoHandoffFixtureName") ?? "Fixture Mac", secret: secret)
    }
    #endif
}

/// Live meeting streaming over the local network. The Mac (`host`) listens with its own endpoint; the iPhone (`phone`)
/// browses once and keeps one link per known endpoint it discovers, so every nearby Mac with handoff on receives.
@MainActor @Observable
final class MeetingLocalHandoff {
    enum Role { case host, phone }

    static let serviceType = "_legato-meet._tcp"
    /// The iPhone's listening port on its Personal Hotspot, and the hotspot's fixed subnet and gateway.
    private static let hotspotPort: UInt16 = 52890
    private static let hotspotPrefix = "172.20.10."
    private static let hotspotGateway = "172.20.10.1"
    nonisolated static let logger = Logger(subsystem: "de.gruenwald.legato", category: "meeting-handoff")
    /// Diagnostics: the unified log and, in internal builds, `Library/Caches/meeting-handoff.log` (no keys or text).
    nonisolated static let log = HandoffLog()
    struct HandoffLog: Sendable {
        func info(_ message: @autoclosure () -> String) {
            let line = message()
            MeetingLocalHandoff.logger.notice("\(line, privacy: .public)")
            #if LEGATO_INTERNAL
            guard let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
            let url = folder.appending(path: "meeting-handoff.log")
            let data = Data("\(Date().formatted(.iso8601)) \(line)\n".utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile(); handle.write(data); try? handle.close()
            } else { try? data.write(to: url) }
            #endif
        }
    }
    private nonisolated static let maximumFrame = 32 * 1024 * 1024
    // TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256. The Swift SDK has no named PSK case.
    private static let pairedCipher = tls_ciphersuite_t(rawValue: 0xCCAC)!
    private static let unreceivedKey = "meetings.pairedMacUnreceived"
    private static let queue = DispatchQueue(label: "de.gruenwald.legato.meeting-handoff")

    /// The endpoints with an open, verified link: the Macs (phone) or this Mac's own (host, while the iPhone is linked).
    private(set) var connectedNames: [String] = []
    var connected: Bool { !connectedNames.isEmpty }
    /// Why the listener or browser is not working; nil while it works.
    private(set) var problem: String?

    @ObservationIgnored var onReceive: ((MeetingHandoff.Message) async -> Bool)?
    /// The last open link closed.
    @ObservationIgnored var onDisconnect: (() -> Void)?
    /// Host: the listener is ready, so its routes can be published.
    @ObservationIgnored var onListening: (() -> Void)?

    private let role: Role
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var endpoints: [String: MeetingHandoffEndpoint] = [:]
    @ObservationIgnored private var links: [String: Link] = [:]
    @ObservationIgnored private var discovered: [String: NWEndpoint] = [:]
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var listener: NWListener?
    /// Phone: listens for a Mac on its own Personal Hotspot, which iOS lets apps accept but not dial.
    @ObservationIgnored private var hotspotListener: (listener: NWListener, endpoint: MeetingHandoffEndpoint)?
    /// Host: dials the iPhone when this Mac is on its Personal Hotspot.
    @ObservationIgnored private var dialing: Task<Void, Never>?
    @ObservationIgnored private var handshakes: [ObjectIdentifier: NWConnection] = [:]
    @ObservationIgnored private var retry: Task<Void, Never>?
    /// Phone: per endpoint, the next direct route to try and when.
    @ObservationIgnored private var routeAttempts: [String: (index: Int, notBefore: Date)] = [:]
    @ObservationIgnored private var linkAttempts: [String: Int] = [:]
    @ObservationIgnored private var outbox: MeetingHandoff.Outbox

    var unreceived: Set<UUID> { outbox.unreceived }

    /// - Parameter defaults: where the phone keeps unreceived meeting IDs; nil keeps them in memory (fixtures).
    init(role: Role, defaults: UserDefaults?) {
        self.role = role
        self.defaults = role == .phone ? defaults : nil
        let saved = self.defaults?.stringArray(forKey: Self.unreceivedKey) ?? []
        outbox = MeetingHandoff.Outbox(unreceived: Set(saved.compactMap(UUID.init(uuidString:))))
    }

    // MARK: Lifecycle

    /// Turns streaming on with these endpoints: the host listens with its own (at most one), the phone links to each one
    /// it discovers. The phone browses even without endpoints, so Local Network access is asked when the switch turns on.
    func update(_ list: [MeetingHandoffEndpoint]) {
        active = true
        let next = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in endpoints.keys where next[id] == nil { outbox.forget(id) }
        let changed = next != endpoints
        endpoints = next
        switch role {
        case .host:
            if changed { stopListening() }
            if let endpoint = endpoints.values.first, listener == nil { listen(endpoint) }
        case .phone:
            reconcile()
        }
        publishLinks()
    }

    /// Restarts a listener or browser that failed.
    func resume() {
        guard active else { return }
        switch role {
        case .host: if let endpoint = endpoints.values.first, listener == nil { listen(endpoint) }
        case .phone: reconcile()
        }
    }

    /// Turns streaming off and forgets unreceived meetings.
    func stop() {
        active = false
        retry?.cancel(); retry = nil
        routeAttempts.removeAll()
        linkAttempts.removeAll()
        hotspotListener?.listener.cancel(); hotspotListener = nil
        dialing?.cancel(); dialing = nil
        browser?.cancel(); browser = nil
        stopListening()
        for link in links.values { link.close() }
        links.removeAll()
        endpoints.removeAll()
        discovered.removeAll()
        outbox = MeetingHandoff.Outbox()
        saveQueue()
        problem = nil
        publishLinks()
    }

    // MARK: Phone queue

    func publish(_ snapshot: MeetingSnapshot) {
        guard role == .phone, active else { return }
        track(snapshot.meeting.id)
        outbox.publish(snapshot)
        drainAll()
    }

    func stop(_ id: UUID) {
        guard role == .phone else { return }
        outbox.stop(id)
        drainAll()
    }

    func publish(_ handoff: MeetingHandoff.Finalized) {
        guard role == .phone, outbox.publish(handoff) else { return }
        drainAll()
    }

    func track(_ id: UUID) {
        guard role == .phone, active, outbox.track(id) else { return }
        saveQueue()
    }

    private func acknowledge(_ id: UUID) {
        guard outbox.acknowledge(id) else { return }
        saveQueue()
    }

    private func saveQueue() {
        defaults?.set(outbox.unreceived.map(\.uuidString), forKey: Self.unreceivedKey)
    }

    // MARK: Listening and browsing

    private func listen(_ endpoint: MeetingHandoffEndpoint) {
        do {
            let listener = try NWListener(using: Self.parameters(endpoint.secret))
            listener.service = .init(name: endpoint.identity, type: Self.serviceType)
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { connection.cancel(); return }
                    self.handshakes[ObjectIdentifier(connection)] = connection
                    self.monitor(connection, for: endpoint)
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .failed(let error): self.listener = nil; self.problem = self.describe(error)
                    case .waiting(let error): self.problem = self.describe(error)
                    case .ready: self.problem = nil; self.onListening?()
                    default: break
                    }
                }
            }
            self.listener = listener
            listener.start(queue: Self.queue)
            dialHotspot(endpoint)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func stopListening() {
        listener?.cancel(); listener = nil
        dialing?.cancel(); dialing = nil
        for candidate in handshakes.values { candidate.cancel() }
        handshakes.removeAll()
        if role == .host {
            for link in links.values { link.close() }
            links.removeAll()
        }
    }

    private func browse() {
        let browsing = NWParameters.tcp
        browsing.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: browsing)
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            var found: [String: NWEndpoint] = [:]
            for result in results {
                if case .service(let name, _, _, _) = result.endpoint { found[name] = result.endpoint }
            }
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.discovered = found
                self.reconcile()
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .failed(let error): self.browser = nil; self.problem = self.describe(error)
                case .waiting(let error): self.problem = self.describe(error)
                case .ready: self.problem = nil
                default: break
                }
            }
        }
        self.browser = browser
        browser.start(queue: Self.queue)
    }

    /// Phone: one link per known endpoint that is advertised nearby. Links to removed or rotated keys close.
    private func reconcile() {
        guard role == .phone, active else { return }
        if browser == nil { browse() }
        listenOnHotspot()
        Self.log.info("reconcile endpoints=\(self.endpoints.count) discovered=\(self.discovered.count) links=\(self.links.count)")
        for (id, link) in links where endpoints[id] != link.endpoint {
            link.close()
            links[id] = nil
        }
        for endpoint in endpoints.values where links[endpoint.id] == nil {
            // Alternate Bonjour with the published routes: a Bonjour result can be unreachable (an iPhone sharing its
            // connection resolves the Mac to a path its own apps cannot use).
            let attempt = linkAttempts[endpoint.id, default: 0]
            linkAttempts[endpoint.id] = attempt + 1
            let bonjour = discovered[endpoint.identity]
            let preferRoute = bonjour == nil || attempt % 2 == 1
            guard let target = (preferRoute ? nextRoute(for: endpoint) ?? bonjour : bonjour) else { continue }
            Self.log.info("link attempt \(attempt) target=\(String(describing: target))")
            let connection = NWConnection(to: target, using: Self.parameters(endpoint.secret))
            let link = Link(endpoint)
            link.connection = connection
            links[endpoint.id] = link
            monitor(connection, for: endpoint)
        }
        publishLinks()
    }

    /// Phone: a direct route to a Mac Bonjour has not found, one at a time. After every route failed, the next round
    /// waits, so an unreachable Mac costs one short attempt every few seconds.
    private func nextRoute(for endpoint: MeetingHandoffEndpoint) -> NWEndpoint? {
        guard !endpoint.routes.isEmpty else { return nil }
        let attempt = routeAttempts[endpoint.id] ?? (0, .distantPast)
        let wait = attempt.notBefore.timeIntervalSinceNow
        guard wait <= 0 else {
            scheduleRetry(after: wait)
            return nil
        }
        let next = attempt.index + 1
        let roundDone = next % endpoint.routes.count == 0
        routeAttempts[endpoint.id] = (next, roundDone ? Date().addingTimeInterval(10) : .distantPast)
        let route = endpoint.routes[attempt.index % endpoint.routes.count]
        guard let colon = route.lastIndex(of: ":"), let number = UInt16(route[route.index(after: colon)...]),
              let port = NWEndpoint.Port(rawValue: number) else { return nil }
        return .hostPort(host: NWEndpoint.Host(String(route[..<colon])), port: port)
    }

    private func scheduleRetry(after seconds: TimeInterval) {
        guard retry == nil else { return }
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(seconds, 0.5)))
            guard !Task.isCancelled else { return }
            self?.retry = nil
            self?.reconcile()
        }
    }

    /// Host: `address:port` for each IPv4 address of this Mac's Wi-Fi, Ethernet and USB interfaces, once listening.
    func routes() -> [String] {
        guard role == .host, let port = listener?.port?.rawValue else { return [] }
        return Self.addresses().map { "\($0):\(port)" }
    }

    /// This Mac's routable IPv4 addresses on Wi-Fi, Ethernet and USB interfaces.
    private nonisolated static func addresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var found: Set<String> = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            let flags = Int32(entry.ifa_flags)
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  String(cString: entry.ifa_name).hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0,
                              NI_NUMERICHOST) == 0 else { continue }
            // Link-local addresses (a USB interface without DHCP) are not routable from the iPhone.
            guard !String(cString: host).hasPrefix("169.254.") else { continue }
            found.insert(String(cString: host))
        }
        return found.sorted()
    }

    // MARK: Personal Hotspot

    /// Phone: accept the Mac's call on the hotspot with the first known Mac's key.
    private func listenOnHotspot() {
        guard role == .phone, let endpoint = endpoints.values.sorted(by: { $0.id < $1.id }).first else { return }
        if let current = hotspotListener, current.endpoint == endpoint { return }
        hotspotListener?.listener.cancel(); hotspotListener = nil
        guard let port = NWEndpoint.Port(rawValue: Self.hotspotPort),
              let listener = try? NWListener(using: Self.parameters(endpoint.secret), on: port) else { return }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            Task { @MainActor in
                guard let self, let listener, self.hotspotListener?.listener === listener else { connection.cancel(); return }
                Self.log.info("hotspot connection accepted")
                self.handshakes[ObjectIdentifier(connection)] = connection
                self.monitor(connection, for: endpoint)
            }
        }
        listener.stateUpdateHandler = { state in Self.log.info("hotspot listener \(String(describing: state))") }
        hotspotListener = (listener, endpoint)
        listener.start(queue: Self.queue)
    }

    /// Host: while no iPhone is linked and this Mac has a hotspot address, call the iPhone every few seconds.
    private func dialHotspot(_ endpoint: MeetingHandoffEndpoint) {
        dialing?.cancel()
        dialing = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.active, self.endpoints[endpoint.id] == endpoint else { return }
                if self.links.isEmpty, self.handshakes.isEmpty,
                   Self.addresses().contains(where: { $0.hasPrefix(Self.hotspotPrefix) }),
                   let port = NWEndpoint.Port(rawValue: Self.hotspotPort) {
                    let connection = NWConnection(to: .hostPort(host: NWEndpoint.Host(Self.hotspotGateway), port: port),
                                                  using: Self.parameters(endpoint.secret))
                    self.handshakes[ObjectIdentifier(connection)] = connection
                    self.monitor(connection, for: endpoint)
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    // MARK: Links

    private func monitor(_ candidate: NWConnection, for endpoint: MeetingHandoffEndpoint) {
        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            Task { @MainActor in
                guard let self, let candidate else { return }
                switch state {
                case .ready: self.ready(candidate, endpoint)
                case .failed, .cancelled, .waiting:
                    Self.log.info("link lost state=\(String(describing: state))")
                    self.lost(candidate)
                default: break
                }
            }
        }
        candidate.start(queue: Self.queue)
        // A path can hang before TCP connects or before TLS finishes; give up and try the next way in.
        guard role == .phone else { return }
        Task { [weak self, weak candidate] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, let candidate, let link = self.links[endpoint.id], link.connection === candidate,
                  !link.ready else { return }
            Self.log.info("link attempt timed out")
            self.lost(candidate)
        }
    }

    private func ready(_ candidate: NWConnection, _ endpoint: MeetingHandoffEndpoint) {
        handshakes[ObjectIdentifier(candidate)] = nil
        guard endpoints[endpoint.id] == endpoint,
              let metadata = candidate.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
              sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata.securityProtocolMetadata) == Self.pairedCipher
        else { lost(candidate); return }
        let link: Link
        switch role {
        case .host:
            // One iPhone at a time: a new link replaces the previous one.
            links[endpoint.id]?.close()
            link = Link(endpoint)
            link.connection = candidate
            links[endpoint.id] = link
        case .phone:
            if let existing = links[endpoint.id], existing.connection === candidate {
                link = existing
            } else if links[endpoint.id]?.ready != true {
                // The Mac dialed in over the hotspot; it replaces an outgoing attempt still pending.
                links[endpoint.id]?.close()
                link = Link(endpoint)
                link.connection = candidate
                links[endpoint.id] = link
            } else { candidate.cancel(); return }
            routeAttempts[endpoint.id] = nil
            Self.log.info("link ready")
            outbox.connect(endpoint.id)
        }
        link.ready = true
        link.receiving = Task { [weak self] in await self?.receive(from: candidate, on: link) }
        publishLinks()
        drain(link)
    }

    private func lost(_ candidate: NWConnection) {
        handshakes[ObjectIdentifier(candidate)] = nil
        candidate.cancel()
        guard let (id, link) = links.first(where: { $0.value.connection === candidate }) else { return }
        link.close()
        links[id] = nil
        publishLinks()
        guard role == .phone else { return }
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.retry = nil
            self?.reconcile()
        }
    }

    private func publishLinks() {
        let names = links.values.filter(\.ready).map(\.endpoint.name).sorted()
        let wasConnected = connected
        if names != connectedNames { connectedNames = names }
        if wasConnected, names.isEmpty { onDisconnect?() }
    }

    private func drainAll() {
        for link in links.values { drain(link) }
    }

    private func drain(_ link: Link) {
        guard role == .phone, link.ready, let connection = link.connection, link.sending == nil else { return }
        link.sending = Task { [weak self] in await self?.send(on: connection, link: link) }
    }

    private func send(on candidate: NWConnection, link: Link) async {
        defer { if link.connection === candidate { link.sending = nil } }
        let id = link.endpoint.id
        do {
            while !Task.isCancelled, link.connection === candidate, let item = outbox.next(for: id) {
                try await Self.write(item.message, to: candidate)
                guard link.connection === candidate else { return }
                outbox.sent(item, on: id)
            }
        } catch { lost(candidate) }
    }

    private func receive(from candidate: NWConnection, on link: Link) async {
        do {
            while !Task.isCancelled && link.connection === candidate {
                let header = try await Self.read(4, from: candidate)
                let length = header.reduce(0) { ($0 << 8) | Int($1) }
                guard length > 0, length <= Self.maximumFrame else { throw Failure.invalidFrame }
                let data = try await Self.read(length, from: candidate)
                let message = try JSONDecoder().decode(MeetingHandoff.Message.self, from: data)
                guard !Task.isCancelled, link.connection === candidate else { return }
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

    // MARK: Wire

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

    /// The Bonjour service name and TLS PSK identity of a key. Reveals nothing about the key.
    nonisolated static func identity(_ secret: Data) -> String {
        SHA256.hash(data: secret).prefix(16).map { String(format: "%02x", $0) }.joined()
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
        // A direct route to a Mac on another network must fail fast, not after the system's minute-long timeout.
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 5
        let parameters = NWParameters(tls: tls, tcp: tcp)
        // Peer-to-peer Wi-Fi reaches a Mac with no shared network, e.g. one on the iPhone's own Personal Hotspot,
        // which iOS does not route app traffic to.
        parameters.includePeerToPeer = true
        return parameters
    }

    private func describe(_ error: NWError) -> String {
        if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
            return role == .phone
                ? "Allow Local Network for Legato in Settings to stream meetings live."
                : "Allow Legato under System Settings, Privacy & Security, Local Network to receive meetings live."
        }
        return error.localizedDescription
    }

    /// One verified (or verifying) connection to an endpoint.
    @MainActor private final class Link {
        let endpoint: MeetingHandoffEndpoint
        var connection: NWConnection?
        var ready = false
        var receiving: Task<Void, Never>?
        var sending: Task<Void, Never>?

        init(_ endpoint: MeetingHandoffEndpoint) { self.endpoint = endpoint }

        func close() {
            let current = connection
            connection = nil
            ready = false
            current?.cancel()
            receiving?.cancel(); receiving = nil
            sending?.cancel(); sending = nil
        }
    }

    private enum Failure: LocalizedError {
        case invalidFrame, unavailable

        var errorDescription: String? {
            switch self {
            case .invalidFrame: "The meeting connection closed."
            case .unavailable: "The Mac could not save the meeting."
            }
        }
    }
}
