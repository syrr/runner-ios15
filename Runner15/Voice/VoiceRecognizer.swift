import Foundation
import SherpaOnnx

/// SenseVoice offline recognizer (sherpa-onnx). Non-streaming:
/// pseudo-realtime is done by re-decoding the whole buffer on a
/// timer while recording. All decode work is serialized on one
/// queue so timer decodes never overlap the final decode.
final class VoiceRecognizer {
    static let shared = VoiceRecognizer()

    private let queue = DispatchQueue(label: "runner15.voice.recognizer")
    private var recognizer: SherpaOnnxOfflineRecognizer?

    private init() {}

    func unload() {
        queue.async { self.recognizer = nil }
    }

    /// Decode 16 kHz mono samples; completion on main queue with
    /// processed text (punctuation / filler settings applied).
    func decode(samples: [Float],
                punctuation: Bool,
                removeFillers: Bool,
                completion: @escaping (String) -> Void) {
        queue.async {
            let text = self.decodeSync(samples: samples)
            let processed = Self.process(text,
                                         punctuation: punctuation,
                                         removeFillers: removeFillers)
            DispatchQueue.main.async { completion(processed) }
        }
    }

    private func decodeSync(samples: [Float]) -> String {
        guard samples.count >= 1600 else { return "" }  // < 0.1 s
        if recognizer == nil {
            let store = VoiceModelStore.shared
            // ITN on: punctuation + number formatting. Turning
            // punctuation off is a post-process strip, so toggling
            // the setting does not reload the 239 MB model.
            let senseVoice = sherpaOnnxOfflineSenseVoiceModelConfig(
                model: store.modelPath,
                language: "auto",
                useInverseTextNormalization: true)
            let modelConfig = sherpaOnnxOfflineModelConfig(
                tokens: store.tokensPath,
                numThreads: 2,
                debug: 0,
                senseVoice: senseVoice)
            var config = sherpaOnnxOfflineRecognizerConfig(
                featConfig: sherpaOnnxFeatureConfig(
                    sampleRate: 16000, featureDim: 80),
                modelConfig: modelConfig)
            recognizer = SherpaOnnxOfflineRecognizer(config: &config)
        }
        guard let recognizer else { return "" }
        let result = recognizer.decode(samples: samples, sampleRate: 16000)
        return result.text
    }

    static func process(_ raw: String, punctuation: Bool,
                        removeFillers: Bool) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if removeFillers {
            // Standalone filler tokens only, so real words that
            // contain these characters are untouched.
            let fillers = ["嗯", "啊", "呃", "额", "那个", "就是说",
                           "然后呢", "对吧"]
            for filler in fillers {
                text = text.replacingOccurrences(
                    of: "(^|[，。！？；、,.!?;\\s])\(filler)(?=[，。！？；、,.!?;\\s]|$)",
                    with: "$1",
                    options: .regularExpression)
            }
            text = text.replacingOccurrences(
                of: "([，。！？；、])\\1+", with: "$1",
                options: .regularExpression)
            text = text.trimmingCharacters(
                in: CharacterSet(charactersIn: "，。！？；、,.!?; "))
        }
        if !punctuation {
            text = text.filter {
                !"，。！？；：、,.!?;:".contains($0)
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
