import CryptoKit
import Foundation

/// SenseVoice int8 model files, downloaded on first use (not
/// bundled: ~239 MB). Source is the sherpa-onnx packaging of
/// SenseVoiceSmall on Hugging Face; sizes and SHA-256 pinned.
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
    private static let baseURL =
        "https://huggingface.co/nocmt/SenseVoiceSmall-INT8-ONNX/resolve/main/"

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
            } catch {
                state = .failed("下载失败：\(error.localizedDescription)")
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
        if let size = try? FileManager.default
            .attributesOfItem(atPath: dest.path)[.size] as? Int64,
           size == file.bytes,
           try sha256(of: dest) == file.sha256 {
            state = .downloading(
                progress: Double(alreadyDone + file.bytes)
                    / Double(Self.totalBytes))
            return
        }
        guard let url = URL(string: Self.baseURL + file.name) else {
            throw URLError(.badURL)
        }
        let (tempURL, response) = try await downloadWithProgress(
            url: url, expected: file.bytes, alreadyDone: alreadyDone)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        let size = (try? FileManager.default
            .attributesOfItem(atPath: tempURL.path)[.size] as? Int64) ?? nil
        guard size == file.bytes, try sha256(of: tempURL) == file.sha256
        else {
            try? FileManager.default.removeItem(at: tempURL)
            throw URLError(.cannotDecodeContentData)
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
    }

    private func downloadWithProgress(
        url: URL, expected: Int64, alreadyDone: Int64
    ) async throws -> (URL, URLResponse) {
        // Delegate-based download: the async URLSession API does
        // not report progress, and the temp file must be moved
        // inside didFinishDownloadingTo before it is deleted.
        try await withCheckedThrowingContinuation { continuation in
            let delegate = DownloadDelegate(
                onProgress: { [weak self] written in
                    Task { @MainActor in
                        guard let self, case .downloading = self.state
                        else { return }
                        self.state = .downloading(
                            progress: Double(alreadyDone + written)
                                / Double(Self.totalBytes))
                    }
                },
                onFinish: { result in
                    continuation.resume(with: result)
                })
            let session = URLSession(configuration: .default,
                                     delegate: delegate,
                                     delegateQueue: nil)
            delegate.session = session
            session.downloadTask(with: url).resume()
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

    private final class DownloadDelegate: NSObject,
        URLSessionDownloadDelegate {
        var session: URLSession?
        private let onProgress: (Int64) -> Void
        private let onFinish: (Result<(URL, URLResponse), Error>) -> Void
        private var finished = false
        init(onProgress: @escaping (Int64) -> Void,
             onFinish: @escaping (Result<(URL, URLResponse), Error>) -> Void) {
            self.onProgress = onProgress
            self.onFinish = onFinish
        }
        func urlSession(_ session: URLSession,
                        downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            onProgress(totalBytesWritten)
        }
        func urlSession(_ session: URLSession,
                        downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            // Move out of the temp location synchronously; the
            // system deletes it when this callback returns.
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
            do {
                try FileManager.default.moveItem(at: location, to: dest)
                finish(.success((dest,
                                  downloadTask.response
                                      ?? URLResponse())))
            } catch {
                finish(.failure(error))
            }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            if let error { finish(.failure(error)) }
        }
        private func finish(_ result: Result<(URL, URLResponse), Error>) {
            guard !finished else { return }
            finished = true
            session?.finishTasksAndInvalidate()
            onFinish(result)
        }
    }
}
