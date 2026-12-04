import CloudKit
import CryptoKit
import Foundation
import LegatoCore

/// One-way delivery of finalized iPhone meetings to a Mac in the same private CloudKit database, and the Macs' live
/// handoff keys (`MacEndpoint` records) in the same per-account zone.
/// The local meeting store owns the original throughout. The outbox survives an app restart.
actor MeetingCloudHandoff {
    enum Role: Sendable { case send, receive }

    enum SyncError: LocalizedError {
        case unconfigured, signedOut, accountChanged, invalidRecord

        var errorDescription: String? {
            switch self {
            case .unconfigured: "Meeting handoff is unavailable in this build."
            case .signedOut: "Sign in to iCloud to hand off meetings."
            case .accountChanged: "The iCloud account changed. Turn meeting handoff off and on to use the new account."
            case .invalidRecord: "An iCloud meeting could not be read."
            }
        }
    }

    private static let containerIdentifier: String? = {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "LegatoMeetingCloudContainer") as? String,
              value.hasPrefix("iCloud.") else { return nil }
        return value
    }()
    static var isConfigured: Bool { containerIdentifier != nil }

    private static let recordType = "FinalizedMeeting"
    private static let assetKey = "snapshot"
    private static let endpointType = "MacEndpoint"
    private static let nameKey = "name"
    private static let secretKey = "secret"
    private static let routesKey = "routes"
    private let root: URL
    private let role: Role
    private var account: String?
    private var generation = UUID()
    private var syncing = false
    private var retryAfter: Date?
    private var fetchingEndpoints = false
    private var endpointToken: CKServerChangeToken?
    private var endpointCache: [String: MeetingHandoffEndpoint] = [:]

    var isEnabled: Bool { Self.isConfigured && account != nil }

    init(root: URL, role: Role) {
        self.root = root
        self.role = role
        if let stored = try? String(contentsOf: root.appending(path: "account"), encoding: .utf8),
           stored.count == 64, stored.allSatisfy(\.isHexDigit) {
            account = stored
        }
    }

    func enable() async throws {
        let container = try makeContainer()
        let currentGeneration = generation
        let newAccount = try await accountID(for: container)
        try ensureCurrent(currentGeneration)
        try PrivateFiles.createDirectory(root)
        try PrivateFiles.write(Data(newAccount.utf8), to: root.appending(path: "account"))
        account = newAccount
        generation = UUID()
        retryAfter = nil
        resetEndpoints()
    }

    func disable() throws {
        do {
            try FileManager.default.removeItem(at: root.appending(path: "account"))
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Opt-out also works if there was no saved opt-in.
        }
        account = nil
        generation = UUID()
        resetEndpoints()
    }

    private func resetEndpoints() {
        endpointToken = nil
        endpointCache = [:]
    }

    /// Mac: publishes this Mac's live handoff key. The key is an encrypted field; a newer key replaces the record.
    func publish(_ endpoint: MeetingHandoffEndpoint) async throws {
        guard role == .receive, isEnabled, let account else { return }
        let currentGeneration = generation
        let container = try makeContainer()
        try await verifyAccount(account, generation: currentGeneration, container: container)
        let zoneID = zoneID(for: account)
        try await ensureZone(zoneID, account: account, generation: currentGeneration, container: container)
        let id = CKRecord.ID(recordName: endpoint.id, zoneID: zoneID)
        let record = CKRecord(recordType: Self.endpointType, recordID: id)
        record[Self.nameKey] = endpoint.name
        record.encryptedValues[Self.secretKey] = endpoint.secret
        record[Self.routesKey] = endpoint.routes
        let result = try await container.privateCloudDatabase.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
        guard let save = result.saveResults[id] else { throw SyncError.invalidRecord }
        _ = try save.get()
    }

    /// Mac: removes this Mac's key so iPhones stop looking for it. A missing zone or record counts as removed.
    func withdraw(endpointID: String) async throws {
        guard role == .receive, isEnabled, let account else { return }
        let currentGeneration = generation
        let container = try makeContainer()
        try await verifyAccount(account, generation: currentGeneration, container: container)
        let id = CKRecord.ID(recordName: endpointID, zoneID: zoneID(for: account))
        do {
            let result = try await container.privateCloudDatabase.modifyRecords(saving: [], deleting: [id])
            try result.deleteResults[id]?.get()
        } catch let error as CKError where [.zoneNotFound, .userDeletedZone, .unknownItem].contains(error.code) {
            return
        }
    }

    /// iPhone: the Macs on this account with handoff on. After the first call only the zone's changes are read.
    /// Records of other types (finished meetings) are skipped without their assets.
    func endpoints() async throws -> [MeetingHandoffEndpoint] {
        guard role == .send, isEnabled, let account, !fetchingEndpoints else { return sortedEndpoints() }
        fetchingEndpoints = true
        defer { fetchingEndpoints = false }
        let currentGeneration = generation
        let container = try makeContainer()
        let zoneID = zoneID(for: account)
        var token = endpointToken
        var cache = endpointCache
        while true {
            try ensureCurrent(currentGeneration)
            do {
                let page = try await container.privateCloudDatabase.recordZoneChanges(
                    inZoneWith: zoneID, since: token, desiredKeys: [Self.nameKey, Self.secretKey, Self.routesKey], resultsLimit: nil)
                try await verifyAccount(account, generation: currentGeneration, container: container)
                for (id, result) in page.modificationResultsByID {
                    guard let record = try? result.get().record, record.recordType == Self.endpointType else { continue }
                    if let name = record[Self.nameKey] as? String,
                       let secret = record.encryptedValues[Self.secretKey] as? Data, secret.count == 32 {
                        cache[id.recordName] = MeetingHandoffEndpoint(id: id.recordName, name: name, secret: secret,
                                                                       routes: record[Self.routesKey] as? [String] ?? [])
                    } else {
                        cache[id.recordName] = nil
                    }
                }
                for deletion in page.deletions { cache[deletion.recordID.recordName] = nil }
                token = page.changeToken
                if !page.moreComing { break }
            } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
                // No Mac or meeting has created the zone yet.
                cache = [:]
                token = nil
                break
            } catch let error as CKError where error.code == .changeTokenExpired && token != nil {
                token = nil
                cache = [:]
            }
        }
        try ensureCurrent(currentGeneration)
        endpointToken = token
        endpointCache = cache
        return sortedEndpoints()
    }

    private func sortedEndpoints() -> [MeetingHandoffEndpoint] {
        endpointCache.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    func enqueue(id: UUID, payload: Data) throws {
        guard role == .send, isEnabled, let account else { return }
        let folder = accountFolder(account)
        let receipt = folder.appending(path: "Sent", directoryHint: .isDirectory).appending(path: id.uuidString)
        if (try? Data(contentsOf: receipt)) == Data(SHA256.hash(data: payload)) { return }
        let outbox = folder.appending(path: "Outgoing", directoryHint: .isDirectory)
        try PrivateFiles.createDirectory(outbox)
        let entry = outbox.appending(path: id.uuidString).appendingPathExtension("json")
        if (try? Data(contentsOf: entry)) != payload {
            try PrivateFiles.write(payload, to: entry)
        }
    }

    func sync(importing: @Sendable (UUID, Data) async throws -> Void = { _, _ in }) async throws {
        guard isEnabled, let account, !syncing, retryAfter.map({ $0 <= Date() }) ?? true else { return }
        syncing = true
        defer { syncing = false }
        let currentGeneration = generation
        let container = try makeContainer()
        do {
            try await verifyAccount(account, generation: currentGeneration, container: container)
            switch role {
            case .send:
                try await upload(account: account, generation: currentGeneration, container: container)
            case .receive:
                try await download(account: account, generation: currentGeneration, container: container, importing: importing)
            }
            retryAfter = nil
        } catch {
            if let delay = (error as? CKError)?.retryAfterSeconds {
                retryAfter = Date().addingTimeInterval(delay)
            }
            throw error
        }
    }

    private func upload(account: String, generation: UUID, container: CKContainer) async throws {
        let folder = accountFolder(account)
        let outbox = folder.appending(path: "Outgoing", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: outbox.path) else { return }
        let files = try FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        guard !files.isEmpty else { return }
        let receipts = folder.appending(path: "Sent", directoryHint: .isDirectory)
        try PrivateFiles.createDirectory(receipts)
        let database = container.privateCloudDatabase
        let zoneID = zoneID(for: account)
        try await ensureZone(zoneID, account: account, generation: generation, container: container)
        for file in files {
            guard let meetingID = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            try await verifyAccount(account, generation: generation, container: container)
            let payload = try Data(contentsOf: file)
            // CKAsset reads the file asynchronously. A new snapshot can replace its queue entry meanwhile.
            let uploadFile = outbox.appending(path: meetingID.uuidString).appendingPathExtension("upload")
            try PrivateFiles.write(payload, to: uploadFile)
            defer { try? FileManager.default.removeItem(at: uploadFile) }
            let id = CKRecord.ID(recordName: meetingID.uuidString, zoneID: zoneID)
            let record = CKRecord(recordType: Self.recordType, recordID: id)
            record[Self.assetKey] = CKAsset(fileURL: uploadFile)
            let result = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
            guard let save = result.saveResults[id] else { throw SyncError.invalidRecord }
            _ = try save.get()
            try await verifyAccount(account, generation: generation, container: container)
            try PrivateFiles.write(Data(SHA256.hash(data: payload)), to: receipts.appending(path: meetingID.uuidString))
            if try Data(contentsOf: file) == payload {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    private func download(
        account: String, generation: UUID, container: CKContainer, importing: @Sendable (UUID, Data) async throws -> Void
    ) async throws {
        let folder = accountFolder(account)
        let tokenFile = folder.appending(path: "Token")
        try PrivateFiles.createDirectory(folder)
        var token = (try? Data(contentsOf: tokenFile)).flatMap {
            try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0)
        }
        let database = container.privateCloudDatabase
        let zoneID = zoneID(for: account)
        while true {
            try ensureCurrent(generation)
            do {
                let page = try await database.recordZoneChanges(inZoneWith: zoneID, since: token,
                                                                desiredKeys: [Self.assetKey], resultsLimit: nil)
                try await verifyAccount(account, generation: generation, container: container)
                for result in page.modificationResultsByID.values {
                    try ensureCurrent(generation)
                    let record = try result.get().record
                    // The zone also holds the Macs' `MacEndpoint` records.
                    guard record.recordType == Self.recordType else { continue }
                    guard let id = UUID(uuidString: record.recordID.recordName),
                          let url = (record[Self.assetKey] as? CKAsset)?.fileURL else { throw SyncError.invalidRecord }
                    try await importing(id, Data(contentsOf: url))
                }
                // Advance only after the importer commits. Replaying a page uses the same meeting IDs.
                try ensureCurrent(generation)
                let data = try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
                try PrivateFiles.write(data, to: tokenFile)
                if !page.moreComing { return }
                token = page.changeToken
            } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
                // Before the first upload there is no zone. Removing a CloudKit copy keeps the local meeting.
                try? FileManager.default.removeItem(at: tokenFile)
                return
            } catch let error as CKError where error.code == .changeTokenExpired && token != nil {
                token = nil
            }
        }
    }

    private func ensureZone(_ zoneID: CKRecordZone.ID, account: String, generation: UUID, container: CKContainer) async throws {
        let database = container.privateCloudDatabase
        do {
            _ = try await database.recordZone(for: zoneID)
        } catch let error as CKError where error.code == .zoneNotFound {
            try await verifyAccount(account, generation: generation, container: container)
            _ = try await database.save(CKRecordZone(zoneID: zoneID))
        }
    }

    private func makeContainer() throws -> CKContainer {
        guard let identifier = Self.containerIdentifier else { throw SyncError.unconfigured }
        return CKContainer(identifier: identifier)
    }

    private func accountFolder(_ account: String) -> URL {
        root.appending(path: account, directoryHint: .isDirectory)
    }

    private func zoneID(for account: String) -> CKRecordZone.ID {
        // A request queued near an account change still names the original account's zone.
        CKRecordZone.ID(zoneName: "MeetingHandoff-\(account)", ownerName: CKCurrentUserDefaultName)
    }

    private func accountID(for container: CKContainer) async throws -> String {
        guard try await container.accountStatus() == .available else { throw SyncError.signedOut }
        let user = try await container.userRecordID()
        let identity = "\(container.containerIdentifier ?? "")\n\(user.recordName)"
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func verifyAccount(_ account: String, generation: UUID, container: CKContainer) async throws {
        let current = try await accountID(for: container)
        try ensureCurrent(generation)
        guard current == account else { throw SyncError.accountChanged }
    }

    private func ensureCurrent(_ generation: UUID) throws {
        try Task.checkCancellation()
        guard generation == self.generation else { throw CancellationError() }
    }
}
