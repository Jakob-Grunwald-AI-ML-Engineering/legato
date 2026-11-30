import Foundation
import Testing
import LegatoRoom
import LegatoComposerDoc
@testable import LegatoSoniox

@Suite(.timeLimit(.minutes(1))) struct DebugInputTests {
    @Test func muteDrainsCommittedWordsAndResumesSameRoom() async throws {
        let room = Room()
        let segments = await room.subscribe(participant: .logger, channels: [.asrSegment])
        var speech = segments.makeAsyncIterator()
        let client = SonioxClient(room: room)
        try await client.startDebug()
        try await client.injectDebugFrame(#"{"tokens":[{"text":"Before","is_final":true}]}"#)
        try await client.setMuted(true)
        #expect(try await segmentText(speech.next()) == "Before")
        await #expect(throws: SonioxError.inputMuted) {
            try await client.injectDebugFrame(#"{"tokens":[{"text":" Discarded.","is_final":true},{"text":"<end>","is_final":true}]}"#)
        }

        try await client.setMuted(true)
        try await client.setMuted(false)
        try await client.injectDebugFrame(#"{"tokens":[{"text":"After.","is_final":true},{"text":"<end>","is_final":true}]}"#)
        #expect(try await segmentText(speech.next()) == "After.")
        try await client.finish()
        try await room.cancel()
        #expect(await speech.next() == nil)
    }
    /// A replayed tap mid-sentence: the cut finalizes the partial words, and the recording (which never saw that finalize) sends
    /// them again as partial and then final with what follows. They are final once, as Soniox would send them.
    @Test func aRecordingNeverRepeatsWordsAFinalizeAlreadyMadeFinal() async throws {
        let room = Room()
        let segments = await room.subscribe(participant: .logger, channels: [.asrSegment])
        var speech = segments.makeAsyncIterator()
        let client = SonioxClient(room: room)
        try await client.startDebug()
        try await client.injectDebugFrame(#"{"tokens":[{"text":"send the draft to","is_final":false,"start_ms":100,"end_ms":900}]}"#)
        #expect(try await client.finalizeChunk())
        #expect(try await segmentText(speech.next()) == "send the draft to")
        try await client.injectDebugFrame(#"{"tokens":[{"text":"send the draft to","is_final":false,"start_ms":100,"end_ms":900},{"text":" Anna.","is_final":false,"start_ms":950,"end_ms":1200}]}"#)
        try await client.injectDebugFrame(#"{"tokens":[{"text":"send the draft to","is_final":true,"start_ms":100,"end_ms":900},{"text":" Anna.","is_final":true,"start_ms":950,"end_ms":1200},{"text":"<end>","is_final":true}]}"#)
        #expect(try await segmentText(speech.next()) == "Anna.")
        await client.cancel()
    }
    @Test func cancellingDebugInputRejectsFramesAndProductionStillRequiresKey() async throws {
        let client = SonioxClient(room: Room())
        try await client.startDebug()
        try await client.injectDebugFrame(#"{"tokens":[{"text":"pending","is_final":false}]}"#)
        await client.cancel()
        await #expect(throws: SonioxError.notConnected) { try await client.injectDebugFrame(#"{"tokens":[]}"#) }
        let production = SonioxClient(room: Room())
        await #expect(throws: SonioxError.missingKey) { try await production.start(apiKey: "") }
    }
    @Test func debugIngressUsesProviderDecodeAndKeepsPartialOutOfSegments() async throws {
        let room = Room(segmentRouting: .intercepted)
        // Inspect decoder output directly, before dictation or meeting consumers process it.
        let stream = await room.subscribe(participant: .logger, channels: [.asrSegment, .asrRawTail], buffering: .unbounded)
        var events = stream.makeAsyncIterator()
        let client = SonioxClient(room: room, audioOrigin: 100)
        try await client.startDebug()
        try await client.injectDebugFrame(#"{"tokens":[{"text":"Hallo","is_final":false,"confidence":0.4,"language":"de","start_ms":200,"end_ms":400}]}"#)
        let partial = try #require(await events.next())
        #expect(partial.channel == .asrRawTail && partial.payload["text"] == .string("Hallo"))
        try await client.injectDebugFrame(#"{"tokens":[{"text":"Hallo","is_final":true,"confidence":0.4,"language":"de","start_ms":200,"end_ms":400},{"text":"<end>","is_final":true}]}"#)
        let segment = try #require(await events.next())
        #expect(segment.channel == .asrSegment)
        #expect(segment.tOrigin == 100.2)
        let words = try #require(segment.payload["words"]).decode([Word].self)
        #expect(words[0].confidence == 0.4)
        #expect(words[0].language == "de")
        _ = await events.next()
        try await client.finish()
        await client.cancel()
        await #expect(throws: SonioxError.self) { try await client.injectDebugFrame(#"{"tokens":[]}"#) }
    }
}
