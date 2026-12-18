import CryptoKit
import Foundation

/// SenseVoice int8 model files, downloaded on first use (not
/// bundled: ~239 MB). Sizes and SHA-256 pinned. Sources are
/// tried in order with automatic fallback (boss's network times
/// out on Hugging Face direct): ghfast.top mirror of our GitHub
/// Release asset, GitHub direct, hf-mirror.com, Hugging Face.
/// Downloads resume from a .part file via HTTP Range, so a
/// failed source or retry continues where it left off.
@MainActor
final class VoiceModelStore: ObservableObject {
    static let shared = VoiceModelStore()

    enum State: Equatable {
        case missing
        case downloading(progress: Double)
        case ready
        case failed(String)
    }

    @Published private(set) var state: State = .missing
    /// Human-readable download detail (source / retry), for UI.
    @Published private(set) var statusText: String = ""

    private struct ModelFile {
        let name: String
        let bytes: Int64
        let sha256: String
    }

    private static let files = [
        ModelFile(name: "model.int8.onnx", bytes: 239_233_841,
                  sha256: "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51"),
        ModelFile(name: "tokens.txt", bytes: 315_894,
                  sha256: "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc"),
    ]
    private struct Source {
        let label: String
        let base: String
    }
    private static let sources = [
        Source(label: "ghfast 镜像",
               base: "https://ghfast.top/https://github.com/syrr/"
                   + "runner-ios15/releases/download/"
                   + "voice-model-sensevoice-int8/"),
        Source(label: "GitHub",
               base: "https://github.com/syrr/runner-ios15/releases/"
                   + "download/voice-model-sensevoice-int8/"),
        Source(label: "hf-mirror",
               base: "https://hf-mirror.com/nocmt/"
                   + "SenseVoiceSmall-INT8-ONNX/resolve/main/"),
        Source(label: "Hugging Face",
               base: "https://huggingface.co/nocmt/"
                   + "SenseVoiceSmall-INT8-ONNX/resolve/main/"),
    ]

