import AVFoundation
import Foundation
import Testing
@testable import Keystorm

/// The shortcut-press microphone: started in the background, audio held in memory before the take starts, handed
/// to capture in order, dropped unwritten when the take never starts, and an ordinary microphone when the early
/// start fails. Fake microphones only, except one opt-in hardware test.
@MainActor
@Suite(.serialized)
struct MicrophonePrerollTests {
    @Test func `Held audio is handed over in order, then live audio follows directly`() throws {
        let relay = PrerollRelay(maximumSeconds: 1)
        relay.receive(try buffer(), stamp(frame: 0))
        relay.receive(try buffer(), stamp(frame: 1_600))
        relay.event(.configurationChanged)
        #expect(abs(relay.heldSeconds - 0.2) < 0.000_1)
        let received = Received()
        relay.goLive(deliver: { _, timestamp in received.add(timestamp.sampleTime ?? -1) },
                     onEvent: { received.add(event: $0) })
        relay.receive(try buffer(), stamp(frame: 3_200))
        #expect(received.frames == [0, 1_600, 3_200])
        #expect(received.events == [.configurationChanged])
        #expect(relay.heldSeconds == 0)
    }

    @Test func `Past the limit the oldest audio goes, never a middle piece`() throws {
        let relay = PrerollRelay(maximumSeconds: 0.2)
        for frame in stride(from: Int64(0), through: 6_400, by: 1_600) { relay.receive(try buffer(), stamp(frame: frame)) }
        let received = Received()
        relay.goLive(deliver: { _, timestamp in received.add(timestamp.sampleTime ?? -1) }, onEvent: { _ in })
        #expect(received.frames == [4_800, 6_400])
    }

    @Test func `A closed relay drops what it held and ignores what still arrives`() throws {
        let relay = PrerollRelay(maximumSeconds: 1)
        relay.receive(try buffer(), stamp(frame: 0))
        relay.close()
        relay.receive(try buffer(), stamp(frame: 1_600))
        let received = Received()
        relay.goLive(deliver: { _, timestamp in received.add(timestamp.sampleTime ?? -1) }, onEvent: { _ in })
        #expect(received.frames.isEmpty)
        #expect(relay.heldSeconds == 0)
    }

    @Test func `Without microphone access nothing is opened`() {
        var made = 0
        let preroll = MicrophonePreroll(makeMicrophone: { made += 1; return FakePrerollMicrophone() },
                                        isAuthorized: { false })
        preroll.arm()
        #expect(!preroll.isArmed)
        #expect(made == 0)
        #expect(preroll.takeArmedSource() == nil)
    }

    @Test func `An unclaimed microphone is stopped and its audio dropped`() throws {
        let fake = FakePrerollMicrophone()
        let preroll = MicrophonePreroll(makeMicrophone: { fake }, isAuthorized: { true })
        preroll.arm()
        #expect(preroll.isArmed)
        #expect(fake.startCount == 1)
        try fake.push(frames: 1_600, at: 0)
        preroll.disarm()
        #expect(!preroll.isArmed)
        #expect(fake.stopCount == 1)
        #expect(preroll.takeArmedSource() == nil)
        // Arming twice opens one microphone only.
        let second = MicrophonePreroll(makeMicrophone: { FakePrerollMicrophone() }, isAuthorized: { true })
        second.arm(); second.arm()
        #expect(second.takeArmedSource() != nil)
        #expect(second.takeArmedSource() == nil)
    }

    @Test func `An early start that fails drops the pre-roll at once`() async {
        let fake = FakePrerollMicrophone()
        let preroll = MicrophonePreroll(makeMicrophone: { fake }, isAuthorized: { true })
        preroll.arm()
        fake.fail()
        await waitUntil { !preroll.isArmed }
        #expect(!preroll.isArmed)
        #expect(fake.stopCount == 1)
    }

