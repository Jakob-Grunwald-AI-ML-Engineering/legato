import AppKit
import LegatoAudio
import LegatoMeetings
import SwiftUI

/// One meeting: its title and filing on top, then the summary or the transcript, and the recording to play.
/// The meeting that records shows the live transcript in the same place.
struct MeetingDetailView: View {
    let meeting: Meeting
    @Environment(MeetingController.self) private var controller
    @Environment(\.openSettings) private var openSettings
    @State private var segments: [MeetingSegment] = []
    @State private var summary: String?
    /// The summary was written with other speakers than the meeting has now.
    @State private var speakersChanged = false
    @State private var markdown = ""
    @State private var player: MeetingPlayer?
    @State private var copied: MeetingController.DetailTab?
    @State private var confirmDelete = false

    private struct LoadKey: Hashable { var id: UUID; var revision: Int; var summarizing: Bool }

    private var live: MeetingController.Live? {
        if controller.live?.meetingID == meeting.id { return controller.live }
        if controller.phoneLive?.meetingID == meeting.id { return controller.phoneLive }
        return nil
    }
    private var phoneCopyInProgress: Bool { meeting.phoneHandoff == .live }
    private var isLive: Bool { live != nil || (phoneCopyInProgress && meeting.state == .recording) }
    private var summarizing: Bool { controller.services.summarizing.contains(meeting.id) }
    private var processing: Bool { controller.services.processing.contains(meeting.id) || meeting.state == .processing }

    /// The meeting with what the session knows while it records: the people, the gaps, the length so far.
    private var shown: Meeting {
        guard let live else { return meeting }
        var shown = meeting
        shown.speakers = live.speakers
        shown.gaps = live.gaps
        if !phoneCopyInProgress { shown.duration = controller.elapsed }
        return shown
    }

