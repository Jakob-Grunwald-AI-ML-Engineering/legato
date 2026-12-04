import LegatoMeetings
import SwiftUI

/// What marks a speaker: one colour of a small palette, by the meeting's own index.
enum SpeakerPalette {
    static let colors: [Color] = [.blue, .orange, .green, .pink, .teal, .indigo, .brown, .mint]
    static func color(_ info: SpeakerInfo?) -> Color { colors[abs(info?.colorIndex ?? 0) % colors.count] }
}

/// A speaker's name; a click opens the field that renames them. A name that another person has merges the two. The name
/// is given at the turn it was opened from (`anchor`): after the meeting it follows the voice speaking there.
struct SpeakerName: View {
    let person: PersonID
    let info: SpeakerInfo
    let anchor: SpeakerNameAnchor
    let rename: (PersonID, String, SpeakerNameAnchor) -> Void
    /// Names to pick from instead of typing (the calendar event's attendees).
    var suggestions: [String] = []
    @State private var editing = false
    @State private var draft = ""
    /// The field opens with the whole name selected, so typing replaces it.
    @State private var selection: TextSelection?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        Button { draft = info.name; editing = true } label: {
            Text(info.name).font(.subheadline.weight(.semibold))
        }
        .buttonStyle(.plain)
        .help("Rename \(info.name)")
        .accessibilityLabel("Speaker \(info.name), rename")
        .popover(isPresented: $editing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Who is this?").font(.headline)
                TextField("Name", text: $draft, selection: $selection).textFieldStyle(.roundedBorder).frame(width: 220).onSubmit(save)
                    .focused($fieldFocused)
                    .onAppear { fieldFocused = true; selectName() }
                    .onChange(of: fieldFocused) { _, focused in if focused { selectName() } }
                    .accessibilityIdentifier("meeting.speaker.name")
                if !suggestions.isEmpty { suggestionChips }
                Text("Giving two speakers the same name merges them.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                    Button("Rename", action: save).keyboardShortcut(.defaultAction).disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityIdentifier("meeting.speaker.rename")
                }
            }
            .padding(16)
        }
    }

    /// The attendees of the meeting's calendar event; a click names the person.
    private var suggestionChips: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("From the calendar event").font(.caption).foregroundStyle(.secondary)
            FlowLayout(spacing: 6) {
                ForEach(suggestions, id: \.self) { name in
                    Button(name) { editing = false; rename(person, name, anchor) }
                        .buttonStyle(.plain).font(.caption).padding(.horizontal, 8).padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                        .accessibilityIdentifier("meeting.speaker.suggestion")
                }
            }
            .frame(width: 220, alignment: .leading)
        }
    }

    private func selectName() { selection = TextSelection(range: draft.startIndex..<draft.endIndex) }

    private func save() {
        let name = draft.trimmingCharacters(in: .whitespaces)
        editing = false
        if !name.isEmpty, name != info.name { rename(person, name, anchor) }
    }
}

/// The transcript, one row per turn: the speaker and the time the turn began, then what was said. The stretches the
/// connection missed are marked where they fall, and while recording the words still being recognised follow the last
/// turn. A click on a time moves the recording there.
///
/// A live transcript follows its newest line until the reader scrolls up, and follows again once they come back to the
/// bottom (`TranscriptFollow`). Growth of the content never counts as the reader's scroll.
struct MeetingTranscriptView: View {
    let meeting: Meeting
    let segments: [MeetingSegment]
    /// The tentative text of the segment in progress; recording only.
    let volatile: String
    let live: Bool
    let seek: ((TimeInterval) -> Void)?
    let rename: ((PersonID, String, SpeakerNameAnchor) -> Void)?

    private enum Item: Identifiable {
        case turn(MeetingTurn)
        case gap(TranscriptGap)
        var id: String {
            switch self {
            case .turn(let turn): turn.id.uuidString
            case .gap(let gap): "gap-\(gap.start)"
            }
        }
        var start: TimeInterval {
            switch self {
            case .turn(let turn): turn.start
            case .gap(let gap): gap.start
            }
        }
    }

    var body: some View {
        LiveTranscriptScrollView(isLive: live) {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(items) { item in
                    switch item {
                    case .turn(let turn): row(turn)
                    case .gap(let gap): gapRow(gap)
                    }
                }
                if !volatile.isEmpty {
                    // What is still being recognised: lighter and italic until it settles into a turn.
                    Text(volatile).font(.body.italic()).lineSpacing(4).foregroundStyle(.tertiary)
                } else if segments.isEmpty {
                    Text(live ? "Listening…" : "Nothing was transcribed.").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .textSelection(.enabled)
        }
        .id(meeting.id)
    }

    /// The calendar attendees nobody in the meeting is named after yet (naming one twice would merge two people).
    private var suggestions: [String] {
        let named = Set(meeting.speakers.values.map { $0.name.lowercased() })
        return meeting.attendees.filter { !named.contains($0.lowercased()) }
    }

    /// Turns and gaps in time order. A gap ends a turn.
    private var items: [Item] {
        let turns = MeetingTurns.merge(segments, breakingAt: meeting.gaps.map(\.start)).map(Item.turn)
        return (turns + meeting.gaps.map(Item.gap)).sorted { $0.start < $1.start }
    }

    private func row(_ turn: MeetingTurn) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let person = turn.speaker, let info = meeting.speakers[person] {
                    Circle().fill(SpeakerPalette.color(info)).frame(width: 6, height: 6)
                    if let rename {
                        SpeakerName(person: person, info: info, anchor: SpeakerNameAnchor(start: turn.start, end: turn.end), rename: rename,
                                    suggestions: suggestions)
                    } else {
                        Text(info.name).font(.subheadline.weight(.semibold))
                    }
                }
                Button { seek?(turn.start) } label: {
                    Text(MeetingListLogic.clock(turn.start)).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain).disabled(seek == nil)
                .accessibilityLabel("Play from \(MeetingListLogic.clock(turn.start))")
            }
            Text(turn.text).font(.body).lineSpacing(4)
        }
    }

    private func gapRow(_ gap: TranscriptGap) -> some View {
        Label("Transcript missing \(MeetingListLogic.clock(gap.start)) to \(MeetingListLogic.clock(gap.end)). The audio was recorded.",
              systemImage: "wifi.slash")
            .font(.callout).foregroundStyle(.orange)
    }
}
