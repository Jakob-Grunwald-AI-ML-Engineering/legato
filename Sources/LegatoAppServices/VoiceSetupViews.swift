import CoreTransferable
import Foundation
import LegatoSoniox
import LegatoVoiceIdentity
import SwiftUI
import UniformTypeIdentifiers

/// The wording of the voice setup, shared by the iPhone and Mac settings. Settings are only names: the copy never asks
/// the user to change how they speak. Durations come from ``VoiceReadingScript``, so the copy says what the recording does.
public enum VoiceSetupCopy {
    private static let settingReading = Int(VoiceReadingScript.settingReadingSeconds)
    private static let quiet = Int(VoiceReadingScript.quietSeconds)

    public static let toggle = "Reduce background voices (experimental)"
    public static let setupButton = "Set up your voice"
    public static let notSetUp = "Set up your voice once: alone in a quiet room, read a few sentences aloud for about a minute."
    public static let saved = "Your voice is saved on this device."
    /// The line under the option: nil while the saved voice waits for an update (``modelUpdated`` says so instead).
    public static func status(hasProfile: Bool, needsUpdate: Bool) -> String? {
        needsUpdate ? nil : hasProfile ? saved : notSetUp
    }
    public static let setUpFirst = "Set up your voice first."
    /// Under the option; the model download is mentioned only before the first setup, which downloads it.
    public static func about(hasProfile: Bool) -> String {
        "Quietly reduces background voices while prioritizing your speech, without holding text back. Experimental: other voices may still get through."
            + (hasProfile ? "" : " First setup downloads a model.")
            + " While you record your voice, your reading goes to Soniox so Legato can follow along, as in dictation. Only your voice is saved locally; recordings are kept only if you keep them for testing. Changes apply to the next take. Meetings keep every speaker."
    }
    public static let settingsHeader = "Settings"
    public static var settingsAbout: String {
        "Record your voice where you often dictate, whenever you are there: read the sentences as you normally would, and stay quiet when asked. Each recording is about \(settingReading) seconds of reading and two \(quiet)-second quiet pauses, about a minute in all. The microphone in use is detected and kept with the recording; record again any time."
    }
    public static let addSetting = "Add your own…"
    public static let addSettingTitle = "Name this setting"
    public static let addSettingPlaceholder = "For example: Café"
    public static let nameTaken = "Choose a name that is not in the list yet."
    /// Add stays disabled until a name is typed.
    public static func isValidSettingName(_ name: String) -> Bool { !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    public static let keepRecordings = "Keep recordings for testing"
    public static let recordingsAbout = "Saves each setup and setting recording that saved your voice on this device, with its sentences, so it can be exported and replayed on a Mac. Off: recordings stay in memory and are discarded."
    /// Next to the switch while it is off and recordings are kept.
    public static let recordingsStay = "Recordings already kept stay until you delete them."
    public static let deleteRecordings = "Delete kept recordings"
    public static let deleteRecordingsAbout = "Deletes every kept recording from this device. Your voice and its settings stay."
    public static let recordingsDeleted = "Kept recordings deleted."
    public static let exportAll = "Export all recordings"
    public static let saveToFolder = "Save to folder…"
    public static let shareRecording = "Share this recording"
    public static let saveFailed = "The recordings could not be saved. Try again, or choose another folder."
    public static func savedFile(_ url: URL) -> String {
        "Saved \(url.lastPathComponent) in \(url.deletingLastPathComponent().lastPathComponent)."
    }
    // A voice saved with an earlier voice model.
    public static let modelUpdated = "The voice model was updated. Update your voice to reduce background voices again: Legato downloads the new model and rebuilds your voice from your kept recordings."
    public static let updateVoice = "Update voice"
    public static let updating = "Downloading the new voice model and updating your voice…"
    /// After Update voice: `remaining` profiles are on the new model; `dropped` had no kept recording to rebuild from.
    public static func updated(remaining: Int, recordAgain dropped: [VoiceProfile]) -> String {
        let names = dropped.map { "\($0.situationName) (\($0.route.displayName))" }
        guard !names.isEmpty else { return "Your voice is updated." }
        guard remaining > 0 else {
            return "No recordings were kept to update your voice from, so Reduce background voices is off. Record \(list(names)) again."
        }
        return "Your voice is updated. Record \(list(names)) again: no recording was kept for \(names.count == 1 ? "it" : "them")."
    }
    public static func updateFailed(_ error: any Error) -> String { "Your voice could not be updated. \(error.localizedDescription)" }
    public static let deleteVoice = "Delete voice"
    public static let deleteVoiceAbout = "Deletes your voice, every setting recording and kept recording, and turns Reduce background voices off."
    public static let deleted = "Your voice and its recordings are deleted. Reduce background voices is off."
    public static func recordButton(_ row: VoiceSituationRow) -> String { row.isRecorded ? "Record again" : "Record" }
    public static func recordingTitle(_ entry: VoiceRecordingStore.Entry) -> String {
        "\(entry.sidecar.title) · \(entry.sidecar.route.displayName)"
    }
    public static func recordingDetail(_ entry: VoiceRecordingStore.Entry) -> String {
        "\(entry.sidecar.date.formatted(date: .abbreviated, time: .shortened)) · \(Int(entry.seconds.rounded())) s"
    }

    // The recording sheet.
    public static func introduction(firstSetup: Bool) -> String {
        (firstSetup
            ? "Find a quiet room where you are alone. You will read sentences aloud for about a minute, one at a time, in your normal voice."
            : "Speak as you normally would here. You will read sentences aloud for about \(settingReading) seconds and stay quiet twice for \(quiet) seconds, so the room is heard as it is.")
            + " " + privacy
    }
    /// What happens to the reading, on the recording sheet.
    public static let privacy = "Your reading goes to Soniox so Legato can follow along, as in dictation. Legato keeps no audio unless Keep recordings for testing is on."
    public static let firstSentence = "First sentence"
    public static let start = "Start"
    public static let startHint = "Recording starts when you press Start. Once you have read a sentence, the next one follows; Next sentence moves on at once."
    public static func hint(_ hint: VoiceCaptureSchedule.Hint) -> String {
        switch hint {
        case .readAloud: "Read the sentence aloud. Or press Next sentence to skip it."
        case .finishWithPause: "Finished the sentence? Press Next sentence. Otherwise just keep reading."
        }
    }
    public static let readAloud = "Read aloud"
    public static let nextSentence = "Next sentence"
    public static let stayQuiet = "Stay quiet"
    public static let stayQuietDetail = "Let the room sound as it usually does."
    public static func sentence(_ number: Int, of count: Int) -> String { "Sentence \(number) of \(count)" }
    public static func pause(_ number: Int, of count: Int) -> String { "Quiet pause \(number) of \(count)" }
    /// Under the sentence when the dictation engine cannot follow the reading; `reason` is ``followAlongCause(_:connected:)``.
    public static func notFollowing(_ reason: String) -> String {
        "Legato can't follow along right now. \(reason) Press Next sentence after each sentence."
    }
    /// Why the engine cannot follow, in dictation's wording for the cause (``SonioxError``): no key, a rejected key,
    /// exhausted credits, no connection. A stream that had answered and then dropped (`connected`) lost its connection.
    public static func followAlongCause(_ error: SonioxError, connected: Bool) -> String {
        if connected, [.network, .notConnected, .timeout, .invalidResponse].contains(error) { return connectionLost }
        return error.localizedDescription
    }
    public static let connectionLost = "The connection to Soniox was lost."
    public static let preparing = "Downloading and preparing the voice model…"
    public static let requestingMicrophone = "Requesting microphone access…"
    public static let startingMicrophone = "Starting the microphone…"
    public static func saving(firstSetup: Bool, name: String) -> String { firstSetup ? "Saving your voice…" : "Saving \(name)…" }
    public static func recorded(firstSetup: Bool, name: String, route: String) -> String {
        firstSetup ? "Your voice is set up and Reduce background voices is on. Record the places where you often dictate to help it further."
            : "Saved \(name) with \(route)."
    }
    /// Before saving a setting whose voice is unlike the saved one.
    public static let differentVoice = "This sounds different from your other recordings. If someone else was reading, record again: keeping it lets their voice through too."
    public static let recordAgain = "Record again"
    public static let keepIt = "Keep it"
    public static let tryAgain = "Try again"
    public static let done = "Done"

    // Why a recording failed.
    public static let microphonePermission = "Allow microphone access in system Settings, then try recording again."
    public static let microphoneBusy = "Finish the dictation or meeting in progress, then record your voice."
    public static let interrupted = "The microphone stopped sending sound, so the recording ended. Check the microphone and try again."
    #if os(macOS)
    public static let noMicrophone = "No microphone could record. Connect one, or choose one under Dictation microphone, then try again."
    #else
    public static let noMicrophone = "No microphone could record. Connect one, then try again."
    #endif
    public static func tooLong(minutes: Int) -> String {
        "The recording stopped after \(minutes) minutes, with too little read to save. Read each sentence aloud and press Next sentence when one does not move on by itself, then try again."
    }
    /// Before the saved message when the cap stopped a recording that still had enough reading.
    public static func recordedAtCap(minutes: Int, sentences: [Int], of count: Int) -> String {
        "The recording stopped after \(minutes) minutes, so only \(sentences.count == 1 ? "sentence" : "sentences") \(list(sentences)) of \(count) \(sentences.count == 1 ? "was" : "were") used."
    }
    /// "1, 2 and 4"
    static func list(_ numbers: [Int]) -> String { list(numbers.map(String.init)) }
    static func list(_ words: [String]) -> String {
        guard words.count > 1 else { return words.first ?? "" }
        return words.dropLast().joined(separator: ", ") + " and " + words[words.count - 1]
    }
    public static func tooLittleSpeech(firstSetup: Bool, name: String) -> String {
        "Too little speech was heard to \(firstSetup ? "set up your voice" : "save \(name)"). Read each sentence aloud clearly, then try again."
    }
}

extension VoiceEnrollmentController {
    /// The Reduce background voices toggle: on only with a saved voice. Before setup, a tap explains why it stays off.
    public func optionBinding(_ stored: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { stored.wrappedValue && self.hasProfile }, set: { on in
            guard self.hasProfile else { self.explainSetupFirst(); return }
            self.clearNotice(); stored.wrappedValue = on
        })
    }
}

