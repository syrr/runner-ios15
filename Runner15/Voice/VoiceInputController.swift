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

    private let engine = AVAudioEngine()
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
        AVAudioSession.sharedInstance().requestRecordPermission {
            [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                if granted {
                    self.beginRecording()
                } else {
                    self.errorMessage =
                        "没有麦克风权限，请在系统设置中允许 Runner15 使用麦克风"
                }
            }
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
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16000,
            channels: 1, interleaved: false),
            let converter = AVAudioConverter(from: format, to: target)
        else {
            errorMessage = "无法初始化音频转换"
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
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }
}
