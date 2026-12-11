import AppKit
import Observation
import SwiftUI

/// Presents controls without taking focus from the field captured at the start of dictation.
/// Updates are supplied by the existing capture observer; this panel owns no timer or inference.
@MainActor
final class DictationHUDController {
    private let coordinator: DictationCoordinator
    private let presentation = DictationHUDPresentation()
    private let levelMeter: InputLevelMeter
    private(set) var panel: DictationHUDPanel?
    private var meterTask: Task<Void, Never>?
    private var originalOrigin: NSPoint?
    private(set) var processingPanel: DictationHUDPanel?
    private var processingID: UUID?
    private var revealProcessing: Task<Void, Never>?
    private static let cueSize = NSSize(width: 44, height: 44)
    var isPreviewVisible: Bool { panel?.occlusionState.contains(.visible) == true && panel?.isVisible == true }

    init(coordinator: DictationCoordinator,
         levelMeter: InputLevelMeter = .shared) {
        self.coordinator = coordinator
        self.levelMeter = levelMeter
    }

    func update(preview: String) {
        guard coordinator.state != .idle else { hide(); return }
        hideProcessing()
        presentation.preview = String(preview.suffix(500))
        updateMeter()
        let panel = panel ?? makePanel()
        guard !panel.isVisible else { return }
        position(panel)
        originalOrigin = panel.frame.origin
        panel.orderFrontRegardless()
    }

    func showProcessing(_ id: UUID) {
        guard processingID != id else { return }
        let recordingFrame = panel?.isVisible == true ? panel?.frame : nil
        let pointerAtRequest = NSEvent.mouseLocation
        hide()
        processingID = id
        // A fast operation ends before the cue appears. The microphone meter stays off while computing.
        revealProcessing = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            guard let self, self.processingID == id, self.coordinator.processingCueID == id else { return }
            let panel = self.makeFloatingPanel(identifier: "dictation.processing",
                title: String(localized: "Processing dictation"), size: Self.cueSize)
            panel.ignoresMouseEvents = true
            let host = NSHostingView(rootView: DictationProcessingCue(coordinator: self.coordinator))
            host.sizingOptions = []
            panel.contentView = host
            self.position(panel, preferredSize: Self.cueSize, relativeTo: recordingFrame, pointer: pointerAtRequest)
            self.processingPanel = panel
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        stopMeter()
        if let panel, panel.isVisible {
            if let originalOrigin, panel.frame.origin != originalOrigin {
                coordinator.preferences.bubbleCenter = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
            }
            originalOrigin = nil
            panel.orderOut(nil)
        }
        hideProcessing()
    }

    private func hideProcessing() {
        revealProcessing?.cancel()
        revealProcessing = nil
        processingID = nil
        processingPanel?.orderOut(nil)
        processingPanel = nil
    }

