import Foundation
import Testing
@testable import TildeApp
@testable import TildeCore

private struct StubPersonalHistoryIngester: PersonalHistoryIngesting {
    func ingest(_ events: [PersonalHistoryEvent]) async -> Bool { true }
}

/// A transcriber with no microphone: the test decides what was "heard".
private final class FakeTranscriber: VoiceInstructionTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private let startError: VoiceInstructionStartError?
    private let finalText: String
    private var onText: (@Sendable (String) -> Void)?
    private var onLevel: (@Sendable (VoiceLevel) -> Void)?
    private(set) var started = 0
    private(set) var finished = 0
    private(set) var cancelled = 0

    init(startError: VoiceInstructionStartError? = nil, finalText: String = "") {
        self.startError = startError
        self.finalText = finalText
    }

    func start(
        onText: @escaping @Sendable (String) -> Void,
        onLevel: @escaping @Sendable (VoiceLevel) -> Void
    ) async throws(VoiceInstructionStartError) {
        lock.withLock { started += 1 }
        if let startError { throw startError }
        lock.withLock {
            self.onText = onText
            self.onLevel = onLevel
        }
    }

    func level(_ rms: Float, bands: [Float] = [1, 0.8, 0.5, 0.3, 0.2]) {
        let handler = lock.withLock { onLevel }
        handler?(VoiceLevel(rms: rms, bands: bands))
    }

    func hear(_ text: String) {
        let handler = lock.withLock { onText }
        handler?(text)
    }

    func finish() async -> String {
        lock.withLock { finished += 1 }
        return finalText
    }

    func cancel() async {
        lock.withLock { cancelled += 1 }
    }

    var counts: (started: Int, finished: Int, cancelled: Int) {
        lock.withLock { (started, finished, cancelled) }
    }
}

/// Lines the listener wrote, and a switch to make the connection "close".
private final class LineSink: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [GhostBrainResponse] = []
    var accepts = true
    var disconnected = false

    func write(_ line: GhostBrainResponse) -> Bool {
        lock.withLock {
            items.append(line)
            return accepts
        }
    }

    var lines: [GhostBrainResponse] { lock.withLock { items } }
    var isDisconnected: Bool { lock.withLock { disconnected } }
    func disconnect() { lock.withLock { disconnected = true } }
}

/// A clock the test advances on every sleep the listener takes.
private final class StepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval = 100
    private var sleeps = 0
    private let step: TimeInterval
    private let onSleep: @Sendable (Int) -> Void

    init(step: TimeInterval, onSleep: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.step = step
        self.onSleep = onSleep
    }

    var uptime: TimeInterval { lock.withLock { now } }

    func sleep() {
        let count = lock.withLock { () -> Int in
            now += step
            sleeps += 1
            return sleeps
        }
        onSleep(count)
    }
}

@Suite("Talk to @@ (voice option)")
struct VoiceInstructionTests {
    private let app = "com.example.chat"
    private let session = "5B0E6C2E-7F43-4E1A-9F57-3D2C6B1A8E90"

    // MARK: - Wire

    private func wire(_ object: [String: Any]) throws -> GhostBrainServerHost.ValidatedRequest? {
        GhostBrainServerHost.parseWireRequest(try JSONSerialization.data(withJSONObject: object))
    }

