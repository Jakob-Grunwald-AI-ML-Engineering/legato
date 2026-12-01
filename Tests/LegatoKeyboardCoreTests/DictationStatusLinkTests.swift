import Foundation
import Testing
@testable import LegatoKeyboardCore

@Test func dictationStatusRoundTripsWithoutACompositionDocument() {
    let channel = DictationStatusLink(store: LinkStore(MemoryLinkStore()))
    var status = DictationStatus()
    status.audioRoute = .dictation
    status.dictationTail = "Keep these words"
    status.dictationTakePhase = .cleaning
    status.previewInstruction = .init(holdID: "hold", text: "Tidy punctuation")
    channel.publish(status)
    #expect(channel.read() == status)
}

@Test func dictationControlsAreTypedAndConsumedOnceInOrder() {
    let channel = DictationStatusLink(store: LinkStore(MemoryLinkStore()))
    var stop = DictationControl(action: .stop)
    stop.timestamp = 1
    var later = DictationControl(action: .stop)
    later.timestamp = 2
    channel.send(later)
    channel.send(stop)
    #expect(channel.drainIntents() == [stop, later])
    #expect(channel.drainIntents().isEmpty)
}
