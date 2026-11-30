import Foundation
import LegatoCore
import LegatoKeyboardCore
import os

enum PreviewTransitionOutcome: String, Codable {
    case completed, cancelled, simplified, reduceMotion, unchanged
}

struct PreviewTransitionDiagnostic {
    let id: UUID
    let context: PreviewDiagnostics.Context
}

/// A bounded, metadata-only trail for Magic preview failures on internal iPhone builds. App Group files
/// keep the last events even if the keyboard process stops before the app can read from the link again.
@MainActor
final class PreviewDiagnostics {
    enum Event: String, Codable {
        case controllerCreated, willAppear, willDisappear, didDisappear, controllerTornDown, memoryWarning, autoFillSwitch
        case requestIssued, requestReceived, snapshotPublished, snapshotReceived, transitionStarted, transitionMounted, transitionEnded
        case historySaved, historyWriteFailed
        /// The preview should show text but evidently does not (`PreviewBlank`); the host's session with the keyboard ended
        /// or a new one began; the process recycle checks (#342).
        case previewBlank, sessionEnded, sessionStarted, recycleWait, processRecycled
        /// A keyboard appeared while UIKit still had the process in the background; the keyboard ended it (`KeyboardForeground`).
        case foregroundRestored
        /// Words wait for cleanup but the preview drew them without the shimmer, or drew them without a scroll viewport
        /// (`PreviewShimmer`).
        case shimmerMissing
    }

    struct Context: Codable {
        var runID: UUID?
        var revision: Int?
        var unitID: Int?
        var operationID: UUID?
        var phase: PreviewDiagnosticRevision.Phase?
        var inputCharacters: Int?
        var resultCharacters: Int?

        init(runID: String? = nil, revision: Int? = nil, unitID: Int? = nil, operationID: UUID? = nil,
             inputCharacters: Int? = nil, resultCharacters: Int? = nil) {
            self.runID = runID.flatMap(UUID.init(uuidString:))
            self.revision = revision
            self.unitID = unitID
            self.operationID = operationID
            self.inputCharacters = inputCharacters
            self.resultCharacters = resultCharacters
        }

        init(_ preview: PreviewDiagnosticRevision) {
            runID = preview.runID
            revision = preview.revision
            unitID = preview.unitID
            operationID = preview.operationID
            phase = preview.phase
            inputCharacters = preview.inputCharacters
            resultCharacters = preview.resultCharacters
        }
    }

    struct Keyboard: Codable {
        let controller: UUID
        let appearance: Int
        let visible: Bool
    }

    enum Role: String, Codable { case app, keyboard, harness }

    /// Why a shown preview counts as blank, and what would name the cause: the text against the glyphs the renderer drew, whether
    /// it drew at all since the text changed, where the text sits against the scroll viewport, and whether the view is on screen.
    /// Lengths and geometry only, never the text.
    struct PreviewBlank: Codable {
        enum Reason: String, Codable { case drawStall, noGlyphs, offViewport, detached, noInk }
        var reasons: [Reason]
        var textCharacters: Int
        var revealHidden: Int
        var draws: Int
        var drawsSinceChange: Int
        var msSinceDraw: Int?
        var laidOutGlyphs: Int
        var drawnGlyphs: Int
        var textMinY: Double?
        var textMaxY: Double?
        var viewportMinY: Double?
        var viewportMaxY: Double?
        var scrollOffset: Double
        var contentHeight: Double
        var containerHeight: Double
        var inWindow: Bool?
        var viewAlpha: Double?
        var viewHidden: Bool?
        var hostAlpha: Double?
        var hostHidden: Bool?
        /// The share of the preview's pixels that differ from its background, from a snapshot; nil when not sampled.
        var ink: Double?
    }

