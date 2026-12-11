import AppKit
import AVFoundation
import Foundation

/// A microphone the pre-roll can start without making its caller wait for the input to come up.
protocol PrerollMicrophone: AnyObject, Sendable {
    /// Returns at once. `ready` reports the input format once audio flows, or why it could not start; `deliver`
    /// and `onEvent` may be called on any thread.
    func start(deliver: @escaping @Sendable (AVReadOnlyAudioPCMBuffer, CaptureTimestamp) -> Void,
               onEvent: @escaping @Sendable (CaptureSourceEvent) -> Void,
               ready: @escaping @Sendable (Result<AVAudioFormat, any Error>) -> Void)
    /// Releases the input. Safe at any time, also before `ready` was called.
    func stop()
}

/// The pre-roll's microphone. AVAudioEngine starts on its own serial queue, so the shortcut press, the destination
/// check and the HUD never wait for the input to come up (a few hundred ms, more on a Bluetooth headset). Every
/// engine call runs on that queue.
final class QueuedEngineMicrophone: PrerollMicrophone, @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.mitternacht.Keystorm.preroll-microphone", qos: .userInteractive)
    // Queue-confined.
    private var engine: AVAudioEngine?
    private var observers: [(NotificationCenter, any NSObjectProtocol)] = []
    /// Set by `stop()` at once and read on the queue before each slow step, so a stop during a start ends it there
    /// instead of after the input is fully up (the microphone indicator would stay lit for the whole start).
    private let flags = NSLock()
    private var cancelled = false
    private var starting = false

    private var isCancelled: Bool { flags.withLock { cancelled } }

    func start(deliver: @escaping @Sendable (AVReadOnlyAudioPCMBuffer, CaptureTimestamp) -> Void,
               onEvent: @escaping @Sendable (CaptureSourceEvent) -> Void,
               ready: @escaping @Sendable (Result<AVAudioFormat, any Error>) -> Void) {
        flags.withLock { starting = true }
        queue.async { [self] in
            defer { flags.withLock { starting = false } }
            guard !isCancelled else { ready(.failure(CancellationError())); return }
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                ready(.failure(KeystormError.message("The microphone has no usable audio format right now.")))
                return
            }
            guard !isCancelled else { ready(.failure(CancellationError())); return }
            do {
                try input.installAudioTap(
                    onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate * 0.1), format: format
                ) { buffer, time in
                    deliver(buffer, CaptureTimestamp(time))
                }
                engine.prepare()
                guard !isCancelled else {
                    input.removeTap(onBus: 0)
                    ready(.failure(CancellationError()))
                    return
                }
                try engine.start()
            } catch {
                input.removeTap(onBus: 0)
                engine.stop()
                ready(.failure(error))
                return
            }
            self.engine = engine
            let center = NotificationCenter.default
            observers.append((center, center.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { _ in onEvent(.configurationChanged) }))
            let workspace = NSWorkspace.shared.notificationCenter
            observers.append((workspace, workspace.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
            ) { _ in onEvent(.willSleep) }))
            ready(.success(format))
        }
    }

    /// While a start is under way the caller never waits for it: the start ends at its next step and the input is
    /// released right after. Otherwise the input is released before this returns, like `EngineCaptureSource`, so a
    /// resume never runs two engines at once and capture's stop timing stays real.
    func stop() {
        let startInProgress = flags.withLock { () -> Bool in
            cancelled = true
            return starting
        }
        if startInProgress { queue.async { [self] in teardown() } } else { queue.sync { teardown() } }
    }

    private func teardown() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }
}

/// Audio the microphone delivered before the take's writer existed. Memory only; nothing here is ever written.
/// The audio thread appends; `goLive` hands every held buffer over in order, then forwards live audio directly.
final class PrerollRelay: @unchecked Sendable {
    typealias Deliver = @Sendable (AVReadOnlyAudioPCMBuffer, CaptureTimestamp) -> Void
    typealias EventSink = @Sendable (CaptureSourceEvent) -> Void

    /// Held while handing over, so a live buffer that arrives meanwhile waits and stays in order.
    private let lock = NSLock()
    private var held: [(AVReadOnlyAudioPCMBuffer, CaptureTimestamp)] = []
    private var heldDuration: Double = 0
    private var heldEvents: [CaptureSourceEvent] = []
    private var deliver: Deliver?
    private var onEvent: EventSink?
    private var closed = false
    /// The oldest audio is dropped past this. A dropped head only makes the take start later; it never leaves a gap.
    let maximumSeconds: Double