    static var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    nonisolated var directory: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("SenseVoice", isDirectory: true)
    }

    nonisolated var modelPath: String {
        directory.appendingPathComponent("model.int8.onnx").path
    }
    nonisolated var tokensPath: String {
        directory.appendingPathComponent("tokens.txt").path
    }

    private var downloadTask: Task<Void, Never>?

    private init() { refreshState() }

    func refreshState() {
        if case .downloading = state { return }
        let ok = Self.files.allSatisfy { file in
            let path = directory.appendingPathComponent(file.name).path
            let size = (try? FileManager.default
                .attributesOfItem(atPath: path)[.size] as? Int64) ?? nil
            return size == file.bytes
        }
        state = ok ? .ready : .missing
    }

    var isReady: Bool { state == .ready }

    func download() {
        guard downloadTask == nil else { return }
        state = .downloading(progress: 0)
        downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true)
                var done: Int64 = 0
                for file in Self.files {
                    try await downloadFile(file, alreadyDone: done)
                    done += file.bytes
                }
                state = .ready
            } catch is CancellationError {
                state = .missing
                statusText = ""
            } catch {
                state = .failed(
                    "下载失败：\(error.localizedDescription)"
                    + "。已下载部分保留，点重新下载可断点续传。")
                statusText = ""
            }
            downloadTask = nil
        }
    }

    func delete() {
        downloadTask?.cancel()
        downloadTask = nil
        try? FileManager.default.removeItem(at: directory)
        VoiceRecognizer.shared.unload()
        state = .missing
    }

    private func downloadFile(_ file: ModelFile,
                              alreadyDone: Int64) async throws {
        let dest = directory.appendingPathComponent(file.name)
        if fileSize(dest) == file.bytes,
           try sha256(of: dest) == file.sha256 {
            reportProgress(alreadyDone + file.bytes)
            return
        }
        let part = directory.appendingPathComponent(file.name + ".part")
        if let size = fileSize(part), size > file.bytes {
            try? FileManager.default.removeItem(at: part)
        }
        var lastError: Error = URLError(.unknown)
        // Two rounds over all sources, backoff between attempts;
        // the .part file makes every retry a resume.
        for round in 0..<2 {
            for source in Self.sources {
                if Task.isCancelled { throw CancellationError() }
                guard let url = URL(string: source.base + file.name)
                else { continue }
                statusText = "正在从\(source.label)下载"
                    + (round > 0 ? "（重试）" : "") + "…"
                do {
                    try await downloadResuming(
                        url: url, part: part, file: file,
                        alreadyDone: alreadyDone)
                    guard fileSize(part) == file.bytes,
                          try sha256(of: part) == file.sha256 else {
                        // Corrupt: discard and try next source.
                        try? FileManager.default.removeItem(at: part)
                        throw URLError(.cannotDecodeContentData)
                    }
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: part, to: dest)
                    reportProgress(alreadyDone + file.bytes)
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                    try? await Task.sleep(
                        nanoseconds: UInt64(round + 1) * 2_000_000_000)
                }
            }
        }
        throw lastError
    }

    private func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default
            .attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil
    }

    private func reportProgress(_ done: Int64) {
        guard case .downloading = state else { return }
        state = .downloading(
            progress: min(1, Double(done) / Double(Self.totalBytes)))
    }

    /// Streams url into part, resuming from its current size via
    /// Range. A 200 (range ignored) restarts the file; 206
    /// appends. Stall timeout 45s, overall cap 1h.
    private func downloadResuming(
        url: URL, part: URL, file: ModelFile, alreadyDone: Int64
    ) async throws {
        let existing = fileSize(part) ?? 0
        if existing == file.bytes { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        if existing > 0 {
            request.setValue("bytes=\(existing)-",
                             forHTTPHeaderField: "Range")
        }
        try await withCheckedThrowingContinuation { continuation in
            let delegate = StreamDelegate(
                part: part, existing: existing, expected: file.bytes,
                onProgress: { [weak self] written in
                    Task { @MainActor in
                        self?.reportProgress(alreadyDone + written)
                    }
                },
                onFinish: { continuation.resume(with: $0) })
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 45
            config.timeoutIntervalForResource = 3600
            config.waitsForConnectivity = true
            let session = URLSession(configuration: config,
                                     delegate: delegate,
                                     delegateQueue: nil)
            delegate.session = session
            session.dataTask(with: request).resume()
        }
    }

    private func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20),
              !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private final class StreamDelegate: NSObject,
        URLSessionDataDelegate {
        var session: URLSession?
        private let part: URL
        private let existing: Int64
        private let expected: Int64
        private let onProgress: (Int64) -> Void
        private let onFinish: (Result<Void, Error>) -> Void
        private var handle: FileHandle?
        private var written: Int64
        private var finished = false

        init(part: URL, existing: Int64, expected: Int64,
             onProgress: @escaping (Int64) -> Void,
             onFinish: @escaping (Result<Void, Error>) -> Void) {
            self.part = part
            self.existing = existing
            self.expected = expected
            self.written = existing
            self.onProgress = onProgress
            self.onFinish = onFinish
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping
                            (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(.failure(URLError(.badServerResponse)))
                return
            }
            switch http.statusCode {
            case 206: // range honored: append
                break
            case 200: // range ignored: restart
                written = 0
                try? FileManager.default.removeItem(at: part)
            case 416 where existing == expected:
                completionHandler(.cancel)
                finish(.success(()))
                return
            default:
                completionHandler(.cancel)
                finish(.failure(URLError(.badServerResponse)))
                return
            }
            if !FileManager.default.fileExists(atPath: part.path) {
                FileManager.default.createFile(atPath: part.path,
                                               contents: nil)
            }
            handle = try? FileHandle(forWritingTo: part)
            if written > 0 {
                _ = try? handle?.seekToEnd()
            }
            guard handle != nil else {
                completionHandler(.cancel)
                finish(.failure(URLError(.cannotCreateFile)))
                return
            }
            onProgress(written)
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            do {
                try handle?.write(contentsOf: data)
                written += Int64(data.count)
                onProgress(written)
            } catch {
                dataTask.cancel()
                finish(.failure(error))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            if let error {
                // .part stays on disk for resume.
                finish(.failure(error))
            } else if written >= expected {
                finish(.success(()))
            } else {
                finish(.failure(URLError(.networkConnectionLost)))
            }
        }

        private func finish(_ result: Result<Void, Error>) {
            guard !finished else { return }
            finished = true
            try? handle?.close()
            handle = nil
            session?.finishTasksAndInvalidate()
            onFinish(result)
        }
    }
}