    @Test("The wire accepts listen with an app and streaming, finish with neither, and nothing else on a voice message")
    func voiceWireStrictness() throws {
        let listen = GhostBrainRequest(voiceInstruction: VoiceInstructionCommand(action: .listen, sessionID: session), app: app)
        let finish = GhostBrainRequest(voiceInstruction: VoiceInstructionCommand(action: .finish, sessionID: session), app: app)
        #expect(listen.streamResponses == true)
        #expect(finish.app == nil)
        #expect(GhostBrainServerHost.parseWireRequest(try JSONEncoder().encode(listen))
            == .voiceInstruction(VoiceInstructionCommand(action: .listen, sessionID: session), app: app))
        #expect(GhostBrainServerHost.parseWireRequest(try JSONEncoder().encode(finish))
            == .voiceInstruction(VoiceInstructionCommand(action: .finish, sessionID: session), app: nil))

        let base: [String: Any] = ["v": 1, "context": "", "app": app, "streamResponses": true,
                                   "voiceInstruction": ["action": "listen", "sessionID": session]]
        #expect(try wire(base) != nil)
        var noApp = base
        noApp.removeValue(forKey: "app")
        #expect(try wire(noApp) == nil)
        var badSession = base
        badSession["voiceInstruction"] = ["action": "listen", "sessionID": "nope"]
        #expect(try wire(badSession) == nil)
        var withText = base
        withText["context"] = "hello"
        #expect(try wire(withText) == nil)
        var withInstruction = base
        withInstruction["instruction"] = "say yes"
        #expect(try wire(withInstruction) == nil)
        var withKind = base
        withKind["requestKind"] = "instructed-reply"
        #expect(try wire(withKind) == nil)
        var finishWithApp: [String: Any] = ["v": 1, "context": "", "app": app,
                                            "voiceInstruction": ["action": "finish", "sessionID": session]]
        #expect(try wire(finishWithApp) == nil)
        finishWithApp.removeValue(forKey: "app")
        #expect(try wire(finishWithApp) != nil)
    }

    @Test("A spoken instruction may run to 6,000 characters; a typed one keeps 1,000, and the flag is only for @@")
    func spokenInstructionBounds() throws {
        let base: [String: Any] = ["v": 1, "app": app, "requestKind": "instructed-reply", "context": ""]
        func parse(_ object: [String: Any]) throws -> GhostBrainRequest? {
            GhostBrainServerHost.decodeValidatedCompletionRequest(
                try JSONSerialization.data(withJSONObject: object),
                allowingPunctuation: true,
                allowingMidWord: true
            )
        }
        var spoken = base
        spoken["instructionIsSpoken"] = true
        spoken["instruction"] = String(repeating: "a", count: GhostBrainRequest.maximumSpokenInstructionCharacters)
        #expect(try parse(spoken)?.instructionIsSpoken == true)
        spoken["instruction"] = String(repeating: "a", count: GhostBrainRequest.maximumSpokenInstructionCharacters + 1)
        #expect(try parse(spoken) == nil)
        var typed = base
        typed["instruction"] = String(repeating: "a", count: GhostBrainRequest.maximumInstructionCharacters + 1)
        #expect(try parse(typed) == nil)
        var spokenFalse = base
        spokenFalse["instruction"] = "say yes"
        spokenFalse["instructionIsSpoken"] = false
        #expect(try parse(spokenFalse) == nil)
        let standard: [String: Any] = ["v": 1, "app": app, "context": "hello ", "instructionIsSpoken": true]
        #expect(try parse(standard) == nil)
        // The fitted draft gives way to a long spoken instruction so the frame fits.
        let longSpoken = String(repeating: "word ", count: 1_200)
        let draft = GhostBrainRequest.fittedInstructedReplyDraft(
            String(repeating: "d", count: 3_000),
            instruction: longSpoken,
            app: app,
            streamResponses: true,
            instructionIsSpoken: true
        )
        let request = GhostBrainRequest(
            context: draft, app: app, requestKind: .instructedReply,
            instruction: longSpoken, streamResponses: true, instructionIsSpoken: true
        )
        #expect(try JSONEncoder().encode(request).count + 1 <= GhostBrainRequest.maximumWireBytes)
    }

    @Test("Transcript lines are bounded: live lines carry everything heard (the newest words past 6 KB) and every line fits the keyboard's 8 KB read")
    func transcriptBounds() throws {
        let said = String(repeating: "talk ", count: 200).trimmingCharacters(in: .whitespaces)
        let live = GhostBrainResponse.listening(tail: said, elapsedMilliseconds: 1_000)
        #expect(live.suggestion == said)
        let ramble = (0..<2_000).map { "word\($0)" }.joined(separator: " ")
        let long = GhostBrainResponse.listening(
            tail: ramble,
            elapsedMilliseconds: 290_000,
            levels: Array(repeating: 8, count: VoiceInstructionPolicy.levelColumns)
        )
        let kept = try #require(long.suggestion)
        #expect(kept.hasPrefix("…"))
        #expect(kept.hasSuffix("word1999"))
        #expect(kept.utf8.count <= VoiceInstructionPolicy.maximumLiveTextUTF8Bytes)
        let stampedLong = makeHost().stampedLine(long)
        #expect(try JSONEncoder().encode(stampedLong).count + 1 <= GhostBrainResponse.maximumLineBytes)
        #expect(live.voiceListening?.elapsedMilliseconds == 1_000)
        #expect(!live.final)
        let silent = GhostBrainResponse.listening(tail: "  ", elapsedMilliseconds: 10)
        #expect(silent.suggestion == nil)
        #expect(silent.voiceListening?.tail == "")

        let wide = String(repeating: "語", count: 6_000)
        let terminal = GhostBrainResponse.voiceTranscript(wide, elapsedMilliseconds: 300_000)
        let text = try #require(terminal.suggestion)
        #expect(text.utf8.count <= VoiceInstructionPolicy.maximumTranscriptUTF8Bytes)
        let encoded = try JSONEncoder().encode(terminal.stamped(cloudPauseEnabled: true, instructedReplyVoice: true))
        #expect(encoded.count + 1 <= GhostBrainResponse.maximumLineBytes)
        #expect(terminal.voiceListening == nil)

        let empty = GhostBrainResponse.voiceTranscript("   ", elapsedMilliseconds: 50)
        #expect(empty.voiceStopReason == .noSpeech)
        #expect(GhostBrainResponse.voiceStopped(.microphoneDenied).voiceStopReason == .microphoneDenied)
    }

    @Test("The voice flag is stamped only with Cloud Pause, and an older app's line leaves it off")
    func servedVoiceFlag() {
        var served = ServedInteractionPolicy(default: TildeProductProfile.current.interactionPolicy)
        #expect(!served.instructedReplyVoice)
        served.adopt(GhostBrainResponse.recorded.stamped(cloudPauseEnabled: true, instructedReplyVoice: true))
        #expect(served.instructedReplyVoice)
        served.adopt(GhostBrainResponse.recorded.stamped(cloudPauseEnabled: true))
        #expect(served.instructedReplyVoice)
        served.adopt(GhostBrainResponse.recorded.stamped(cloudPauseEnabled: true, instructedReplyVoice: false))
        #expect(!served.instructedReplyVoice)
    }

    // MARK: - Listening

    @Test("Blocked or busy never turns the microphone on")
    func refusedNeverStarts() async {
        let sessions = VoiceInstructionSessions()
        for reason in [VoiceInstructionPolicy.StopReason.off, .blocked] {
            let transcriber = FakeTranscriber()
            let sink = LineSink()
            let line = await VoiceInstructionListener.run(
                sessionID: session,
                sessions: sessions,
                makeTranscriber: { transcriber },
                speechGate: false,
                blockedReason: { reason },
                write: { sink.write($0) },
                isDisconnected: { false }
            )
            #expect(line.voiceStopReason == reason)
            #expect(transcriber.counts.started == 0)
            #expect(sink.lines.isEmpty)
        }
        let held = sessions.begin(id: UUID().uuidString)
        #expect(held != nil)
        let transcriber = FakeTranscriber()
        let busy = await VoiceInstructionListener.run(
            sessionID: session,
            sessions: sessions,
            makeTranscriber: { transcriber },
            speechGate: false,
            blockedReason: { nil },
            write: { _ in true },
            isDisconnected: { false }
        )
        #expect(busy.voiceStopReason == .busy)
        #expect(transcriber.counts.started == 0)

        let denied = FakeTranscriber(startError: .microphoneDenied)
        sessions.end(held!)
        let deniedLine = await VoiceInstructionListener.run(
            sessionID: session,
            sessions: sessions,
            makeTranscriber: { denied },
            speechGate: false,
            blockedReason: { nil },
            write: { _ in true },
            isDisconnected: { false }
        )
        #expect(deniedLine.voiceStopReason == .microphoneDenied)
        #expect(!sessions.isListening)
    }

    @Test("Listening streams the live tail and a heartbeat, and finish returns the whole transcript")
    func listensThenFinishes() async throws {
        let sessions = VoiceInstructionSessions()
        let transcriber = FakeTranscriber(finalText: "tell him thursday works, but offer next week")
        let sink = LineSink()
        let sessionID = session
        let clock = StepClock(step: 0.1) { count in
            if count == 3 { transcriber.hear("tell him thursday") }
            if count == 5 { transcriber.level(0.3) }
            if count == 12 { sessions.finish(id: sessionID) }
        }
        let line = await VoiceInstructionListener.run(
            sessionID: session,
            sessions: sessions,
            makeTranscriber: { transcriber },
            speechGate: false,
            blockedReason: { nil },
            write: { sink.write($0) },
            isDisconnected: { false },
            sleep: { _ in clock.sleep() },
            uptime: { clock.uptime }
        )
        #expect(line.outcome == .suggestion)
        #expect(line.final)
        #expect(line.suggestion == "tell him thursday works, but offer next week")
        #expect(transcriber.counts == (1, 1, 0))
        let live = sink.lines.compactMap(\.voiceListening)
        #expect(live.first?.tail == "")
        #expect(live.contains { $0.tail == "tell him thursday" })
        // Every poll sends a line with the level bars: one level per band,
        // jumping up when the voice is loud and falling back after.
        #expect(live.count == 12)
        // then the moment's own loudness for the drawn meter.
        let bandCount = VoiceInstructionPolicy.levelBands
        #expect(live.allSatisfy { $0.levels.count == bandCount + 1 })
        let peak = try #require(live.map { $0.levels.prefix(bandCount).max() ?? 0 }.max())
        #expect(peak >= 2)
        #expect((live.last?.levels.prefix(bandCount).max() ?? 0) < peak)
        #expect(live.contains { $0.levels[bandCount] >= 6 })
        #expect(!sessions.isListening)
    }

    @Test("A quiet room is not speech: words the model makes up from silence never reach the line or the send, and words after real sound do")
    func quietRoomIsNotSpeech() async throws {
        // Nothing but room noise and one key click: the made-up words are dropped.
        let sessions = VoiceInstructionSessions()
        let silent = FakeTranscriber(finalText: "Mm-hmm.")
        let sink = LineSink()
        let sessionID = session
        let clock = StepClock(step: 0.1) { count in
            silent.level(0.001)
            if count == 2 { silent.level(0.2) }
            if count == 3 { silent.hear("Mm-hmm.") }
            if count == 6 { silent.hear("Yeah.") }
            if count == 9 { sessions.finish(id: sessionID) }
        }
        let line = await VoiceInstructionListener.run(
            sessionID: session,
            sessions: sessions,
            makeTranscriber: { silent },
            blockedReason: { nil },
            write: { sink.write($0) },
            isDisconnected: { false },
            sleep: { _ in clock.sleep() },
            uptime: { clock.uptime }
        )
        #expect(line.outcome != .suggestion && line.suggestion == nil)
        #expect(line.voiceStopReason == .noSpeech)
        #expect(sink.lines.compactMap(\.voiceListening).allSatisfy { $0.tail.isEmpty })

        // The writer talks: the same words now show, and are sent.
        let sessions2 = VoiceInstructionSessions()
        let talking = FakeTranscriber(finalText: "tell her thursday")
        let sink2 = LineSink()
        let clock2 = StepClock(step: 0.1) { count in
            if count == 2 { for _ in 0..<VoiceSpeechGate.buffersToOpen { talking.level(0.08) } }
            if count == 3 { talking.hear("tell her") }
            if count == 8 { sessions2.finish(id: sessionID) }
        }
        let line2 = await VoiceInstructionListener.run(
            sessionID: session,
            sessions: sessions2,
            makeTranscriber: { talking },
            blockedReason: { nil },
            write: { sink2.write($0) },
            isDisconnected: { false },
            sleep: { _ in clock2.sleep() },
            uptime: { clock2.uptime }
        )
        #expect(line2.suggestion == "tell her thursday")
        #expect(sink2.lines.compactMap(\.voiceListening).contains { $0.tail == "tell her" })

        // The gate itself.
        var gate = VoiceSpeechGate()
        #expect(!gate.isOpen && gate.heard("Mm-hmm.") == "" && gate.peakDecibels == nil)
        gate.note(rms: 0.002)                       // a quiet room, about -54 dB
        gate.note(rms: 0.2); gate.note(rms: 0.2)    // a key click: loud, but brief
        gate.note(rms: 0.002)
        gate.note(rms: 0.2); gate.note(rms: 0.2)
        #expect(!gate.isOpen)
        #expect(abs((gate.peakDecibels ?? 0) + 13.98) < 0.01)
        gate.note(text: "No, it's an actor.")
        #expect(!gate.isOpen)
        gate.note(rms: 0.2)
        #expect(gate.isOpen && gate.heard("tell her") == "tell her")
        // A very soft voice still gets through once it has said a sentence.
        var soft = VoiceSpeechGate()
        soft.note(rms: 0.003)
        soft.note(text: "tell her thursday works for me")
        #expect(soft.isOpen)
        var ignored = VoiceSpeechGate()
        ignored.note(rms: 0); ignored.note(rms: .nan)
        #expect(!ignored.isOpen && ignored.peakDecibels == nil)
    }

    @Test("End of speech: a read is final only 200 ms after the last loud frame with nothing loud after it")
    func endpointRules() {
        let loud = [Float](repeating: 0.2, count: 16_000)
        let quiet = [Float](repeating: 0.001, count: 4_800)
        let audio = loud + quiet
        #expect(ParakeetEndpoint.endsQuiet(audio))
        #expect(!ParakeetEndpoint.endsQuiet(loud + [Float](repeating: 0.001, count: 1_600)))
        #expect(!ParakeetEndpoint.endsQuiet([Float](repeating: 0.001, count: 16_000)))
        // Read 200 ms into the quiet: settled. 100 ms: not yet.
        #expect(ParakeetEndpoint.isSettled(audio, covered: 16_000 + 3_200))
        #expect(!ParakeetEndpoint.isSettled(audio, covered: 16_000 + 1_600))
        // Speech again after the read: not settled.
        #expect(!ParakeetEndpoint.isSettled(audio + loud, covered: 16_000 + 3_200))
        // Soft speech well above the room still counts as speech.
        let soft = [Float](repeating: 0.02, count: 3_200)
        #expect(!ParakeetEndpoint.isSettled(audio + soft, covered: audio.count))
        #expect(!ParakeetEndpoint.isSettled(audio, covered: 0))
    }

    @Test("Letting go wakes the listener at once: finish never waits out a poll")
    func finishWakesImmediately() async throws {
        let sessions = VoiceInstructionSessions()
        let transcriber = FakeTranscriber(finalText: "send it")
        let sessionID = session
        let sink = LineSink()
        let began = ProcessInfo.processInfo.systemUptime
        async let line = VoiceInstructionListener.run(
            sessionID: sessionID,
            sessions: sessions,
            makeTranscriber: { transcriber },
            speechGate: false,
            blockedReason: { nil },
            write: { sink.write($0) },
            isDisconnected: { false },
            // A poll far longer than the test: only the finish can end it.
            pollNanoseconds: 30_000_000_000
        )
        while sink.lines.isEmpty {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let finishedAt = ProcessInfo.processInfo.systemUptime
        #expect(sessions.finish(id: sessionID))
        let terminal = await line
        let afterFinish = ProcessInfo.processInfo.systemUptime - finishedAt
        #expect(terminal.suggestion == "send it")
        #expect(afterFinish < 1, "finish took \(afterFinish) s")
        #expect(ProcessInfo.processInfo.systemUptime - began < 5)
    }

    @Test("Five minutes is a safety net: listening stops on its own and sends what it heard")
    func capSendsTranscript() async {
        let transcriber = FakeTranscriber(finalText: "a long ramble")
        let clock = StepClock(step: 1)
        let line = await VoiceInstructionListener.run(
            sessionID: session,
            sessions: VoiceInstructionSessions(),
            makeTranscriber: { transcriber },
            speechGate: false,
            blockedReason: { nil },
            write: { _ in true },
            isDisconnected: { false },
            maximumListeningMilliseconds: 5_000,
            sleep: { _ in clock.sleep() },
            uptime: { clock.uptime }
        )
        #expect(line.suggestion == "a long ramble")
        #expect(line.listeningMilliseconds == 5_000)
        #expect(transcriber.counts.finished == 1)
        #expect(VoiceInstructionPolicy.maximumListeningMilliseconds == 300_000)
    }

    @Test("A closed connection, Secure Input, or the option turning off drops everything heard")
    func cancelsDropAudio() async {
        let sink = LineSink()
        let closing = FakeTranscriber(finalText: "never sent")
        let clock = StepClock(step: 0.1) { count in
            if count == 4 { sink.disconnect() }
        }
        let closed = await VoiceInstructionListener.run(
            sessionID: session,
            sessions: VoiceInstructionSessions(),
            makeTranscriber: { closing },
            speechGate: false,
            blockedReason: { nil },
            write: { sink.write($0) },
            isDisconnected: { sink.isDisconnected },
            sleep: { _ in clock.sleep() },
            uptime: { clock.uptime }
        )
        #expect(closed.suggestion == nil)
        #expect(closing.counts == (1, 0, 1))

        let blocking = FakeTranscriber(finalText: "never sent")
        let gate = StepClock(step: 0.1)
        let blockedAt = VoiceTestFlag()
        let blocked = await VoiceInstructionListener.run(
            sessionID: session,
            sessions: VoiceInstructionSessions(),
            makeTranscriber: { blocking },
            speechGate: false,
            blockedReason: { blockedAt.value ? .blocked : nil },
            write: { _ in true },
            isDisconnected: { false },
            sleep: { _ in
                gate.sleep()
                blockedAt.value = true
            },
            uptime: { gate.uptime }
        )
        #expect(blocked.voiceStopReason == .blocked)
        #expect(blocking.counts == (1, 0, 1))

        let refusedWrite = LineSink()
        refusedWrite.accepts = false
        let unwritten = FakeTranscriber(finalText: "never sent")
        _ = await VoiceInstructionListener.run(
            sessionID: session,
            sessions: VoiceInstructionSessions(),
            makeTranscriber: { unwritten },
            speechGate: false,
            blockedReason: { nil },
            write: { refusedWrite.write($0) },
            isDisconnected: { false }
        )
        #expect(unwritten.counts == (1, 0, 1))
    }

    // MARK: - Host gates

    private func makeHost(
        cloudPause: Bool = true,
        voice: Bool = true,
        secureInput: Bool = false,
        excludedApps: Set<String> = [],
        cloudPauseProvider: (@Sendable (CloudPauseRequest) async -> CloudPauseProviderResponse?)? = nil,
        transcriber: FakeTranscriber = FakeTranscriber()
    ) -> GhostBrainServerHost {
        GhostBrainServerHost(
            runtime: LlamaServerProcessHost(port: 19_941, assetResolver: { nil }),
            personalHistory: StubPersonalHistoryIngester(),
            sceneProvider: { _, _, _, _ in nil },
            suggestionsGate: { true },
            screenMemoryToggleGate: { true },
            // Cloud Pause counts as on only with a provider to answer it.
            cloudPauseProvider: cloudPauseProvider ?? { _ in nil },
            cloudPauseGate: { cloudPause },
            instructedReplyVoiceGate: { voice },
            voiceTranscriberFactory: { transcriber },
            excludedAppsProvider: { excludedApps },
            secureEventInputChecker: { secureInput },
            diagnostics: .disabled,
            productProfile: .production
        )
    }

    @Test("The voice option listens only with the setting and Cloud Pause on, outside Secure Input and excluded apps")
    func hostGates() {
        #expect(makeHost().voiceInstructionBlockedReason(app: app) == nil)
        #expect(makeHost().isInstructedReplyVoiceEnabled)
        #expect(makeHost(cloudPause: false).voiceInstructionBlockedReason(app: app) == .off)
        #expect(!makeHost(cloudPause: false).isInstructedReplyVoiceEnabled)
        #expect(makeHost(voice: false).voiceInstructionBlockedReason(app: app) == .off)
        #expect(makeHost(secureInput: true).voiceInstructionBlockedReason(app: app) == .blocked)
        #expect(makeHost(excludedApps: [app]).voiceInstructionBlockedReason(app: app) == .blocked)
        #expect(makeHost().voiceInstructionBlockedReason(app: "com.1password.1password") == .blocked)
        #expect(makeHost().voiceInstructionBlockedReason(app: nil) == .blocked)
        #expect(makeHost().stampedLine(.recorded).instructedReplyVoice == true)
        #expect(makeHost(voice: false).stampedLine(.recorded).instructedReplyVoice == false)
    }

    @Test("End to end in the app: with both gates on, a listen request turns the microphone on and streams listening lines (a gate that allows listening is never read as off)")
    func hostListenStartsMicrophone() async throws {
        let transcriber = FakeTranscriber()
        let host = makeHost(transcriber: transcriber)
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let (appSide, keyboardSide) = (fds[0], fds[1])
        defer { close(appSide) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(keyboardSide, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let command = VoiceInstructionCommand(action: .listen, sessionID: session)
        async let terminal = host.handleVoiceListen(command, app: app, connection: appSide, pollNanoseconds: 5_000_000)
        // Read the first listening line, then hang up like a keyboard that
        // stopped listening.
        var buffer = [UInt8](repeating: 0, count: 4_096)
        let count = read(keyboardSide, &buffer, buffer.count)
        close(keyboardSide)
        let line = await terminal
        #expect(count > 0)
        let first = String(decoding: buffer.prefix(max(0, count)), as: UTF8.self)
            .split(separator: "\n").first.map(String.init) ?? ""
        let decoded = try JSONDecoder().decode(GhostBrainResponse.self, from: Data(first.utf8))
        #expect(decoded.voiceListening != nil)
        #expect(transcriber.counts.started == 1)
        #expect(line.voiceStopReason != .off)

        // And with the setting off it is refused before the microphone.
        let off = FakeTranscriber()
        let refused = await makeHost(voice: false, transcriber: off)
            .handleVoiceListen(command, app: app, connection: -1)
        #expect(refused.voiceStopReason == .off)
        #expect(off.counts.started == 0)
    }

    @Test("A spoken instruction reaches the cloud request marked as spoken, scrubbed like a typed one")
    func spokenFlagReachesCloudRequest() async throws {
        let recorded = RequestBox()
        let host = makeHost(cloudPauseProvider: { request in
            recorded.set(request)
            return nil
        })
        let request = GhostBrainRequest(
            context: "Hey Maya, ",
            app: app,
            requestKind: .instructedReply,
            instruction: "um so tell her thursday, my email is maya@example.com",
            instructionIsSpoken: true
        )
        _ = await host.handleInstructedReply(request)
        let sent = try #require(recorded.value)
        #expect(sent.instructionIsSpoken)
        #expect(sent.instruction?.contains("maya@example.com") == false)
    }

    // MARK: - Written ahead

    /// The request the keyboard builds from a terminal transcript line
    /// (`endVoiceListening` → `launchInstructedReply`), mirrored here.
    private func keyboardRequest(for line: GhostBrainResponse, draft: String, field: String?) -> GhostBrainRequest {
        let transcript = line.suggestion!.trimmingCharacters(in: .whitespacesAndNewlines)
        let instruction = VoiceInstructionPolicy.boundedTranscript(transcript)
        let replyID = UUID().uuidString
        let fitted = GhostBrainRequest.fittedInstructedReplyDraft(
            draft, instruction: instruction, app: app, fieldSessionIdentifier: field,
            opportunityID: replyID, refineText: nil, streamResponses: true, instructionIsSpoken: true
        )
        return GhostBrainRequest(
            context: fitted, app: app, fieldSessionIdentifier: field, opportunityID: replyID,
            requestKind: .instructedReply, instruction: instruction, refineText: nil,
            streamResponses: true, instructionIsSpoken: true
        )
    }

    @Test("Written ahead: a listen may carry the reply's draft and field; the app's request matches the keyboard's exactly")
    func writtenAheadRequestMatchesKeyboard() throws {
        let field = UUID().uuidString
        let command = VoiceInstructionCommand(action: .listen, sessionID: session, replyDraft: "Hey Maya, ", fieldSessionIdentifier: field)
        #expect(command.isValid)
        let listen = GhostBrainRequest(voiceInstruction: command, app: app)
        #expect(GhostBrainServerHost.parseWireRequest(try JSONEncoder().encode(listen)) == .voiceInstruction(command, app: app))
        // Finish carries neither; a field without a draft, a bad field, or
        // an oversized draft is malformed.
        #expect(VoiceInstructionCommand(action: .finish, sessionID: session, replyDraft: "x").replyDraft == nil)
        let base: [String: Any] = ["v": 1, "context": "", "app": app, "streamResponses": true]
        for bad: [String: Any] in [
            ["action": "listen", "sessionID": session, "fieldSessionIdentifier": field],
            ["action": "listen", "sessionID": session, "replyDraft": "hi", "fieldSessionIdentifier": "nope"],
            ["action": "listen", "sessionID": session, "replyDraft": String(repeating: "d", count: 3_001)],
            ["action": "finish", "sessionID": session, "replyDraft": "hi"],
        ] {
            var object = base
            object["voiceInstruction"] = bad
            if bad["action"] as? String == "finish" {
                object.removeValue(forKey: "app")
                object.removeValue(forKey: "streamResponses")
            }
            #expect(try wire(object) == nil)
        }

        for (draft, said) in [("Hey Maya, ", "  tell her thursday works  "),
                              ("", "say yes"),
                              (String(repeating: "long draft ", count: 300), String(repeating: "and then ", count: 600))] {
            let line = GhostBrainResponse.voiceTranscript(said, elapsedMilliseconds: 2_000)
            let command = VoiceInstructionCommand(action: .listen, sessionID: session, replyDraft: draft, fieldSessionIdentifier: field)
            let ahead = try #require(GhostBrainServerHost.spokenReplyRequest(for: line, command: command, app: app))
            #expect(ahead.speculative == true)
            #expect(ahead.hasValidInstructionForKind)
            let real = keyboardRequest(for: line, draft: draft, field: field)
            #expect(InstructedReplySpeculations.key(for: ahead) == InstructedReplySpeculations.key(for: real))
        }
        // No draft (a steering follow-up) or no transcript: nothing to write.
        let line = GhostBrainResponse.voiceTranscript("say yes", elapsedMilliseconds: 1)
        #expect(GhostBrainServerHost.spokenReplyRequest(for: line, command: VoiceInstructionCommand(action: .listen, sessionID: session), app: app) == nil)
        #expect(GhostBrainServerHost.spokenReplyRequest(for: .voiceStopped(.noSpeech), command: command, app: app) == nil)
    }

    @Test("Written ahead: the transcript starts the reply before the keyboard asks, and its request is served from it with one cloud turn")
    func writtenAheadServesRealRequest() async throws {
        let calls = CallCounter()
        let host = makeHost(cloudPauseProvider: { _ in
            calls.increment()
            try? await Task.sleep(nanoseconds: 50_000_000)
            return CloudPauseProviderResponse(text: "Thursday works for me.")
        })
        let field = UUID().uuidString
        let command = VoiceInstructionCommand(action: .listen, sessionID: session, replyDraft: "Hey Maya, ", fieldSessionIdentifier: field)
        let line = GhostBrainResponse.voiceTranscript("tell her thursday works", elapsedMilliseconds: 2_000)
        host.writeAheadSpokenReply(line, command: command, app: app)
        // The keyboard's request arrives after its round trip.
        try await Task.sleep(nanoseconds: 20_000_000)
        let response = await host.handleInstructedReply(keyboardRequest(for: line, draft: "Hey Maya, ", field: field))
        #expect(response.outcome == .suggestion)
        #expect(response.suggestion?.contains("Thursday") == true)
        #expect(calls.value == 1)

        // A cancelled listen drops what it wrote ahead.
        host.writeAheadSpokenReplyWhileHolding("tell her friday", command: command, app: app)
        #expect(host.instructedReplySpeculations.startsBeforeTake == 1)
        host.writeAheadSpokenReply(.voiceStopped(.failed), command: command, app: app)
        #expect(host.instructedReplySpeculations.startsBeforeTake == 0)
    }

    // MARK: - Prompt

    @Test("The prompt tells the model a spoken instruction is a brain dump, and allows its length")
    func spokenPrompt() {
        let spoken = String(repeating: "and then ", count: 500) + "say yes"
        let prompt = CloudPausePromptBuilder.build(
            requestKind: .instructedReply,
            textBeforeCursor: "Hey Maya, ",
            register: .chat,
            instruction: spoken,
            instructionIsSpoken: true
        )
        #expect(prompt.userPrompt.contains(CloudPausePromptBuilder.spokenInstructionNote))
        #expect(prompt.userPrompt.contains("say yes"))
        // Only the retry after a fact-check rejection carries the retry line.
        #expect(!prompt.userPrompt.contains(CloudPausePromptBuilder.factsOnlyRetryNote))
        let retry = CloudPausePromptBuilder.build(
            requestKind: .instructedReply,
            textBeforeCursor: "Hey Maya, ",
            register: .chat,
            instruction: "say yes",
            instructionIsSpoken: true,
            retriesAfterUnsupportedFact: true
        )
        #expect(retry.userPrompt.contains(CloudPausePromptBuilder.factsOnlyRetryNote))
        #expect(retry.userPrompt.hasSuffix(CloudPausePromptBuilder.replyEndMarker + ":"))
        let typed = CloudPausePromptBuilder.build(
            requestKind: .instructedReply,
            textBeforeCursor: "Hey Maya, ",
            register: .chat,
            instruction: spoken
        )
        #expect(!typed.userPrompt.contains("InstructionSource: spoken"))
        #expect(!typed.userPrompt.contains("say yes"))
    }
}

private final class VoiceTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: CloudPauseRequest?
    func set(_ value: CloudPauseRequest) { lock.withLock { request = value } }
    var value: CloudPauseRequest? { lock.withLock { request } }
}

@Suite("Talk to @@: Parakeet")
struct ParakeetTests {
    /// A scripted transducer: `joins[frame]` lists the joint decisions for
    /// one frame in order; anything past the script is a blank.
    private final class ScriptedNetwork: ParakeetTransducerNetwork {
        typealias State = Int
        var joins: [Int: [(token: Int, duration: Int)]]
        private(set) var predicted: [Int] = []

        init(_ joins: [Int: [(token: Int, duration: Int)]]) {
            self.joins = joins
        }

        func predict(token: Int, state: Int?) throws -> Int {
            predicted.append(token)
            return (state ?? 0) + 1
        }

        func join(frame: Int, state: Int) throws -> (token: Int, duration: Int) {
            guard var queue = joins[frame], !queue.isEmpty else { return (ParakeetTDT.blankID, 1) }
            let next = queue.removeFirst()
            joins[frame] = queue
            return next
        }
    }

    @Test("TDT decoding: blanks skip by their duration, tokens feed the predictor, and zero-length steps never stall")
    func greedyDecode() throws {
        let network = ScriptedNetwork([
            0: [(ParakeetTDT.blankID, 2)],
            2: [(10, 0), (11, 0), (12, 0)],
            3: [(13, 3)],
            6: [(ParakeetTDT.blankID, 0)]
        ])
        let tokens = try ParakeetTDT.greedyDecode(frameCount: 8, network: network)
        // At frame 2 the second zero-length token is forced one frame
        // forward, so the third decision scripted there is never read.
        #expect(tokens == [10, 11, 13])
        // The predictor starts from blank and hears every emitted token.
        #expect(network.predicted == [ParakeetTDT.blankID, 10, 11, 13])
        #expect(try ParakeetTDT.greedyDecode(frameCount: 0, network: ScriptedNetwork([:])).isEmpty)
    }

    @Test("Vocabulary: SentencePiece pieces join into words")
    func vocabularyText() {
        let vocabulary = ParakeetVocabulary(pieces: [1: "▁tell", 2: "▁thurs", 3: "day", 4: ",", 5: "▁ok"])
        #expect(vocabulary.text(for: [1, 2, 3, 4, 5, ParakeetTDT.blankID, 99]) == "tell thursday, ok")
        #expect(vocabulary.text(for: []) == "")
    }

    @Test("Long speech is cut at its quietest 100 ms, inside the allowed range")
    func segmenterCutsAtQuietestPoint() {
        var samples = [Float](repeating: 0.5, count: 16_000 * 12)
        let quiet = 16_000 * 9 + 3_200
        for index in quiet..<(quiet + 1_600) { samples[index] = 0.001 }
        // A quieter spot outside the range is ignored.
        for index in 1_600..<3_200 { samples[index] = 0 }
        #expect(ParakeetSegmenter.quietestCut(in: samples, from: 16_000 * 6, to: 16_000 * 12) == quiet)
    }

    @Test("The model is pinned: one commit, Hugging Face only, every file sized and hashed")
    func manifestIsPinned() {
        #expect(ParakeetModelAsset.revision.count == 40)
        #expect(ParakeetModelAsset.files.count == 21)
        #expect(ParakeetModelAsset.totalBytes == 464_413_247)
        for file in ParakeetModelAsset.files {
            let url = ParakeetModelAsset.downloadURL(for: file)
            #expect(ModelDownloadNetworkPolicy.allows(url))
            #expect(url.absoluteString.contains("/resolve/\(ParakeetModelAsset.revision)/"))
            #expect(file.sha256.count == 64)
            #expect(file.bytes > 0)
            #expect(!file.path.contains(".."))
        }
        for name in [ParakeetModelAsset.preprocessor, ParakeetModelAsset.encoder, ParakeetModelAsset.decoder, ParakeetModelAsset.joint] {
            #expect(ParakeetModelAsset.files.contains { $0.path.hasPrefix(name + "/") })
        }
        #expect(ParakeetModelAsset.files.contains { $0.path == ParakeetModelAsset.vocabulary })
    }

    @Test("A download that fails verification installs nothing and leaves no partial files")
    func failedDownloadInstallsNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let requested = RequestLog()
        let store = ParakeetModelStore(rootDirectory: root, transport: ClosureModelDownloadTransport { request in
            requested.add(request.url)
            return ModelDownloadResponse(statusCode: 200, chunks: [Data("not the model".utf8)])
        }, retryDelay: .zero)
        #expect(!store.isInstalled)
        #expect(store.status == .missing)
        #expect(await store.install() == false)
        #expect(!store.isInstalled)
        #expect(store.status == .failed)
        // Three tries at the first file, then it stops.
        #expect(requested.urls.count == 3)
        #expect(requested.urls.allSatisfy { $0.map(ModelDownloadNetworkPolicy.allows) == true })
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        #expect(leftovers.isEmpty)
    }

    /// Runs only with `TILDE_PARAKEET_MODEL_DIR` pointing at an installed
    /// model: real speech from `say` through the real recognizer.
    @Test("Real model: Parakeet transcribes speech", .enabled(if: ProcessInfo.processInfo.environment["TILDE_PARAKEET_MODEL_DIR"] != nil))
    func realModelTranscribes() throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TILDE_PARAKEET_MODEL_DIR"]!)
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: audio) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", audio.path, "--data-format=LEF32@16000", "Thanks for the quick turnaround, let's sign on Monday."]
        try say.run()
        say.waitUntilExit()
        let data = try Data(contentsOf: audio)
        // WAVE header is 4 KB at most for `say`; find the data chunk.
        let marker = Data("data".utf8)
        let range = try #require(data.range(of: marker))
        let payload = data[(range.upperBound + 4)...]
        let samples = payload.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let recognizer = try ParakeetRecognizer(directory: directory)
        let text = try recognizer.transcribe(samples).lowercased()
        #expect(text.contains("turnaround"))
        #expect(text.contains("monday"))
    }

    /// Same gate: more than one 15 s window of speech is cut at a quiet
    /// point and every part makes it into the transcript.
    @Test("Real model: speech longer than one window is cut and joined", .enabled(if: ProcessInfo.processInfo.environment["TILDE_PARAKEET_MODEL_DIR"] != nil))
    func realModelLongSpeech() async throws {
        let model = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TILDE_PARAKEET_MODEL_DIR"]!)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-root-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = root.appendingPathComponent(ParakeetModelAsset.directoryName)
        try FileManager.default.createSymbolicLink(at: installed, withDestinationURL: model)
        let marker = model.appendingPathComponent(ParakeetModelStore.markerName)
        let hadMarker = FileManager.default.fileExists(atPath: marker.path)
        if !hadMarker { try Data().write(to: marker) }
        defer { if !hadMarker { try? FileManager.default.removeItem(at: marker) } }
        let store = ParakeetModelStore(rootDirectory: root)
        #expect(store.isInstalled)
        let sentences = [
            "First, thank them for the quick turnaround on the contract.",
            "Second, the numbers look right to me, including the delivery dates.",
            "Third, say we should plan to sign on Monday morning.",
            "Finally, ask whether the invoice goes to accounting or to me."
        ]
        var samples: [Float] = []
        for sentence in sentences {
            samples += try Self.speech(sentence)
            samples += [Float](repeating: 0, count: 8_000)
        }
        #expect(samples.count > ParakeetRecognizer.maximumSamples)
        let transcriber = ParakeetVoiceInstructionTranscriber(store: store, cache: ParakeetRecognizerCache(store: store))
        transcriber.append(samples)
        let text = await transcriber.finish().lowercased()
        for word in ["turnaround", "delivery", "monday", "invoice"] {
            #expect(text.contains(word), "missing \(word) in \(text)")
        }
    }

    /// Gated on `TILDE_PARAKEET_BENCH` too: prints the median time of one
    /// recognizer pass over short, medium, and long speech (numbers only).
    @Test("Real model: pass timing", .enabled(if: ProcessInfo.processInfo.environment["TILDE_PARAKEET_MODEL_DIR"] != nil
        && ProcessInfo.processInfo.environment["TILDE_PARAKEET_BENCH"] != nil))
    func realModelPassTiming() throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TILDE_PARAKEET_MODEL_DIR"]!)
        let recognizer = try ParakeetRecognizer(directory: directory)
        let clips = [
            "Tell them yes, Monday works.",
            "Thanks for the quick turnaround, let's sign the contract on Monday morning if that works.",
            "First, thank them for the quick turnaround on the contract. Second, the numbers look right to me, including the delivery dates. Third, say we should plan to sign on Monday morning, and ask about the invoice.",
        ]
        for clip in clips {
            let samples = try Self.speech(clip)
            _ = try recognizer.transcribe(samples)
            var times: [Double] = []
            for _ in 0..<9 {
                let began = ProcessInfo.processInfo.systemUptime
                _ = try recognizer.transcribe(samples)
                times.append((ProcessInfo.processInfo.systemUptime - began) * 1_000)
            }
            times.sort()
            print(String(format: "parakeet-pass audio %.1f s: median %.1f ms, min %.1f, max %.1f",
                         Double(samples.count) / 16_000, times[4], times[0], times[8]))
        }
    }

    /// Same gate: speech streamed in real time, then quiet. The live loop
    /// reads it once the writer goes quiet, so letting go reuses that read
    /// (no pass after release) and the words match a fresh read.
    @Test("Real model: letting go after the writer went quiet needs no final pass", .enabled(if: ProcessInfo.processInfo.environment["TILDE_PARAKEET_MODEL_DIR"] != nil))
    func realModelReusesEndpointPass() async throws {
        let model = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TILDE_PARAKEET_MODEL_DIR"]!)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-root-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(ParakeetModelAsset.directoryName),
            withDestinationURL: model
        )
        let marker = model.appendingPathComponent(ParakeetModelStore.markerName)
        let hadMarker = FileManager.default.fileExists(atPath: marker.path)
        if !hadMarker { try Data().write(to: marker) }
        defer { if !hadMarker { try? FileManager.default.removeItem(at: marker) } }
        let store = ParakeetModelStore(rootDirectory: root)
        let cache = ParakeetRecognizerCache(store: store)
        let speech = try Self.speech("Tell them yes, Monday works.")
        let fresh = try cache.recognizer().transcribe(speech + [Float](repeating: 0, count: 9_600))

        let transcriber = ParakeetVoiceInstructionTranscriber(store: store, cache: cache)
        transcriber.startLivePassesForTesting { _ in }
        // 100 ms chunks in real time, then 600 ms of a quiet room.
        var rng = SystemRandomNumberGenerator()
        let audio = speech + [Float](repeating: 0, count: 9_600)
        var offset = 0
        while offset < audio.count {
            let chunk = audio[offset..<min(audio.count, offset + 1_600)].map {
                $0 + Float.random(in: -0.002...0.002, using: &rng)
            }
            transcriber.append(chunk)
            offset += 1_600
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let began = ProcessInfo.processInfo.systemUptime
        let text = await transcriber.finish()
        let finishMilliseconds = (ProcessInfo.processInfo.systemUptime - began) * 1_000
        print(String(format: "parakeet-finish after quiet: %.1f ms, timing %@", finishMilliseconds, transcriber.lastTiming.description))
        #expect(transcriber.lastTiming["finalPassReused"] == "true")
        #expect(text.lowercased().filter(\.isLetter) == fresh.lowercased().filter(\.isLetter))
        #expect(finishMilliseconds < 20)
    }

    private static func speech(_ sentence: String) throws -> [Float] {
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: audio) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", audio.path, "--data-format=LEF32@16000", sentence]
        try say.run()
        say.waitUntilExit()
        let data = try Data(contentsOf: audio)
        let range = try #require(data.range(of: Data("data".utf8)))
        return data[(range.upperBound + 4)...].withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL?] = []
    func add(_ url: URL?) { lock.withLock { items.append(url) } }
    var urls: [URL?] { lock.withLock { items } }
}