    var body: some View {
        @Bindable var bindable = controller
        // The geometry reader gives the column the window's height whatever its content needs, so a long summary or a
        // banner cannot push the window's minimum height up.
        GeometryReader { proxy in
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    HStack(spacing: 12) {
                        Picker("View", selection: $bindable.detailTab) {
                            ForEach(MeetingController.DetailTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                        gapIndicator
                        if processing && !summarizing {
                            Label(MeetingListLogic.finishingStatus(controller.services.runningSteps[meeting.id]), systemImage: "hourglass")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 16)
                Divider()
                Group {
                    switch controller.detailTab {
                    case .summary: ScrollView { summaryTab.padding(20) }
                    case .transcript:
                        MeetingTranscriptView(
                            meeting: shown, segments: live?.segments ?? segments, volatile: live?.volatile ?? "",
                            live: isLive, seek: player.map { player in { player.seek(to: $0); player.play() } },
                            rename: phoneCopyInProgress ? nil : { controller.renameSpeaker(meeting.id, person: $0, to: $1, at: $2) })
                    }
                }
                if let player, !isLive {
                    Divider()
                    MeetingPlayerBar(player: player)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        .toolbar { toolbar }
        .task(id: LoadKey(id: meeting.id, revision: controller.revision, summarizing: summarizing)) { await load() }
        .onDisappear { player?.pause() }
        .confirmationDialog("Delete this meeting?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete meeting", role: .destructive) { controller.delete(meeting.id) }
        } message: {
            Text("The transcript, summary and audio are removed from this Mac.")
        }
    }

    // MARK: Header

    /// The title, one line of facts (folder, time, length), the tags, and the warnings that matter.
    private var header: some View {
        @Bindable var bindable = controller
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(shown.title).font(.title2.weight(.semibold)).lineLimit(2).textSelection(.enabled)
                    Button("Edit Details") { controller.editingDetails = true }
                        .buttonStyle(.link).controlSize(.small)
                        .disabled(phoneCopyInProgress)
                        .accessibilityIdentifier("meeting.details.edit")
                        .popover(isPresented: $bindable.editingDetails, arrowEdge: .bottom) {
                            MeetingMetadataEditor(meeting: shown, known: controller.meetings,
                                                  save: { controller.updateMetadata(meeting.id, $0) }, done: { controller.editingDetails = false })
                        }
                }
                Text(facts).font(.callout).foregroundStyle(.secondary)
            }
            if !shown.tags.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(shown.tags, id: \.self) { tag in
                        Text(tag).font(.caption).padding(.horizontal, 8).padding(.vertical, 2).background(.quaternary, in: Capsule())
                    }
                }
            }
            if phoneCopyInProgress, live == nil {
                Banner(text: meeting.state == .recording ? "Waiting for iPhone to reconnect." : "Waiting for iPhone to finish processing.",
                       symbol: "iphone", tint: .blue)
            }
            if isLive, !phoneCopyInProgress, let warning = controller.liveWarning {
                Banner(text: warning, symbol: "exclamationmark.triangle.fill", tint: .orange)
            }
            if meeting.state == .interrupted {
                Banner(text: "Legato quit while this meeting recorded. The transcript and the audio up to then were kept.",
                       symbol: "exclamationmark.arrow.triangle.2.circlepath", tint: .orange)
            }
            if !isLive {
                ForEach(Array(meeting.nameNotes.enumerated()), id: \.offset) { _, note in
                    Banner(text: note.text, symbol: note.kind == .check ? "person.crop.circle.badge.questionmark" : "person.crop.circle.badge.checkmark",
                           tint: note.kind == .check ? .orange : .blue)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "Acme › Website relaunch · Wed 9:10 · 42 min"; a recording says so instead of the length.
    private var facts: String {
        let length = isLive ? (phoneCopyInProgress ? "Recording on iPhone" : "Recording \(MeetingListLogic.clock(controller.elapsed))")
            : MeetingFormat.length(shown.duration)
        return [MeetingFormat.folder(client: shown.client, project: shown.project), MeetingFormat.when(shown.date), length]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// A small note beside the tabs that the transcript misses stretches; it opens the transcript, where they are marked.
    @ViewBuilder private var gapIndicator: some View {
        if !shown.gaps.isEmpty {
            Button { controller.detailTab = .transcript } label: {
                Label(shown.gaps.count == 1 ? "1 gap" : "\(shown.gaps.count) gaps", systemImage: "wifi.slash")
                    .font(.caption).foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .help("The connection was down; the audio of each gap was recorded but not transcribed.")
            .accessibilityLabel("\(shown.gaps.count) transcript gaps, show transcript")
        }
    }

    // MARK: Summary

    @ViewBuilder private var summaryTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let failure = meeting.summaryFailure, !summarizing {
                VStack(alignment: .leading, spacing: 10) {
                    Banner(text: failure, symbol: "exclamationmark.triangle.fill", tint: .orange)
                    HStack {
                        Button("Try again") { controller.summarize(meeting.id) }
                        Button("Open Settings") { NSApp.activate(); openSettings() }
                    }
                }
            }
            if phoneCopyInProgress {
                placeholder("The iPhone sends the summary after processing.", symbol: "text.badge.checkmark")
            } else if isLive {
                placeholder("The summary is written when you stop the meeting.", symbol: "text.badge.checkmark")
            } else if summarizing {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text(MeetingListLogic.finishingStatus(.summary)).foregroundStyle(.secondary) }
            } else if let summary {
                if speakersChanged {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Banner(text: MeetingListLogic.StaleReason.speakers.text, symbol: "person.2", tint: .orange)
                        Button("Regenerate") { controller.summarize(meeting.id) }
                            .accessibilityIdentifier("meeting.summary.regenerate")
                    }
                }
                MeetingSummaryView(text: summary)
                if !speakersChanged {
                    Button("Regenerate") { controller.summarize(meeting.id) }
                        .help("Write the summary again with Claude.")
                        .accessibilityIdentifier("meeting.summary.regenerate")
                }
            } else if meeting.summaryFailure == nil && !processing {
                if segments.isEmpty {
                    placeholder("Nothing was transcribed, so there is nothing to summarize.", symbol: "text.page.slash")
                } else {
                    placeholder("This meeting has no summary yet.", symbol: "text.badge.plus")
                    Button("Summarize") { controller.summarize(meeting.id) }.buttonStyle(.borderedProminent)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func placeholder(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol).foregroundStyle(.secondary)
    }

    // MARK: Actions

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            // A slip of a recording goes in one click, no dialog.
            if controller.canDiscard(meeting) {
                Button { controller.delete(meeting.id) } label: { Label("Discard", systemImage: "trash") }
                    .help("Delete this short recording for good, without asking.")
                    .accessibilityIdentifier("meeting.discard")
            }
            Menu {
                Button("Copy Summary") { copy(.summary) }.disabled(summary == nil)
                Button("Copy Transcript") { copy(.transcript) }
                Divider()
                ShareLink(item: markdown, subject: Text(meeting.title)) { Label("Share as Markdown…", systemImage: "square.and.arrow.up") }
                    .disabled(markdown.isEmpty)
            } label: {
                Label(copied == nil ? "Share" : "Copied", systemImage: copied == nil ? "square.and.arrow.up" : "checkmark")
            }
            .accessibilityIdentifier("meeting.share")
            Menu {
                Button("Show in Finder") {
                    Task { NSWorkspace.shared.activateFileViewerSelecting([await controller.services.store.folder(for: meeting.id)]) }
                }
                Divider()
                Button("Delete…", role: .destructive) { confirmDelete = true }.disabled(isLive || phoneCopyInProgress)
            } label: { Label("More", systemImage: "ellipsis.circle") }
            .accessibilityIdentifier("meeting.more")
        }
    }

    private func copy(_ kind: MeetingController.DetailTab) {
        Task {
            let services = controller.services
            let text = kind == .summary
                ? try? await services.summaryText(meetingID: meeting.id)
                : try? await services.transcriptMarkdown(meetingID: meeting.id)
            guard let text, !text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = kind
            try? await Task.sleep(for: .seconds(1.5))
            copied = nil
        }
    }

    // MARK: Loading

    private func load() async {
        let services = controller.services
        let id = meeting.id
        let segments = (try? await services.store.segments(for: id)) ?? []
        let summary = (try? await services.summaryText(meetingID: id)) ?? nil
        let speakersChanged = await services.summarySpeakersChanged(meetingID: id)
        let markdown = (try? await services.markdown(meetingID: id)) ?? ""
        // A newer load started meanwhile (the meeting changed again): this read is older and must not land after it.
        guard !Task.isCancelled else { return }
        (self.segments, self.summary, self.speakersChanged, self.markdown) = (segments, summary, speakersChanged, markdown)
        guard !isLive else { return }
        let folder = await services.store.folder(for: id)
        if player == nil {
            guard MeetingPlayer.audioURL(in: folder) != nil else { return }
            let next = MeetingPlayer(folder: folder)
            try? next.load()
            player = next
        } else {
            try? player?.refresh()
        }
    }
}

/// A line of news about a meeting: a symbol and a sentence.
struct Banner: View {
    let text: String
    let symbol: String
    let tint: Color
    var spinning = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if spinning { ProgressView().controlSize(.small) } else { Image(systemName: symbol).foregroundStyle(tint) }
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}
