import AVFoundation
import Foundation

/// Hold-to-talk recording: AVAudioEngine tap converted to
/// 16 kHz mono float, pseudo-realtime transcript by re-decoding
/// the whole buffer every ~0.8 s (SenseVoice is offline-only;
/// the transcript may rewrite itself as it grows).
@MainActor
final class VoiceInputController: ObservableObject {
    enum Phase: Equatable {
        case idle
        /// System mic-permission dialog is up (first use).
        /// The audio engine must not be touched in this state:
        /// an engine created before permission is granted can
        /// report a 0 Hz / 0-channel input format, and
        /// installTap with it raises an uncatchable exception
        /// (the first-use crash after tapping Allow).
        case awaitingPermission
        case recording(cancelArmed: Bool)
        case finishing
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var transcript = ""
    /// Recent peak levels (0...1) for the waveform strip.
    @Published private(set) var levels: [Float] = []
    @Published var errorMessage: String?

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }
    var cancelArmed: Bool { phase == .recording(cancelArmed: true) }

    /// Created fresh per recording, after permission is granted
    /// and the session is active, so the input format is real.
    private var engine: AVAudioEngine?
    /// Finger lifted while the permission dialog was up: on
    /// grant, return to ready instead of recording unattended.
    private var pressEndedDuringPermission = false
    private var samples: [Float] = []
    private var decodeTimer: Timer?
    private var decodeInFlight = false
    private var generation = 0

    // Settings snapshot at record start.
    private var punctuation = true
    private var removeFillers = true

    func start(punctuation: Bool, removeFillers: Bool) {
        guard phase == .idle else { return }
        self.punctuation = punctuation
        self.removeFillers = removeFillers
        errorMessage = nil
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted:
            beginRecording()
        case .denied:
            errorMessage =
                "没有麦克风权限，请在系统设置中允许 Runner15 使用麦克风"
        case .undetermined:
            phase = .awaitingPermission
            pressEndedDuringPermission = false
            session.requestRecordPermission { [weak self] granted in
                Task { @MainActor in
                    guard let self,
                          self.phase == .awaitingPermission
                    else { return }
                    self.phase = .idle
                    if !granted {
                        self.errorMessage =
                            "没有麦克风权限，请在系统设置中允许 Runner15 使用麦克风"
                    } else if !self.pressEndedDuringPermission {
                        self.beginRecording()
                    }
                    // Granted after the finger already lifted
                    // (tapping Allow ends the press): stay ready,
                    // next hold records normally.
                }
            }
        @unknown default:
            errorMessage = "麦克风权限状态未知，请重试"
        }
    }

    private func beginRecording() {
        generation += 1
        samples = []
        transcript = ""
        levels = []
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.duckOthers])
            try session.setActive(true)
        } catch {
            errorMessage = "无法启动录音：\(error.localizedDescription)"
            return
        }
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // A 0 Hz / 0-channel format (permission or route not
        // ready) makes installTap raise an NSException that
        // Swift cannot catch — refuse cleanly instead.
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target)
        else {
            self.engine = nil
            try? session.setActive(
                false, options: .notifyOthersOnDeactivation)
            errorMessage = "麦克风未就绪，请再按住一次"
            return
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) {
            [weak self] buffer, _ in
            guard let self else { return }
            let ratio = 16000 / format.sampleRate
            let capacity = AVAudioFrameCount(
                Double(buffer.frameLength) * ratio) + 1024
            guard let converted = AVAudioPCMBuffer(
                pcmFormat: target, frameCapacity: capacity)
            else { return }
            var error: NSError?
            var consumed = false
            converter.convert(to: converted, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil,
                  let channel = converted.floatChannelData?[0]
            else { return }
            let frames = Array(UnsafeBufferPointer(
                start: channel, count: Int(converted.frameLength)))
            Task { @MainActor in self.append(frames) }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            self.engine = nil
            try? session.setActive(
                false, options: .notifyOthersOnDeactivation)
            errorMessage = "无法启动录音：\(error.localizedDescription)"
            return
        }
        phase = .recording(cancelArmed: false)
        let gen = generation
        decodeTimer = Timer.scheduledTimer(
            withTimeInterval: 0.8, repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.timerDecode(gen) }
        }
    }

    private func append(_ frames: [Float]) {
        guard isRecording else { return }
        samples.append(contentsOf: frames)
        // Cap at 120 s to bound pseudo-realtime decode cost.
        if samples.count > 16000 * 120 {
            samples.removeFirst(samples.count - 16000 * 120)
        }
        let peak = frames.map { abs($0) }.max() ?? 0
        levels.append(min(1, peak * 3))
        if levels.count > 48 { levels.removeFirst(levels.count - 48) }
    }

    private func timerDecode(_ gen: Int) {
        guard gen == generation, isRecording, !decodeInFlight,
              samples.count >= 8000 else { return }
        decodeInFlight = true
        VoiceRecognizer.shared.decode(
            samples: samples, punctuation: punctuation,
            removeFillers: removeFillers
        ) { [weak self] text in
            guard let self else { return }
            self.decodeInFlight = false
            if gen == self.generation, self.isRecording, !text.isEmpty {
                self.transcript = text
            }
        }
    }

    func setCancelArmed(_ armed: Bool) {
        guard isRecording else { return }
        phase = .recording(cancelArmed: armed)
    }

    /// Release: final decode, then completion with processed
    /// text (empty if cancelled or nothing recognized).
    func finish(cancelled: Bool, completion: @escaping (String) -> Void) {
        if phase == .awaitingPermission {
            // Released while the system dialog is up; the
            // permission callback decides what happens next.
            pressEndedDuringPermission = true
            completion("")
            return
        }
        guard isRecording else { completion(""); return }
        stopEngine()
        if cancelled {
            phase = .idle
            transcript = ""
            levels = []
            completion("")
            return
        }
        phase = .finishing
        let gen = generation
        let finalSamples = samples
        VoiceRecognizer.shared.decode(
            samples: finalSamples, punctuation: punctuation,
            removeFillers: removeFillers
        ) { [weak self] text in
            guard let self, gen == self.generation else { return }
            self.phase = .idle
            self.transcript = ""
            self.levels = []
            completion(text)
        }
    }

    func abort() {
        guard phase != .idle else { return }
        generation += 1
        stopEngine()
        phase = .idle
        transcript = ""
        levels = []
    }

    private func stopEngine() {
        decodeTimer?.invalidate()
        decodeTimer = nil
        if let engine {
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }
}