@Suite("Talk to @@: level bars motion")
struct LevelBarsMotionTests {
    @Test("Bars climb to a loud voice over a few frames, spread by band shape, hold steady at the top, and fall back gently in silence")
    func barsRiseAndFall() {
        var bars = VoiceInstructionListener.LevelBars()
        let loud = VoiceLevel(rms: 0.05, bands: [1, 0.6, 0.3, 0.1, 0])
        let first = VoiceInstructionListener.nextFrame(&bars, heard: loud)
        // No snapping to the top in one frame.
        #expect(first[0] > 0)
        #expect(first[0] <= 4)
        var frames: [[Int]] = [first]
        for _ in 0..<12 { frames.append(VoiceInstructionListener.nextFrame(&bars, heard: loud)) }
        let settled = frames.last!
        #expect(settled[0] >= 7)
        #expect(settled[0] > settled[4])
        // Held loud, the top bar never flickers between steps.
        let tail = frames.suffix(6).map { $0[0] }
        #expect(Set(tail).count == 1)
        // A voice wobbling around one loudness keeps the bars still.
        var wobble = VoiceInstructionListener.LevelBars()
        for _ in 0..<15 { _ = VoiceInstructionListener.nextFrame(&wobble, heard: VoiceLevel(rms: 0.02, bands: [1, 0.6, 0.3, 0.1, 0])) }
        let steady = (0..<10).map { step in
            VoiceInstructionListener.nextFrame(&wobble, heard: VoiceLevel(rms: step % 2 == 0 ? 0.018 : 0.022, bands: [1, 0.6, 0.3, 0.1, 0]))[0]
        }
        #expect(Set(steady).count == 1)
        // Silence: down gently, then all the way to the baseline.
        let quiet = VoiceInstructionListener.nextFrame(&bars, heard: .silent)
        #expect(quiet[0] > 0)
        #expect(quiet[0] < settled[0])
        for _ in 0..<30 { _ = VoiceInstructionListener.nextFrame(&bars, heard: .silent) }
        #expect(VoiceInstructionListener.nextFrame(&bars, heard: .silent).allSatisfy { $0 == 0 })
    }