    init(maximumSeconds: Double) {
        self.maximumSeconds = maximumSeconds
    }

    var heldSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return heldDuration
    }

    func receive(_ buffer: AVReadOnlyAudioPCMBuffer, _ timestamp: CaptureTimestamp) {
        lock.lock()
        if closed { lock.unlock(); return }
        if let deliver {
            lock.unlock()
            deliver(buffer, timestamp)
            return
        }
        held.append((buffer, timestamp))
        heldDuration += Self.seconds(of: buffer)
        // A microsecond of slack: buffer durations are sums of doubles.
        while heldDuration > maximumSeconds + 0.000_001, held.count > 1 {
            heldDuration -= Self.seconds(of: held.removeFirst().0)
        }
        lock.unlock()
    }

    func event(_ event: CaptureSourceEvent) {
        lock.lock()
        if closed { lock.unlock(); return }
        if let onEvent {
            lock.unlock()
            onEvent(event)
            return
        }
        heldEvents.append(event)
        lock.unlock()
    }

    func goLive(deliver: @escaping Deliver, onEvent: @escaping EventSink) {
        lock.lock(); defer { lock.unlock() }
        guard !closed, self.deliver == nil else { return }
        for (buffer, timestamp) in held {
            var replayTime = timestamp
            replayTime.isPreroll = true
            deliver(buffer, replayTime)
        }
        for event in heldEvents { onEvent(event) }
        held.removeAll()
        heldEvents.removeAll()
        heldDuration = 0
        self.deliver = deliver
        self.onEvent = onEvent
    }

    /// Drops everything held and ignores whatever still arrives.
    func close() {
        lock.lock(); defer { lock.unlock() }
        closed = true
        held.removeAll()
        heldEvents.removeAll()
        heldDuration = 0
        deliver = nil
        onEvent = nil
    }

    private static func seconds(of buffer: AVReadOnlyAudioPCMBuffer) -> Double {
        let rate = buffer.format.sampleRate
        return rate > 0 ? Double(buffer.frameLength) / rate : 0
    }
}

/// A microphone that is already starting or running when capture asks for one. Capture sees an ordinary source
/// whose first buffers arrive at once: the audio since the shortcut press, with its original sample and host
/// times, so the writer's continuity checks see one unbroken stream. If the early start failed, it quietly opens
/// an ordinary `EngineCaptureSource` instead, so a failed pre-roll never fails the take.
@MainActor
final class PrerollCaptureSource: CaptureSource {
    private let microphone: any PrerollMicrophone
    private let relay: PrerollRelay
    private let makeFallback: @MainActor () -> any CaptureSource
    private var readiness: Result<AVAudioFormat, any Error>?
    private var readyWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// How long capture waits for a microphone that is still coming up. Past it this Start fails with a message
    /// instead of sitting on "Starting" (a Bluetooth headset can hang while it switches profiles).
    let readyTimeout: Duration
    private var fallback: (any CaptureSource)?
    private var started = false
    private var stopped = false
    /// Called once if the early start fails, so an unclaimed pre-roll is dropped at once.
    var onFailure: (@MainActor () -> Void)?

    init(microphone: any PrerollMicrophone, maximumSeconds: Double, readyTimeout: Duration = .seconds(6),
         makeFallback: @escaping @MainActor () -> any CaptureSource = { EngineCaptureSource() }) {
        self.microphone = microphone
        self.makeFallback = makeFallback
        self.readyTimeout = readyTimeout
        let relay = PrerollRelay(maximumSeconds: maximumSeconds)
        self.relay = relay
        microphone.start(deliver: { relay.receive($0, $1) }, onEvent: { relay.event($0) },
                         ready: { [weak self] result in
                             Task { @MainActor [weak self] in self?.settle(result) }
                         })
    }

    var heldSeconds: Double { relay.heldSeconds }
    var isReady: Bool { if case .success = readiness { true } else { false } }

    private func settle(_ result: Result<AVAudioFormat, any Error>) {
        guard readiness == nil else { return }
        readiness = result
        resumeReadyWaiters()
        if case .failure = result { onFailure?() }
    }