    /// The level loop runs only while the microphone is open and the panel is up: about 30 updates a second,
    /// each one a lock read and a little arithmetic. The meter and glow share this one smoothed sample.
    private func updateMeter() {
        guard coordinator.state == .recording else { stopMeter(); return }
        guard meterTask == nil else { return }
        let presentation = presentation
        let meter = levelMeter
        meterTask = Task { @MainActor in
            var smoother = LevelSmoother()
            var wave = SpeechWave()
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                let now = ContinuousClock.now
                let components = previous.duration(to: now).components
                let elapsed = Double(components.seconds) + Double(components.attoseconds) / 1e18
                previous = now
                let level = Double(smoother.step(target: meter.read().meterTarget, elapsed: elapsed))
                if abs(level - presentation.level) > 0.002 || (level == 0 && presentation.level != 0) {
                    presentation.level = level
                }
                wave.update(level: level, elapsed: elapsed)
                if presentation.wave != wave { presentation.wave = wave }
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private func stopMeter() {
        meterTask?.cancel()
        meterTask = nil
        if presentation.level != 0 { presentation.level = 0 }
        if presentation.wave.strength != 0 { presentation.wave = SpeechWave() }
    }

    /// Dismiss keeps the panel hidden for this take; the next Start shows it again.
    private func dismiss() {
        coordinator.dismissRecordingHUD()
        hide()
    }

    private func makePanel() -> DictationHUDPanel {
        let panel = makeFloatingPanel(identifier: "dictation.hud", title: String(localized: "Dictation"),
                                      size: DictationBubbleLayout.panelSize)
        panel.isMovableByWindowBackground = true
        let host = DictationHUDHostingView(rootView: DictationHUDView(
            coordinator: coordinator, presentation: presentation,
            dismiss: { [weak self] in self?.dismiss() }))
        // The panel owns its size. Hosting-view constraints must not resize it mid-layout.
        host.sizingOptions = []
        panel.contentView = host
        self.panel = panel
        return panel
    }

    private func makeFloatingPanel(identifier: String, title: String, size: NSSize) -> DictationHUDPanel {
        let panel = DictationHUDPanel(contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier(identifier)
        panel.title = title
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        return panel
    }

    private func position(_ panel: NSPanel, preferredSize: NSSize = DictationBubbleLayout.panelSize,
                          relativeTo recordingFrame: NSRect? = nil, pointer: NSPoint = NSEvent.mouseLocation) {
        let screens = NSScreen.screens
        let center = recordingFrame.map { NSPoint(x: $0.midX, y: $0.midY) } ?? coordinator.preferences.bubbleCenter
        let previousScreen = center.flatMap { point in screens.first { $0.frame.contains(point) } }
        guard let screen = previousScreen ?? screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else { return }
        let frame = DictationBubbleLayout.frame(size: preferredSize, visible: screen.visibleFrame,
            center: previousScreen == nil ? nil : center, isCue: preferredSize == Self.cueSize)
        panel.setFrame(frame, display: false)
    }
}

@MainActor
final class DictationHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class DictationHUDHostingView: NSHostingView<DictationHUDView> {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor @Observable
private final class DictationHUDPresentation {
    var preview = ""
    /// Only the meter and the light effect observe audio ticks.
    var level: Double = 0
    var wave = SpeechWave()
}

/// The wave stays inside the glass. Its intensity never changes the panel's bounds.
enum DictationBubbleLayout {
    static let inset: CGFloat = 5
    static let panelSize = NSSize(width: 470 + 2 * inset, height: 108 + 2 * inset)
    static let shape = RoundedRectangle(cornerRadius: 25, style: .continuous)

    static func frame(size: NSSize, visible: NSRect, center: NSPoint?, isCue: Bool) -> NSRect {
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        let defaultY = visible.minY + min(72, max(24, visible.height * 0.08)) - (isCue ? 4 : inset)
        let x = (center?.x ?? visible.midX) - width / 2
        let y = center.map { $0.y - height / 2 } ?? defaultY
        return NSRect(x: min(max(x, visible.minX), visible.maxX - width),
                      y: min(max(y, visible.minY), visible.maxY - height),
                      width: width, height: height)
    }
}

/// Timing comes from the existing meter, so the first syllable starts the wave and silence stops it.
nonisolated struct SpeechWave: Equatable {
    private(set) var phase: Double = 0
    private(set) var strength: Double = 0

    mutating func update(level: Double, elapsed: Double) {
        let signal = level.isFinite ? min(1, max(0, (level - 0.06) / 0.9)) : 0
        guard signal > 0 else { self = Self(); return }
        strength = signal.squareRoot()
        guard elapsed.isFinite, elapsed > 0 else { return }
        phase = (phase + min(elapsed, 0.1) * (0.46 + 0.44 * signal)).truncatingRemainder(dividingBy: 1)
    }
}

private struct DictationSpeechWave: View {
    let presentation: DictationHUDPresentation
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceHighlightingEffects) private var reduceHighlights
    @Environment(\.accessibilityDimFlashingLights) private var dimFlashes

    var body: some View {
        if !reduceHighlights && !dimFlashes && presentation.wave.strength > 0 {
            let wave = presentation.wave
            // Refract the light behind the words. Text and buttons never enter the shader's raster layer.
            Rectangle()
                .fill(.white)
                .colorEffect(ShaderLibrary.dictationWave(
                    .boundingRect,
                    .float(reduceMotion ? 0 : Float(wave.phase)),
                    .float(Float(wave.strength) * (reduceMotion ? 0.38 : 1)),
                    .float(reduceMotion ? 0 : 1),
                    .float(colorScheme == .dark ? 1 : 0)))
                .clipShape(DictationBubbleLayout.shape)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct DictationHUDView: View {
    let coordinator: DictationCoordinator
    let presentation: DictationHUDPresentation
    let dismiss: @MainActor @Sendable () -> Void

    var body: some View {
        DictationBubble(
            state: coordinator.state,
            presentation: presentation,
            message: coordinator.message,
            destination: coordinator.recordingDestination,
            isTransitioning: coordinator.isTransitioning,
            pauseResume: { coordinator.pauseResume() },
            finish: { coordinator.finish() },
            cancel: { coordinator.cancel() },
            dismiss: { dismiss() }
        )
    }
}

private struct DictationBubble: View {
    let state: DictationFlowState
    let presentation: DictationHUDPresentation
    let message: String
    let destination: LocalizedStringResource?
    let isTransitioning: Bool
    let pauseResume: @MainActor @Sendable () -> Void
    let finish: @MainActor @Sendable () -> Void
    let cancel: @MainActor @Sendable () -> Void
    let dismiss: @MainActor @Sendable () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                if state == .failed {
                    Text(verbatim: message)
                        .font(.body)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                } else if presentation.preview.isEmpty {
                    // With no words yet, the microphone state occupies the reading area.
                    Text(status)
                        .font(.title2.weight(.medium))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                } else {
                    DictationHUDTranscript(text: presentation.preview)
                }
            }
            .contentShape(.rect)
            .gesture(WindowDragGesture())
            .allowsWindowActivationEvents()

            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    if state == .recording {
                        DictationHUDLevelMeter(presentation: presentation)
                    } else {
                        Image(systemName: state == .paused ? "pause.circle" : "mic.slash")
                            .accessibilityHidden(true)
                    }
                    if !presentation.preview.isEmpty && state != .failed {
                        Text(destination ?? status)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(.rect)
                .gesture(WindowDragGesture())
                .allowsWindowActivationEvents()
                DictationHUDControls(state: state, pauseResume: { pauseResume() }, finish: { finish() },
                                     cancel: { cancel() }, dismiss: { dismiss() })
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isTransitioning)
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if state == .recording {
                DictationSpeechWave(presentation: presentation)
            }
        }
        .glassEffect(.regular, in: DictationBubbleLayout.shape)
        .padding(DictationBubbleLayout.inset)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dictation.hud")
    }

    private var status: LocalizedStringResource {
        switch state {
        case .paused: "Paused"
        case .failed: "Dictation stopped"
        case .starting: "Starting…"
        case .recording: "Listening"
        case .idle, .processing, .ready: "Dictation"
        }
    }
}

private struct DictationHUDControls: View {
    let state: DictationFlowState
    let pauseResume: @MainActor @Sendable () -> Void
    let finish: @MainActor @Sendable () -> Void
    let cancel: @MainActor @Sendable () -> Void
    let dismiss: @MainActor @Sendable () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if state == .recording || state == .paused {
                Button(action: cancel) {
                    Label("Cancel recording", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(.rect)
                }
                .help("Cancel recording")
                .accessibilityIdentifier("dictation.hud.cancel")

                Button(action: pauseResume) {
                    Label(state == .paused ? "Resume recording" : "Pause recording",
                          systemImage: state == .paused ? "play.fill" : "pause.fill")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(.rect)
                }
                .help(state == .paused ? "Resume recording" : "Pause recording")
                .accessibilityIdentifier("dictation.hud.pause")

                Button("Finish", action: finish)
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("dictation.hud.finish")
            } else {
                Button(action: dismiss) {
                    Label("Dismiss", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(.rect)
                }
                .help("Dismiss")
            }
        }
        .buttonStyle(.borderless)
    }
}

private struct DictationProcessingCue: View {
    let coordinator: DictationCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                Image(systemName: "hourglass")
            } else {
                ProgressView().progressViewStyle(.circular).controlSize(.small)
            }
        }
        .frame(width: 36, height: 36)
        .glassEffect(.regular, in: .circle)
        .padding(4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityIdentifier("dictation.processing")
    }

    private var label: LocalizedStringResource {
        if coordinator.state == .starting { return "Preparing dictation" }
        return switch coordinator.processingPhase {
        case .transcribing: "Transcribing dictation"
        case .cleaning: "Cleaning up dictation"
        case .inserting: "Inserting dictation"
        }
    }
}

private struct DictationHUDTranscript: View {
    let text: String

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: text)
                        .font(.title3)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("dictation.hud.preview")
                    Color.clear.frame(height: 1).id("latestWord")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.topLeading, for: .alignment)
            .onChange(of: text) {
                reader.scrollTo("latestWord", anchor: .bottom)
            }
        }
    }
}