    @Test("The band analysis finds a low tone low and a high tone high")
    func spectrumBands() {
        func tone(_ hertz: Double) -> [Float] {
            (0..<2_048).map { Float(sin(2 * Double.pi * hertz * Double($0) / 16_000)) * 0.3 }
        }
        let low = VoiceSpectrum.bands(tone(200), sampleRate: 16_000)
        let high = VoiceSpectrum.bands(tone(3_000), sampleRate: 16_000)
        #expect(low.count == VoiceSpectrum.bandCount)
        #expect(low.firstIndex(of: 1) == 0)
        #expect(high.firstIndex(of: 1) == VoiceSpectrum.bandCount - 1)
        #expect(VoiceSpectrum.bands([Float](repeating: 0, count: 512), sampleRate: 16_000).allSatisfy { $0 == 0 })
        #expect(VoiceSpectrum.level(tone(440), sampleRate: 16_000).rms > 0.2)
    }
}

@Suite("@@ speed scoreboard")
struct InstructedReplySpeedScoreboardTests {
    @Test("A landed line carries only timings and the spoken flag, and is valid only in order")
    func landedEvent() throws {
        let typed = InstructedReplyEvent.landed(firstVisibleMilliseconds: 900, landedMilliseconds: 1_500, spoken: false, voiceMilliseconds: 200)
        #expect(typed.isValid)
        #expect(typed.voiceMilliseconds == nil)
        let spoken = InstructedReplyEvent.landed(firstVisibleMilliseconds: 1_100, landedMilliseconds: 1_700, spoken: true, voiceMilliseconds: 180)
        #expect(spoken.isValid)
        let decoded = try JSONDecoder().decode(InstructedReplyEvent.self, from: JSONEncoder().encode(spoken))
        #expect(decoded == spoken)
        #expect(!InstructedReplyEvent(kind: .landed, firstVisibleMilliseconds: 900, landedMilliseconds: 800, spoken: false).isValid)
        #expect(!InstructedReplyEvent(kind: .landed, reason: .timeout, firstVisibleMilliseconds: 1, landedMilliseconds: 2, spoken: false).isValid)
        #expect(!InstructedReplyEvent(kind: .sent, firstVisibleMilliseconds: 1, landedMilliseconds: 2, spoken: false).isValid)
        #expect(!InstructedReplyEvent(kind: .failed, reason: .timeout, firstVisibleMilliseconds: 1).isValid)
    }

