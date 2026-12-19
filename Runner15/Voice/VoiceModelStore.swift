import CryptoKit
import Foundation
import RunnerCore

/// SenseVoice int8 model files, downloaded on first use (not
/// bundled: ~239 MB). Sizes and SHA-256 pinned.
///
/// Source selection: all sources are probed concurrently with a
/// 1-byte Range request and tried fastest-first (ghfast mirror
/// of our GitHub Release, GitHub direct, hf-mirror, Hugging
/// Face). Every attempt has a hard app-side watchdog
/// (ModelDownloadPolicy): no bytes within 20 s, or a 20 s
/// silence mid-stream, aborts the attempt and rotates to the
/// next source. This replaces reliance on URLSession timeouts,
/// which failed in the field (1.0.1 sat at "ghfast 0%" for
/// 10 minutes: `waitsForConnectivity` can park a task before
/// the request timer starts, and nothing else enforced a
/// deadline). Downloads resume from a .part file via Range.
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
    /// "正在从 ghfast 镜像下载 · 12.3 MB / 239.5 MB · 已用 0:23"
    @Published private(set) var statusText: String = ""
    @Published private(set) var downloadedBytes: Int64 = 0
    @Published private(set) var currentSource: String = ""
    @Published private(set) var elapsedSeconds: TimeInterval = 0

    static var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    var totalBytesText: String {
        ModelDownloadPolicy.formatBytes(Self.totalBytes)
    }
    var downloadedBytesText: String {
        ModelDownloadPolicy.formatBytes(downloadedBytes)
    }
    var elapsedText: String {
        ModelDownloadPolicy.formatElapsed(elapsedSeconds)
    }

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
    private var tickerTask: Task<Void, Never>?
    private var generation = 0
    private var phaseText = ""
    private var activeTransfer: Transfer?
    private var activeProbes: [Probe] = []

    private init() { refreshState() }

    func refreshState() {
        if case .downloading = state { return }
        let ok = Self.files.allSatisfy { file in
            fileSize(directory.appendingPathComponent(file.name))
                == file.bytes
        }
        state = ok ? .ready : .missing
    }

    var isReady: Bool { state == .ready }
    var isDownloading: Bool {
        if case .downloading = state { return true }
        return false
    }

    func download() {
        guard downloadTask == nil else { return }
        generation += 1
        let gen = generation
        downloadedBytes = existingBytes()
        elapsedSeconds = 0
        currentSource = ""
        phaseText = "正在测速选择下载源"
        state = .downloading(
            progress: Double(downloadedBytes) / Double(Self.totalBytes))
        updateStatusText()
        let startedAt = Date()
        tickerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.generation == gen,
                      self.isDownloading else { return }
                self.elapsedSeconds = Date().timeIntervalSince(startedAt)
                self.updateStatusText()
            }
        }
        downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true)
                let ordered = try await probeSources()
                var done: Int64 = 0
                for file in Self.files {
                    try await downloadFile(
                        file, alreadyDone: done, sources: ordered,
                        generation: gen)
                    done += file.bytes
                }
                guard generation == gen else { return }
                downloadedBytes = Self.totalBytes
                state = .ready
                statusText = ""
            } catch is CancellationError {
                guard generation == gen else { return }
                state = .missing
                statusText = ""
            } catch {
                guard generation == gen else { return }
                state = .failed(
                    "下载失败：\(error.localizedDescription)"
                    + "。已下载部分保留，点重新下载可断点续传。")
                statusText = ""
            }
            if generation == gen {
                downloadTask = nil
                tickerTask?.cancel()
                tickerTask = nil
                activeTransfer = nil
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        activeTransfer?.cancel()
        activeProbes.forEach { $0.cancel() }
    }

    func delete() {
        cancelDownload()
        generation += 1
        downloadTask = nil
        tickerTask?.cancel()
        tickerTask = nil
        try? FileManager.default.removeItem(at: directory)
        VoiceRecognizer.shared.unload()
        downloadedBytes = 0
        statusText = ""
        state = .missing
    }

    // MARK: Probing

    /// Concurrent 1-byte Range probes; returns sources fastest
    /// first, failures last in canonical order.
    private func probeSources() async throws -> [Source] {
        let probeFile = Self.files[0].name
        let results = await withTaskGroup(
            of: ModelDownloadPolicy.ProbeResult.self
        ) { group in
            for (index, source) in Self.sources.enumerated() {
                group.addTask { [weak self] in
                    guard let self,
                          let url = URL(string: source.base + probeFile)
                    else {
                        return .init(index: index, duration: nil)
                    }
                    let duration = await self.probe(url: url)
                    return .init(index: index, duration: duration)
                }
            }
            var collected: [ModelDownloadPolicy.ProbeResult] = []
            for await result in group { collected.append(result) }
            return collected
        }
        activeProbes = []
        if Task.isCancelled { throw CancellationError() }
        return ModelDownloadPolicy.orderedSourceIndices(probes: results)
            .map { Self.sources[$0] }
    }

    private func probe(url: URL) async -> TimeInterval? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let probe = Probe(url: url) {
                    continuation.resume(returning: $0)
                }
                activeProbes.append(probe)
                probe.start()
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.activeProbes.forEach { $0.cancel() }
            }
        }
    }

    // MARK: Download

    private func downloadFile(_ file: ModelFile, alreadyDone: Int64,
                              sources: [Source],
                              generation gen: Int) async throws {
        let dest = directory.appendingPathComponent(file.name)
        if fileSize(dest) == file.bytes,
           await Self.sha256(of: dest) == file.sha256 {
            reportProgress(alreadyDone + file.bytes, generation: gen)
            return
        }
        let part = directory.appendingPathComponent(file.name + ".part")
        if let size = fileSize(part), size > file.bytes {
            try? FileManager.default.removeItem(at: part)
        }
        var lastError: Error = URLError(.unknown)
        for round in 0..<2 {
            for source in sources {
                if Task.isCancelled { throw CancellationError() }
                guard let url = URL(string: source.base + file.name)
                else { continue }
                currentSource = source.label
                phaseText = "正在从\(source.label)下载"
                    + (round > 0 ? "（重试）" : "")
                updateStatusText()
                do {
                    try await downloadResuming(
                        url: url, part: part, file: file,
                        alreadyDone: alreadyDone, source: source,
                        generation: gen)
                    guard fileSize(part) == file.bytes,
                          await Self.sha256(of: part) == file.sha256 else {
                        try? FileManager.default.removeItem(at: part)
                        throw DownloadError.corrupt(source: source.label)
                    }
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: part, to: dest)
                    reportProgress(alreadyDone + file.bytes,
                                   generation: gen)
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                    phaseText = "\(source.label)失败，切换下载源"
                    updateStatusText()
                    try await Task.sleep(
                        nanoseconds: UInt64(round + 1) * 2_000_000_000)
                }
            }
        }
        throw lastError
    }

    private func downloadResuming(
        url: URL, part: URL, file: ModelFile, alreadyDone: Int64,
        source: Source, generation gen: Int
    ) async throws {
        let existing = fileSize(part) ?? 0
        if existing == file.bytes { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = ModelDownloadPolicy.firstByteDeadline
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if existing > 0 {
            request.setValue("bytes=\(existing)-",
                             forHTTPHeaderField: "Range")
        }
        let transfer = Transfer(
            part: part, existing: existing, expected: file.bytes,
            sourceLabel: source.label,
            onProgress: { [weak self] written in
                Task { @MainActor in
                    self?.reportProgress(alreadyDone + written,
                                         generation: gen)
                }
            })
        activeTransfer = transfer
        defer { if activeTransfer === transfer { activeTransfer = nil } }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(request: request) {
                    continuation.resume(with: $0)
                }
            }
        } onCancel: {
            transfer.cancel()
        }
    }

    // MARK: Helpers

    private func existingBytes() -> Int64 {
        Self.files.reduce(0) { sum, file in
            let dest = directory.appendingPathComponent(file.name)
            if fileSize(dest) == file.bytes { return sum + file.bytes }
            let part = directory
                .appendingPathComponent(file.name + ".part")
            return sum + min(fileSize(part) ?? 0, file.bytes)
        }
    }

    private func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default
            .attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil
    }

    private func reportProgress(_ done: Int64, generation gen: Int) {
        guard generation == gen, isDownloading else { return }
        downloadedBytes = min(done, Self.totalBytes)
        state = .downloading(
            progress: Double(downloadedBytes) / Double(Self.totalBytes))
        updateStatusText()
    }

    private func updateStatusText() {
        guard isDownloading else { return }
        statusText = "\(phaseText) · \(downloadedBytesText) / "
            + "\(totalBytesText) · 已用 \(elapsedText)"
    }

    nonisolated private static func sha256(of url: URL) async -> String? {
        await Task.detached(priority: .utility) {
            guard let handle = try? FileHandle(forReadingFrom: url)
            else { return nil }
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try? handle.read(upToCount: 1 << 20),
                  !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return hasher.finalize()
                .map { String(format: "%02x", $0) }.joined()
        }.value
    }

    enum DownloadError: LocalizedError {
        case noFirstByte(source: String)
        case stalled(source: String)
        case badResponse(source: String, status: Int)
        case corrupt(source: String)

        var errorDescription: String? {
            switch self {
            case .noFirstByte(let source):
                return "\(source) 20 秒无数据"
            case .stalled(let source):
                return "\(source) 下载停滞 20 秒"
            case .badResponse(let source, let status):
                return "\(source) 返回 HTTP \(status)"
            case .corrupt(let source):
                return "\(source) 下载内容校验失败"
            }
        }
    }

    /// One download attempt. Owns the URLSession task and the
    /// watchdog timer that enforces ModelDownloadPolicy
    /// deadlines regardless of URLSession's own timers.
    private final class Transfer: NSObject, URLSessionDataDelegate {
        private let part: URL
        private let existing: Int64
        private let expected: Int64
        private let sourceLabel: String
        private let onProgress: (Int64) -> Void

        private let lock = NSLock()
        private var session: URLSession?
        private var task: URLSessionDataTask?
        private var handle: FileHandle?
        private var onFinish: ((Result<Void, Error>) -> Void)?
        private var finished = false
        private var written: Int64
        private var received: Int64 = 0
        private var startedAt = Date()
        private var lastByteAt: Date?
        private var lastProgressAt = Date.distantPast
        private var lastProgressBytes: Int64 = 0
        private var watchdog: DispatchSourceTimer?

        init(part: URL, existing: Int64, expected: Int64,
             sourceLabel: String,
             onProgress: @escaping (Int64) -> Void) {
            self.part = part
            self.existing = existing
            self.expected = expected
            self.sourceLabel = sourceLabel
            self.written = existing
            self.onProgress = onProgress
        }

        func start(request: URLRequest,
                   onFinish: @escaping (Result<Void, Error>) -> Void) {
            lock.lock()
            self.onFinish = onFinish
            startedAt = Date()
            lock.unlock()
            let config = URLSessionConfiguration.default
            // The 1.0.1 bug: waitsForConnectivity=true parks the
            // task until connectivity looks good, potentially
            // forever, with the request timer never starting.
            config.waitsForConnectivity = false
            config.timeoutIntervalForRequest =
                ModelDownloadPolicy.firstByteDeadline
            config.timeoutIntervalForResource = 3600
            let session = URLSession(configuration: config,
                                     delegate: self, delegateQueue: nil)
            let task = session.dataTask(with: request)
            lock.lock()
            self.session = session
            self.task = task
            lock.unlock()
            startWatchdog()
            task.resume()
        }

        func cancel() {
            lock.lock()
            let task = self.task
            lock.unlock()
            task?.cancel()
            finish(.failure(CancellationError()))
        }

        private func startWatchdog() {
            let timer = DispatchSource.makeTimerSource(
                queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let reason = self.finished ? nil
                    : ModelDownloadPolicy.abortReason(
                        startedAt: self.startedAt,
                        lastByteAt: self.lastByteAt,
                        receivedThisAttempt: self.received,
                        now: Date())
                let task = self.task
                self.lock.unlock()
                guard let reason else { return }
                task?.cancel()
                self.finish(.failure(reason == .noFirstByte
                    ? DownloadError.noFirstByte(source: self.sourceLabel)
                    : DownloadError.stalled(source: self.sourceLabel)))
            }
            timer.resume()
            lock.lock()
            watchdog = timer
            lock.unlock()
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping
                            (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(.failure(DownloadError.badResponse(
                    source: sourceLabel, status: -1)))
                return
            }
            lock.lock()
            switch http.statusCode {
            case 206:
                break
            case 200: // range ignored: restart file
                written = 0
                received = 0
                try? FileManager.default.removeItem(at: part)
            case 416 where existing == expected:
                lock.unlock()
                completionHandler(.cancel)
                finish(.success(()))
                return
            default:
                let status = http.statusCode
                lock.unlock()
                completionHandler(.cancel)
                finish(.failure(DownloadError.badResponse(
                    source: sourceLabel, status: status)))
                return
            }
            if !FileManager.default.fileExists(atPath: part.path) {
                FileManager.default.createFile(atPath: part.path,
                                               contents: nil)
            }
            handle = try? FileHandle(forWritingTo: part)
            if written > 0 { _ = try? handle?.seekToEnd() }
            let ready = handle != nil
            let current = written
            lock.unlock()
            guard ready else {
                completionHandler(.cancel)
                finish(.failure(URLError(.cannotCreateFile)))
                return
            }
            onProgress(current)
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            lock.lock()
            do {
                try handle?.write(contentsOf: data)
            } catch {
                lock.unlock()
                dataTask.cancel()
                finish(.failure(error))
                return
            }
            written += Int64(data.count)
            received += Int64(data.count)
            lastByteAt = Date()
            let over = written > expected
            let shouldReport = written - lastProgressBytes >= 262_144
                || Date().timeIntervalSince(lastProgressAt) >= 0.5
            if shouldReport {
                lastProgressBytes = written
                lastProgressAt = Date()
            }
            let current = written
            lock.unlock()
            if over {
                dataTask.cancel()
                finish(.failure(DownloadError.corrupt(
                    source: sourceLabel)))
            } else if shouldReport {
                onProgress(current)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            if let error {
                // Our own watchdog/cancel finishes first with a
                // precise error; this is the fallback path.
                finish(.failure(error))
            } else {
                lock.lock()
                let complete = written >= expected
                let current = written
                lock.unlock()
                if complete { onProgress(current) }
                finish(complete
                    ? .success(())
                    : .failure(DownloadError.stalled(
                        source: sourceLabel)))
            }
        }

        private func finish(_ result: Result<Void, Error>) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let finish = onFinish
            onFinish = nil
            let timer = watchdog
            watchdog = nil
            try? handle?.close()
            handle = nil
            let session = self.session
            lock.unlock()
            timer?.cancel()
            session?.finishTasksAndInvalidate()
            finish?(result)
        }
    }

    /// 1-byte Range probe with its own hard deadline; succeeds
    /// on any HTTP 200/206 response, cancelled immediately so
    /// a range-ignoring server cannot stream the whole model.
    private final class Probe: NSObject, URLSessionDataDelegate {
        private let url: URL
        private let onFinish: (TimeInterval?) -> Void
        private let lock = NSLock()
        private var session: URLSession?
        private var task: URLSessionDataTask?
        private var finished = false
        private var startedAt = Date()

        init(url: URL, onFinish: @escaping (TimeInterval?) -> Void) {
            self.url = url
            self.onFinish = onFinish
        }

        func start() {
            var request = URLRequest(url: url)
            request.timeoutInterval = ModelDownloadPolicy.probeDeadline
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            let config = URLSessionConfiguration.default
            config.waitsForConnectivity = false
            config.timeoutIntervalForRequest =
                ModelDownloadPolicy.probeDeadline
            config.timeoutIntervalForResource =
                ModelDownloadPolicy.probeDeadline + 2
            let session = URLSession(configuration: config,
                                     delegate: self, delegateQueue: nil)
            let task = session.dataTask(with: request)
            lock.lock()
            startedAt = Date()
            self.session = session
            self.task = task
            lock.unlock()
            task.resume()
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + ModelDownloadPolicy.probeDeadline
            ) { [weak self] in
                self?.cancel()
            }
        }

        func cancel() {
            lock.lock()
            let task = self.task
            lock.unlock()
            task?.cancel()
            finish(nil)
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping
                            (URLSession.ResponseDisposition) -> Void) {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            completionHandler(.cancel)
            lock.lock()
            let duration = Date().timeIntervalSince(startedAt)
            lock.unlock()
            finish(status == 200 || status == 206 ? duration : nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            finish(nil)
        }

        private func finish(_ duration: TimeInterval?) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let session = self.session
            lock.unlock()
            session?.finishTasksAndInvalidate()
            onFinish(duration)
        }
    }
}