    @Test func `The take keeps the words spoken before it started`() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = FakePrerollMicrophone()
        let preroll = MicrophonePreroll(makeMicrophone: { fake }, isAuthorized: { true })
        let capture = AudioCapture(sourceFactory: { preroll.takeArmedSource() ?? FakeCaptureSource() },
                                   clock: FakeCaptureClock().clock, stallTimeout: 2, firstBufferTimeout: 5,
                                   allowsDebugFixture: false)
        preroll.arm()
        fake.becomeReady()
        // A slow destination check holds more than the live mirror's ordinary queue.
        for index in 0..<20 { try fake.push(frames: 1_600, at: Int64(index * 1_600)) }
        let log = CaptureSourceLog()
        _ = try await capture.start(directory: directory, startTime: 0, intervalID: UUID(), enableLivePreview: true,
            onCommit: { log.commit($0) }, onFailure: { log.fail($0) }, onInterruption: { log.interrupt($0) })
        #expect(!preroll.isArmed)
        #expect(fake.startCount == 1, "Capture reused the running microphone instead of opening another.")
        try fake.push(frames: 1_600, at: 32_000)
        let preview = try #require(await capture.liveWindow(after: 0))
        #expect(preview.startTime == 0)
        #expect(preview.samples.count == 33_600)
        try await capture.pause()
        #expect(log.failures.isEmpty)
        #expect(log.interruptions.isEmpty)
        #expect(log.segments.map(\.frameCount).reduce(0, +) == 33_600)
        #expect(fake.stopCount == 1)
    }

    @Test func `Capture waits for a microphone that is still coming up`() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = FakePrerollMicrophone()
        let preroll = MicrophonePreroll(makeMicrophone: { fake }, isAuthorized: { true })
        let capture = AudioCapture(sourceFactory: { preroll.takeArmedSource() ?? FakeCaptureSource() },
                                   clock: FakeCaptureClock().clock, allowsDebugFixture: false)
        preroll.arm()
        let log = CaptureSourceLog()
        let starting = Task {
            try await capture.start(directory: directory, startTime: 0, intervalID: UUID(),
                onCommit: { log.commit($0) }, onFailure: { log.fail($0) }, onInterruption: { log.interrupt($0) })
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!capture.isRecording)
        fake.becomeReady()
        _ = try await starting.value
        #expect(capture.isRecording)
        try fake.push(frames: 1_600, at: 0)
        try await capture.pause()
        #expect(log.segments.map(\.frameCount).reduce(0, +) == 1_600)
    }

    @Test func `A failed early start falls back to an ordinary microphone and the take still records`() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = FakePrerollMicrophone()
        let ordinary = FakeCaptureSource()
        let source = PrerollCaptureSource(microphone: fake, maximumSeconds: 4, makeFallback: { ordinary })
        let capture = AudioCapture(sourceFactory: { source }, clock: FakeCaptureClock().clock, allowsDebugFixture: false)
        fake.fail()
        let log = CaptureSourceLog()
        _ = try await capture.start(directory: directory, startTime: 0, intervalID: UUID(),
            onCommit: { log.commit($0) }, onFailure: { log.fail($0) }, onInterruption: { log.interrupt($0) })
        #expect(ordinary.openCount == 1)
        #expect(ordinary.startCount == 1)
        try ordinary.push(frames: 1_600, at: 0)
        try await capture.pause()
        #expect(log.failures.isEmpty)
        #expect(log.segments.map(\.frameCount).reduce(0, +) == 1_600)
        #expect(ordinary.stopCount == 1)
    }

    @Test func `A microphone that never comes up fails the Start instead of hanging`() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = FakePrerollMicrophone()
        let source = PrerollCaptureSource(microphone: fake, maximumSeconds: 4, readyTimeout: .milliseconds(50),
                                          makeFallback: { FakeCaptureSource() })
        let capture = AudioCapture(sourceFactory: { source }, clock: FakeCaptureClock().clock, allowsDebugFixture: false)
        let error = await #expect(throws: KeystormError.self) {
            _ = try await capture.start(directory: directory, startTime: 0, intervalID: UUID(),
                onCommit: { _ in }, onFailure: { _ in })
        }
        #expect(error?.localizedDescription.contains("did not start in time") == true)
        #expect(!capture.isRecording)
        #expect(fake.stopCount >= 1, "The microphone that never came up is released.")
    }

    @Test func `Cancelling a Start that waits for the microphone ends the wait at once`() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = FakePrerollMicrophone()
        let source = PrerollCaptureSource(microphone: fake, maximumSeconds: 4, readyTimeout: .seconds(60),
                                          makeFallback: { FakeCaptureSource() })
        let capture = AudioCapture(sourceFactory: { source }, clock: FakeCaptureClock().clock, allowsDebugFixture: false)
        let starting = Task {
            try await capture.start(directory: directory, startTime: 0, intervalID: UUID(),
                onCommit: { _ in }, onFailure: { _ in })
        }
        try await Task.sleep(for: .milliseconds(20))
        let cancelledAt = ContinuousClock.now
        starting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await starting.value }
        #expect(cancelledAt.duration(to: .now) < .seconds(2))
        #expect(!capture.isRecording)
        // A late "ready" from the abandoned microphone changes nothing.
        fake.becomeReady()
        try await Task.sleep(for: .milliseconds(20))
        #expect(!capture.isRecording)
    }

    /// Opt-in, real microphone, existing permission only: arming returns at once, and ambient audio from before the
    /// take started is in the take. Nothing is kept; the temporary folder is removed.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KEYSTORM_RUN_DICTATION_CAPTURE"] == "1"),
          .timeLimit(.minutes(1)))
    func `The real microphone keeps audio from before the take started`() async throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            try Test.cancel("Microphone access is not granted; no permission prompt was requested.")
        }
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let preroll = MicrophonePreroll()
        let capture = AudioCapture(sourceFactory: { preroll.takeArmedSource() ?? EngineCaptureSource() },
                                   allowsDebugFixture: false)
        let armStarted = ContinuousClock.now
        preroll.arm()
        let armDuration = ContinuousClock.now - armStarted
        try #require(preroll.isArmed)
        // The destination check and durable setup would run here.
        try await Task.sleep(for: .milliseconds(900))
        let log = CaptureSourceLog()
        let interval = try await capture.start(directory: directory, startTime: 0, intervalID: UUID(),
            onCommit: { log.commit($0) }, onFailure: { log.fail($0) }, onInterruption: { log.interrupt($0) })
        try await Task.sleep(for: .milliseconds(300))
        try await capture.pause()
        let seconds = Double(log.segments.map(\.frameCount).reduce(0, +)) / interval.sampleRate
        print("preroll-hardware arm=\(armDuration) captured=\(seconds) s")
        #expect(armDuration < .milliseconds(50), "Arming must not wait for the input to come up.")
        #expect(log.failures.isEmpty)
        #expect(log.interruptions.isEmpty)
        // 1.2 s passed since arming; without the pre-roll only the last 0.3 s would be there.
        #expect(seconds > 0.6, "Captured \(seconds) s")
    }
}