/// A zip of kept voice recordings, made only when the share sheet or Save to folder asks for it.
public struct VoiceRecordingExport: Transferable, Sendable {
    /// The file name without `.zip`.
    public let name: String
    /// What the share sheet shows.
    public let title: String
    let make: @Sendable () throws -> URL
    public init(name: String, title: String, make: @escaping @Sendable () throws -> URL) {
        self.name = name; self.title = title; self.make = make
    }
    public var fileName: String { name + ".zip" }
    public var preview: SharePreview<Image, Image> {
        SharePreview(title, image: Image(systemName: "waveform"), icon: Image(systemName: "doc.zipper"))
    }
    /// Makes the zip and writes it to `destination`, replacing a file there.
    public func write(to destination: URL) throws {
        let zip = try make()
        defer { try? FileManager.default.removeItem(at: zip) }
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.copyItem(at: zip, to: destination)
    }
    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .zip) { export in SentTransferredFile(try export.make()) }
            .suggestedFileName { $0.fileName }
    }
}

/// The guided recording, shown in a sheet on iPhone and Mac: the first sentence and Start, then one sentence at a
/// time, the quiet countdown and progress, and the outcome. The progress views observe ``VoiceCaptureMeter`` on
/// their own, so its updates redraw only them.
public struct VoiceRecordingGuideView: View {
    let controller: VoiceEnrollmentController
    public init(controller: VoiceEnrollmentController) { self.controller = controller }