/// Each lit segment is another fifth of the measured input range. The text label also conveys recording state.
private struct DictationHUDLevelMeter: View {
    let presentation: DictationHUDPresentation
    @ScaledMetric(relativeTo: .body) private var unit: CGFloat = 3

    var body: some View {
        let level = min(1, max(0, presentation.level))
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<5) { segment in
                let hasSignal = level > Double(segment) / 5
                let signalColor = level > 0.92 ? Color.orange : Color.red
                Capsule()
                    .fill(hasSignal ? signalColor : .secondary)
                    .frame(width: unit, height: hasSignal ? unit * CGFloat(segment + 2) : unit)
            }
        }
        .frame(height: unit * 6, alignment: .bottom)
        .accessibilityElement()
        .accessibilityLabel("Microphone level")
        .accessibilityValue(Text(AudioLevelScale.description(level: level)))
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("dictation.hud.level")
    }
}

#if DEBUG
private struct DictationHUDDesignPreview: View {
    let level: Double
    var state: DictationFlowState = .recording

    var body: some View {
        let presentation = DictationHUDPresentation()
        presentation.preview = "Please send Anna the revised wording before Friday. She wants to keep the first paragraph and move the example up."
        presentation.level = level
        for _ in 0..<18 { presentation.wave.update(level: level, elapsed: 0.033) }
        return DictationBubble(state: state, presentation: presentation, message: "",
                               destination: state == .recording ? "Dictating to Codex" : nil, isTransitioning: false,
                               pauseResume: {}, finish: {}, cancel: {}, dismiss: {})
            .frame(width: DictationBubbleLayout.panelSize.width, height: DictationBubbleLayout.panelSize.height)
            .allowsHitTesting(false)
    }
}

#Preview("Dictation · Quiet to loud") {
    VStack(spacing: 0) {
        DictationHUDDesignPreview(level: 0)
        DictationHUDDesignPreview(level: 0.48)
        DictationHUDDesignPreview(level: 0.92)
    }
    .padding(12)
    .background(Color(nsColor: .windowBackgroundColor))
    .preferredColorScheme(.dark)
}

#Preview("Dictation · Light") {
    DictationHUDDesignPreview(level: 0.72)
        .padding(12)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.light)
}

#Preview("Dictation · Paused") {
    DictationHUDDesignPreview(level: 0.92, state: .paused)
        .padding(12)
}
#endif