/// A pre-roll microphone driven by the test: it comes up, fails or delivers only when told to.
final class FakePrerollMicrophone: PrerollMicrophone, @unchecked Sendable {
    private let lock = NSLock()
    private var deliver: (@Sendable (AVReadOnlyAudioPCMBuffer, CaptureTimestamp) -> Void)?
    private var ready: (@Sendable (Result<AVAudioFormat, any Error>) -> Void)?
    private var starts = 0
    private var stops = 0
    var startCount: Int { lock.withLock { starts } }
    var stopCount: Int { lock.withLock { stops } }

    func start(deliver: @escaping @Sendable (AVReadOnlyAudioPCMBuffer, CaptureTimestamp) -> Void,
               onEvent: @escaping @Sendable (CaptureSourceEvent) -> Void,
               ready: @escaping @Sendable (Result<AVAudioFormat, any Error>) -> Void) {
        lock.withLock {
            starts += 1
            self.deliver = deliver
            self.ready = ready
        }
    }

    func stop() {
        lock.withLock {
            stops += 1
            deliver = nil
        }
    }

    func becomeReady() {
        let ready = lock.withLock { self.ready }
        ready?(.success(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!))
    }

    func fail() {
        let ready = lock.withLock { self.ready }
        ready?(.failure(KeystormError.message("No input.")))
    }

    func push(frames: Int, at frame: Int64) throws {
        let deliver = lock.withLock { self.deliver }
        deliver?(try buffer(frames: AVAudioFrameCount(frames)), stamp(frame: frame))
    }
}

private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private var storedFrames: [Int64] = []
    private var storedEvents: [CaptureSourceEvent] = []
    var frames: [Int64] { lock.withLock { storedFrames } }
    var events: [CaptureSourceEvent] { lock.withLock { storedEvents } }
    func add(_ frame: Int64) { lock.withLock { storedFrames.append(frame) } }
    func add(event: CaptureSourceEvent) { lock.withLock { storedEvents.append(event) } }
}

private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("Keystorm-Preroll-\(UUID().uuidString)", isDirectory: true)
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
}

private func buffer(frames: AVAudioFrameCount = 1_600) throws -> AVReadOnlyAudioPCMBuffer {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    let channels = try #require(buffer.floatChannelData)
    channels[0].update(repeating: 0.25, count: Int(frames))
    return AVReadOnlyAudioPCMBuffer(copying: buffer)
}

private func stamp(frame: Int64) -> CaptureTimestamp {
    CaptureTimestamp(sampleTime: frame, hostTime: AVAudioTime.hostTime(forSeconds: 200 + Double(frame) / 16_000))
}
