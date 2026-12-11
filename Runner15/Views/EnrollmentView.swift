import SwiftUI
import UIKit

struct EnrollmentView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var model = EnrollmentModel()

    var body: some View {
        NavigationView {
            VStack(spacing: 20) {
                Spacer()
                Image(systemName: "terminal")
                    .font(.system(size: 56))
                    .foregroundColor(.accentColor)
                Text("Runner15")
                    .font(.largeTitle).bold()
                Text("非官方 iOS 15 客户端\n连接你的 Runner 账号，查看远程节点")
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)

                content

                Spacer()
                Text("本设备指纹\n\(appState.identity.fingerprint)")
                    .font(.footnote.monospaced())
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)
            }
            .padding()
            .navigationBarHidden(true)
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle:
            Button("连接账号") {
                Task { await model.start(appState: appState) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

        case .starting:
            ProgressView("正在发起注册…")

        case .waiting(let userCode, let approveURL, let secondsLeft):
            VStack(spacing: 12) {
                Text("在浏览器中批准这台设备")
                    .font(.headline)
                Text(userCode)
                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                Text("核对页面上的指纹与下方一致后批准\n验证码 \(secondsLeft) 秒后过期")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)
                if let approveURL {
                    Button("打开批准页面") {
                        UIApplication.shared.open(approveURL)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("复制批准链接") {
                        UIPasteboard.general.string = approveURL.absoluteString
                    }
                    .buttonStyle(.bordered)
                }
                ProgressView()
                Button("取消", role: .cancel) { model.cancel() }
            }

        case .activating:
            ProgressView("已批准，正在激活…")

        case .failed(let message):
            VStack(spacing: 12) {
                Text(message)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                Button("重试") {
                    Task { await model.start(appState: appState) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }
}

@MainActor
final class EnrollmentModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case starting
        case waiting(userCode: String, approveURL: URL?, secondsLeft: Int)
        case activating
        case failed(String)
    }

    @Published var phase: Phase = .idle
    private var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        phase = .idle
    }

    func start(appState: AppState) async {
        task?.cancel()
        phase = .starting
        task = Task { await run(appState: appState) }
    }

    private func run(appState: AppState) async {
        let api = appState.api
        do {
            let start = try await api.startEnrollment(identity: appState.identity)
            let interval = max(start.interval ?? 5, 1)
            let expiresIn = start.expiresIn ?? 600
            let deadline = Date().addingTimeInterval(TimeInterval(expiresIn))
            let approveURL = start.verificationUriComplete.flatMap(URL.init(string:))

            while Date() < deadline {
                if Task.isCancelled { return }
                phase = .waiting(userCode: start.userCode, approveURL: approveURL,
                                 secondsLeft: max(Int(deadline.timeIntervalSinceNow), 0))
                try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                if Task.isCancelled { return }

                let poll = try await api.pollEnrollment(deviceCode: start.deviceCode)
                switch poll.state {
                case "ENROLLMENT_STATE_PENDING":
                    continue
                case "ENROLLMENT_STATE_DENIED":
                    phase = .failed("注册被拒绝")
                    return
                case "ENROLLMENT_STATE_EXPIRED":
                    phase = .failed("验证码已过期，请重试")
                    return
                case "ENROLLMENT_STATE_APPROVED":
                    guard let hostId = poll.hostId, let credential = poll.credential,
                          let account = poll.account else {
                        phase = .failed("批准响应不完整，请重试")
                        return
                    }
                    phase = .activating
                    // Must complete first /relay/host welcome before the
                    // claim deadline or the enrollment is reclaimed.
                    // The connection then stays open as presence.
                    try await appState.presence.activate(credential: credential)
                    appState.saveEnrollment(Enrollment(hostId: hostId,
                                                       credential: credential,
                                                       account: account))
                    phase = .idle
                    return
                default:
                    continue
                }
            }
            phase = .failed("验证码已过期，请重试")
        } catch is CancellationError {
            phase = .idle
        } catch {
            if Task.isCancelled {
                phase = .idle
            } else {
                phase = .failed((error as? LocalizedError)?.errorDescription ?? "注册失败，请重试")
            }
        }
    }
}