    /// A preview asked to shimmer, one second of drawing: why the waiting words may not have shimmered. Counts and geometry only.
    /// `noViewport`: the scroll viewport was never reported or empty (effects then draw on every line rather than none);
    /// `noWaitingGlyphs`: no glyph drawn carried the waiting role; `culled`: waiting glyphs drew but none with the shimmer;
    /// `timelineStalled`: fewer frames than the animation timeline should give.
    struct PreviewShimmer: Codable {
        enum Reason: String, Codable { case noViewport, noWaitingGlyphs, culled, timelineStalled }
        var reasons: [Reason]
        var waitingCharacters: Int
        var waitingDrawn: Int
        var shimmered: Int
        var drawsInSecond: Int
        var textMinY: Double?
        var textMaxY: Double?
        var viewportMinY: Double?
        var viewportMaxY: Double?
        /// This process's one-second checks while shimmering, and how many found a reason.
        var checks: Int
        var misses: Int
    }

    /// A recycle check that found the process unhealthy (`KeyboardRecyclePolicy`).
    struct Recycle: Codable {
        var reason: KeyboardRecyclePolicy.Reason
        var blocker: KeyboardRecyclePolicy.Blocker?
        var owesWork: Bool
    }

    static let app = PreviewDiagnostics(.app)
    #if APP_TARGET
    static let keyboard = PreviewDiagnostics(.harness)
    #else
    static let keyboard = PreviewDiagnostics(.keyboard)
    #endif

    private let role: Role

    private init(_ role: Role) { self.role = role }

    #if DEBUG || LEGATO_INTERNAL
    private struct Entry: Encodable {
        let event: Event
        let role: Role
        let atMs: Int64
        let pid: Int32
        let processInstance: UUID
        let context: Context
        let keyboard: Keyboard?
        let command: RequestCommand?
        let transitionID: UUID?
        let outcome: PreviewTransitionOutcome?
        let footprintBytes: UInt64?
        let availableBytes: Int?
        let process: KeyboardProcess.Census?
        let blank: PreviewBlank?
        let shimmer: PreviewShimmer?
        let recycle: Recycle?
    }

    private static let log = Logger(subsystem: RuntimeIdentity.current.notificationNamespace, category: "magic-preview")
    private static let pid = ProcessInfo.processInfo.processIdentifier
    private static let processInstance = UUID()
    private let encoder = JSONEncoder()
    private lazy var file: RotatingLineFile = {
        let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: LinkChannel.appGroupID)?
            .appending(path: "Library/Caches", directoryHint: .isDirectory) ?? .cachesDirectory
        let base = "magic-preview-\(role.rawValue)"
        return RotatingLineFile(directory: directory, fileName: "\(base).jsonl", previousFileName: "\(base).previous.jsonl",
                                rotateBytes: 64 * 1024)
    }()

    #endif

    func record(_ event: Event, context: Context = .init(), keyboard: Keyboard? = nil, command: RequestCommand? = nil,
                transitionID: UUID? = nil, outcome: PreviewTransitionOutcome? = nil, sampleMemory: Bool = false,
                census: Bool = false, blank: PreviewBlank? = nil, shimmer: PreviewShimmer? = nil,
                recycle: Recycle? = nil) {
        #if DEBUG || LEGATO_INTERNAL
        let value = Entry(event: event, role: role, atMs: Int64(Date().timeIntervalSince1970 * 1000), pid: Self.pid,
                          processInstance: Self.processInstance, context: context, keyboard: keyboard, command: command,
                          transitionID: transitionID, outcome: outcome, footprintBytes: sampleMemory ? KeyboardProcess.footprint() : nil,
                          availableBytes: sampleMemory ? KeyboardProcess.availableMemory : nil,
                          process: census ? KeyboardProcess.census : nil, blank: blank, shimmer: shimmer,
                          recycle: recycle)
        guard var data = try? encoder.encode(value) else { return }
        Self.log.notice("\(String(decoding: data, as: UTF8.self), privacy: .public)")
        data.append(0x0A)
        // Submit the write before proceeding to the next transition step. The process can be killed before any queued work runs.
        file.append(data)
        #endif
    }
}