    @Test("Every scoreboard field survives the diagnostics redactor as a number or fixed token")
    func scoreboardFieldsAreLogSafe() {
        for key in ["firstVisibleMilliseconds", "landedMilliseconds", "voiceMilliseconds", "sceneMilliseconds",
                    "prepMilliseconds", "memoryMilliseconds", "promptBuildMilliseconds", "clientMilliseconds",
                    "sessionMilliseconds", "cloudMilliseconds", "cleanMilliseconds", "providerMilliseconds",
                    "postMilliseconds", "promptChars", "outputChars", "memories", "startMilliseconds",
                    "listenedMilliseconds", "finishMilliseconds", "transcriptChars", "loadMilliseconds",
                    "livePasses", "livePassMaxMilliseconds", "livePassAverageMilliseconds",
                    "finalPassMilliseconds", "windows", "audioMilliseconds", "endpointPasses",
                    "preprocessorMilliseconds", "encoderMilliseconds", "decodeMilliseconds"] {
            #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: key, value: "1234") == "\(key)=1234")
            #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: key, value: "hello") != "\(key)=hello")
        }
        for kind in ["warm", "standby", "fresh"] {
            #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "sessionKind", value: kind) == "sessionKind=\(kind)")
        }
        #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "spoken", value: "true") == "spoken=true")
        #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "finalPassReused", value: "true") == "finalPassReused=true")
        #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "finalPassReused", value: "hello") != "finalPassReused=hello")
    }
}