    public var body: some View {
        VStack(spacing: 18) {
            if let guide = controller.guide {
                Text(guide.title).font(.title2.weight(.semibold))
                if let route = guide.routeName {
                    Label(route, systemImage: "mic").font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("voiceGuide.route")
                }
                content(guide)
                if guide.isActive {
                    Button("Cancel", role: .cancel) { controller.cancel() }.accessibilityIdentifier("voiceGuide.cancel")
                }
            }
        }
        .padding(24)
        .frame(minWidth: 320, idealWidth: 460, minHeight: 380)
    }

    @ViewBuilder private func content(_ guide: VoiceGuide) -> some View {
        switch guide.phase {
        case .preparing, .saving:
            Spacer(minLength: 0)
            ProgressView()
            Text(guide.status).font(.callout).multilineTextAlignment(.center).accessibilityIdentifier("voiceGuide.status")
            Spacer(minLength: 0)
        case .ready, .starting:
            Text(guide.introduction).font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text(VoiceSetupCopy.firstSentence).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            prompt(guide)
            Spacer(minLength: 0)
            if guide.phase == .ready {
                Button(VoiceSetupCopy.start) { controller.start() }
                    .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("voiceGuide.start")
                Text(VoiceSetupCopy.startHint).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(VoiceSetupCopy.startingMicrophone).font(.callout) }
                    .accessibilityIdentifier("voiceGuide.status")
            }
        case .reading:
            Spacer(minLength: 0)
            Text(VoiceSetupCopy.readAloud).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            prompt(guide)
            // Without the engine nothing is followed: the bar keeps its place, empty and hidden, so nothing moves.
            VoiceWordBar(meter: controller.meter).frame(maxWidth: 220)
                .opacity(guide.notFollowing == nil ? 1 : 0).accessibilityHidden(guide.notFollowing != nil)
            Button(VoiceSetupCopy.nextSentence) { controller.advance() }.accessibilityIdentifier("voiceGuide.next")
            hint(guide.hint)
            if let note = guide.notFollowing {
                Text(note).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("voiceGuide.notFollowing")
            }
            Spacer(minLength: 0)
            footer(guide)
        case .quiet:
            Spacer(minLength: 0)
            Text(VoiceSetupCopy.stayQuiet).font(.title3.weight(.semibold))
            VoiceQuietCountdown(meter: controller.meter)
            Text(VoiceSetupCopy.stayQuietDetail).font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            footer(guide)
        case .confirmVoice:
            Spacer(minLength: 0)
            Image(systemName: "person.wave.2").font(.system(size: 40)).foregroundStyle(.orange).accessibilityHidden(true)
            Text(guide.status).font(.callout).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("voiceGuide.result")
            Spacer(minLength: 0)
            HStack(spacing: 12) {
                Button(VoiceSetupCopy.keepIt) { controller.keepDifferentVoice() }.accessibilityIdentifier("voiceGuide.keep")
                Button(VoiceSetupCopy.recordAgain) { controller.recordAgain() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).accessibilityIdentifier("voiceGuide.recordAgain")
            }
        case .saved, .failed:
            Spacer(minLength: 0)
            Image(systemName: guide.phase == .saved ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 40)).foregroundStyle(guide.phase == .saved ? Color.green : Color.orange)
                .accessibilityHidden(true)
            Text(guide.status).font(.callout).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("voiceGuide.result")
            Spacer(minLength: 0)
            HStack(spacing: 12) {
                if guide.phase == .failed {
                    Button(VoiceSetupCopy.tryAgain) { controller.retry() }.accessibilityIdentifier("voiceGuide.retry")
                }
                Button(VoiceSetupCopy.done) { controller.closeGuide() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).accessibilityIdentifier("voiceGuide.done")
            }
        }
    }

    private func prompt(_ guide: VoiceGuide) -> some View {
        Text(guide.prompt ?? "").font(.title3).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("voiceGuide.prompt")
    }

    /// The hint under Next sentence. Its space is always taken (by the longest hint, invisible), so the sentence and
    /// the button stay put when a hint appears.
    private func hint(_ hint: VoiceCaptureSchedule.Hint?) -> some View {
        ZStack {
            hintText(.readAloud).hidden().accessibilityHidden(true)
            hintText(.finishWithPause).hidden().accessibilityHidden(true)
            if let hint { hintText(hint).accessibilityIdentifier("voiceGuide.hint") }
        }
    }
    private func hintText(_ hint: VoiceCaptureSchedule.Hint) -> some View {
        Text(VoiceSetupCopy.hint(hint)).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func footer(_ guide: VoiceGuide) -> some View {
        VStack(spacing: 8) {
            Text(guide.stepLabel).font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("voiceGuide.sentence")
            VoiceOverallBar(meter: controller.meter)
        }
    }
}

/// The share of the sentence's words heard: empty until a word of it is recognised.
private struct VoiceWordBar: View {
    let meter: VoiceCaptureMeter
    var body: some View { ProgressView(value: meter.wordProgress).accessibilityIdentifier("voiceGuide.speech") }
}

private struct VoiceOverallBar: View {
    let meter: VoiceCaptureMeter
    var body: some View { ProgressView(value: meter.progress).accessibilityIdentifier("voiceGuide.progress") }
}

private struct VoiceQuietCountdown: View {
    let meter: VoiceCaptureMeter
    var body: some View {
        Text("\(meter.quietRemaining)")
            .font(.system(size: 64, weight: .bold, design: .rounded)).monospacedDigit()
            .contentTransition(.numericText()).animation(.default, value: meter.quietRemaining)
            .accessibilityIdentifier("voiceGuide.countdown")
    }
}