    private func resumeReadyWaiters() {
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func resumeReadyWaiter(_ id: UUID) {
        readyWaiters.removeValue(forKey: id)?.resume()
    }

    /// Armed only after access was granted, so this never prompts.
    func requestAccess() async -> Bool { true }

    func open() async throws -> AVAudioFormat {
        if readiness == nil, !stopped {
            let waiter = UUID()
            let timeout = Task { @MainActor [weak self, readyTimeout] in
                try? await Task.sleep(for: readyTimeout)
                self?.resumeReadyWaiter(waiter)
            }
            // Escape or a failed Start ends the wait at once.
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled { continuation.resume() } else { readyWaiters[waiter] = continuation }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.resumeReadyWaiter(waiter) }
            }
            timeout.cancel()
        }
        if Task.isCancelled || stopped {
            stop()
            throw CancellationError()
        }
        guard let readiness else {
            stop()
            throw KeystormError.message("The microphone did not start in time. Check the input in System Settings → Sound, then try again.")
        }
        if case .success(let format) = readiness { return format }
        // The early start failed: open the microphone the ordinary way.
        relay.close()
        microphone.stop()
        let source = makeFallback()
        fallback = source
        guard await source.requestAccess() else {
            throw KeystormError.message("Microphone access is required. Enable it in System Settings → Privacy & Security → Microphone.")
        }
        return try await source.open()
    }

    func start(deliver: @escaping @Sendable (AVReadOnlyAudioPCMBuffer, CaptureTimestamp) -> Void,
               onEvent: @escaping @Sendable (CaptureSourceEvent) -> Void) throws {
        if let fallback { return try fallback.start(deliver: deliver, onEvent: onEvent) }
        guard !started, !stopped else { throw KeystormError.message("The microphone was already started.") }
        started = true
        relay.goLive(deliver: deliver, onEvent: onEvent)
    }

    func stop() {
        stopped = true
        relay.close()
        microphone.stop()
        fallback?.stop()
        // A capture still waiting in `open` ends instead of hanging.
        resumeReadyWaiters()
    }
}

/// Turns the microphone on at the shortcut press, before the destination check and the take's durable setup, so
/// the first words are kept. The audio stays in memory until the take's capture claims the source. If the take
/// never starts (a password field, a blocked app, an error), the audio is dropped and never written.
@MainActor
final class MicrophonePreroll {
    /// The most audio held before the take starts. Well inside the writer's own 10 s admission bound.
    nonisolated static let maximumSeconds: Double = 4
    /// A microphone that nobody claimed is turned off after this long.
    static let expiry: Duration = .seconds(10)

    private let makeMicrophone: @MainActor () -> (any PrerollMicrophone)?
    private let makeFallback: @MainActor () -> any CaptureSource
    private let isAuthorized: @MainActor () -> Bool
    private var armed: PrerollCaptureSource?
    private var expiryTask: Task<Void, Never>?

    init(makeMicrophone: @escaping @MainActor () -> (any PrerollMicrophone)? = { QueuedEngineMicrophone() },
         makeFallback: @escaping @MainActor () -> any CaptureSource = { EngineCaptureSource() },
         isAuthorized: @escaping @MainActor () -> Bool = {
             AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
         }) {
        self.makeMicrophone = makeMicrophone
        self.makeFallback = makeFallback
        self.isAuthorized = isAuthorized
    }

    var isArmed: Bool { armed != nil }

    /// Returns at once; the input comes up in the background. Without microphone access already granted it does
    /// nothing, and the take opens the microphone and asks as before.
    func arm() {
        guard armed == nil, isAuthorized(), let microphone = makeMicrophone() else { return }
        let source = PrerollCaptureSource(microphone: microphone, maximumSeconds: Self.maximumSeconds,
                                          makeFallback: makeFallback)
        source.onFailure = { [weak self, weak source] in
            guard let self, let source, self.armed === source else { return }
            self.disarm()
        }
        armed = source
        expiryTask?.cancel()
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: Self.expiry)
            guard !Task.isCancelled else { return }
            self?.disarm()
        }
    }

    /// Hands the microphone to capture, once. Nil when nothing is armed.
    func takeArmedSource() -> (any CaptureSource)? {
        guard let source = armed else { return nil }
        armed = nil
        expiryTask?.cancel()
        expiryTask = nil
        return source
    }

    /// Stops an unclaimed microphone and drops its audio. Safe to call at any time.
    func disarm() {
        expiryTask?.cancel()
        expiryTask = nil
        armed?.stop()
        armed = nil
    }
}
