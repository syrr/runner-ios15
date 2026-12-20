import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showSignOutConfirm = false
    @AppStorage("terminalFontSize") private var fontSize = 13.0
    @AppStorage("voiceDirectSend") private var directSend = true
    @AppStorage("voicePunctuation") private var punctuation = true
    @AppStorage("voiceRemoveFillers") private var removeFillers = true
    @AppStorage(SessionNotifier.enabledKey)
    private var sessionNotifications = true
    @ObservedObject private var modelStore = VoiceModelStore.shared
    @State private var showDeleteModel = false
    @State private var updateState: UpdateState = .idle

    private enum UpdateState: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String, ipaURL: URL)
        case probing(version: String, ipaURL: URL)
        case installFailed(version: String, ipaURL: URL,
                           message: String)
        case failed(String)
    }

    var body: some View {
        List {
            Section(header: Text("账号")) {
                if let account = appState.enrollment?.account {
                    HStack {
                        Text("账号")
                        Spacer()
                        Text("@\(account.username)")
                            .foregroundColor(.secondary)
                    }
                }
                HStack {
                    Text("本设备")
                    Spacer()
                    Text(appState.presenceConnected ? "在线" : "离线")
                        .foregroundColor(
                            appState.presenceConnected ? .green : .secondary)
                }
            }
            Section(header: Text("终端")) {
                Stepper(value: $fontSize, in: 9...22, step: 1) {
                    HStack {
                        Text("终端字号")
                        Spacer()
                        Text("\(Int(fontSize))")
                            .foregroundColor(.secondary)
                    }
                }
            }
            Section(header: Text("语音输入")) {
                Toggle("松手直接发送", isOn: $directSend)
                Toggle("自动标点", isOn: $punctuation)
                Toggle("去语气词", isOn: $removeFillers)
                voiceModelRows
            }
            Section {
                Toggle("任务完成 / 等你决策时通知",
                       isOn: $sessionNotifications)
                    .onChange(of: sessionNotifications) { on in
                        if on {
                            appState.notifier.ensureAuthorization()
                        }
                    }
            } header: {
                Text("会话通知")
            } footer: {
                Text("覆盖所有已配对在线节点。App 在前台、刚切到后台或被系统后台刷新唤醒时可及时通知；长时间挂起或被杀后无法保证（无推送服务器），回到 App 时会补发期间的变化。")
            }
            Section(header: Text("关于")) {
                HStack {
                    Text("版本")
                    Spacer()
                    Text(versionText).foregroundColor(.secondary)
                }
                updateRow
                Text("非官方 iOS 15 客户端，基于 Runner 公开远程协议实现。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Section {
                Button("注销账号", role: .destructive) {
                    showSignOutConfirm = true
                }
                .frame(maxWidth: .infinity)
            } footer: {
                Text("注销将从账号中移除本设备（身份密钥保留，重新连接时指纹不变）。")
            }
        }
        .onAppear { modelStore.refreshState() }
        .confirmationDialog("删除语音模型？", isPresented: $showDeleteModel,
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) { modelStore.delete() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后语音输入需重新下载模型（约 239 MB）。")
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("注销这台设备？", isPresented: $showSignOutConfirm,
                            titleVisibility: .visible) {
            Button("注销", role: .destructive) {
                Task { await appState.signOut() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将从账号中移除本设备（身份密钥保留，重新连接时指纹不变）。")
        }
    }

    @ViewBuilder
    private var voiceModelRows: some View {
        switch modelStore.state {
        case .missing:
            Button("下载语音模型（约 239 MB）") { modelStore.download() }
        case .downloading(let progress):
            HStack(spacing: 10) {
                ProgressView(value: progress)
                Text("\(Int(progress * 100))%")
                    .foregroundColor(.secondary)
            }
            // Live bytes + source + elapsed: a dead source is
            // visible (bytes frozen) and rotates within ~20 s.
            Text(modelStore.statusText)
                .font(.caption).foregroundColor(.secondary)
            Button("取消下载", role: .destructive) {
                modelStore.cancelDownload()
            }
        case .ready:
            HStack {
                Text("SenseVoice 模型")
                Spacer()
                Text("已下载 · 239 MB").foregroundColor(.secondary)
            }
            Button("删除语音模型", role: .destructive) {
                showDeleteModel = true
            }
        case .failed(let message):
            Text(message).foregroundColor(.red).font(.caption)
            Button("重新下载语音模型") { modelStore.download() }
        }
    }

    // MARK: Update check (GitHub Releases + TrollStore install)

    @ViewBuilder
    private var updateRow: some View {
        switch updateState {
        case .idle:
            Button("检查更新") { checkForUpdate() }
        case .checking:
            HStack(spacing: 10) {
                ProgressView()
                Text("正在检查更新…").foregroundColor(.secondary)
            }
        case .upToDate:
            HStack {
                Text("已是最新版本").foregroundColor(.secondary)
                Spacer()
                Button("重新检查") { checkForUpdate() }
                    .buttonStyle(.borderless)
            }
        case .available(let version, let ipaURL):
            // Separate list rows per button: several buttons in
            // one cell highlight together when tapped.
            Group {
                Text("发现新版本 \(version)")
                // Probe direct + mirror and hand TrollStore a
                // URL that actually answers on this network:
                // ghfast.top does not resolve on some networks
                // (NSURLError -1003 in TrollStore), GitHub
                // direct is slow/blocked on others.
                Button("通过 TrollStore 安装") {
                    installProbing(version: version, ipaURL: ipaURL)
                }
                Button("下载 IPA") {
                    UIApplication.shared.open(ipaURL)
                }
                .foregroundColor(.secondary)
            }
        case .probing:
            HStack(spacing: 10) {
                ProgressView()
                Text("正在选择可用的下载源…")
                    .foregroundColor(.secondary)
            }
        case .installFailed(let version, let ipaURL, let message):
            Group {
                Text(message).foregroundColor(.red).font(.caption)
                Button("重试安装") {
                    installProbing(version: version, ipaURL: ipaURL)
                }
                Button("下载 IPA") {
                    UIApplication.shared.open(ipaURL)
                }
                .foregroundColor(.secondary)
            }
        case .failed(let message):
            HStack {
                Text(message).foregroundColor(.red)
                Spacer()
                Button("重试") { checkForUpdate() }
                    .buttonStyle(.borderless)
            }
        }
    }

    private func checkForUpdate() {
        updateState = .checking
        Task {
            do {
                let release = try await Self.fetchLatestRelease()
                let current = Bundle.main.infoDictionary?[
                    "CFBundleShortVersionString"] as? String ?? "0"
                if Self.isNewer(release.version, than: current) {
                    updateState = .available(
                        version: release.version, ipaURL: release.ipaURL)
                } else {
                    updateState = .upToDate
                }
            } catch {
                updateState = .failed("检查更新失败")
            }
        }
    }

    /// Probe GitHub direct and the ghfast mirror with a 1-byte
    /// Range request (8s cap, no connectivity waiting) and hand
    /// TrollStore the first source that answers, direct first.
    /// Neither answering → clear error + retry, instead of
    /// TrollStore failing with an opaque NSURLError.
    private func installProbing(version: String, ipaURL: URL) {
        updateState = .probing(version: version, ipaURL: ipaURL)
        Task {
            var candidates: [(label: String, url: URL)] =
                [("GitHub 直连", ipaURL)]
            if let mirror = URL(string:
                "https://ghfast.top/" + ipaURL.absoluteString) {
                candidates.append(("ghfast 镜像", mirror))
            }
            for candidate in candidates {
                if await Self.probe(candidate.url) {
                    updateState = .available(
                        version: version, ipaURL: ipaURL)
                    installViaTrollStore(candidate.url)
                    return
                }
            }
            updateState = .installFailed(
                version: version, ipaURL: ipaURL,
                message: "直连与镜像都无法访问，请检查网络后重试")
        }
    }

    private static func probe(_ url: URL) async -> Bool {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.timeoutInterval = 8
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        do {
            let (_, response) = try await URLSession(
                configuration: config).data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return false
            }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }

    /// TrollStore 1.3+ claims the apple-magnifier scheme for
    /// installing an IPA from a URL.
    private func installViaTrollStore(_ ipaURL: URL) {
        var components = URLComponents()
        components.scheme = "apple-magnifier"
        components.host = "install"
        components.queryItems = [
            URLQueryItem(name: "url", value: ipaURL.absoluteString),
        ]
        if let url = components.url {
            UIApplication.shared.open(url)
        }
    }

    private struct LatestRelease {
        let version: String
        let ipaURL: URL
    }

    private static func fetchLatestRelease() async throws -> LatestRelease {
        let api = URL(string:
            "https://api.github.com/repos/syrr/runner-ios15/releases/latest")!
        var request = URLRequest(url: api)
        request.setValue("application/vnd.github+json",
                         forHTTPHeaderField: "Accept")
        let (data, _) = try await URLSession.shared.data(for: request)
        struct Release: Decodable {
            struct Asset: Decodable {
                let name: String
                let browserDownloadURL: URL
                enum CodingKeys: String, CodingKey {
                    case name
                    case browserDownloadURL = "browser_download_url"
                }
            }
            let tagName: String
            let assets: [Asset]
            enum CodingKeys: String, CodingKey {
                case tagName = "tag_name"
                case assets
            }
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard let ipa = release.assets.first(where: {
            $0.name.hasSuffix(".ipa")
        }) else {
            throw URLError(.resourceUnavailable)
        }
        let version = release.tagName.hasPrefix("v")
            ? String(release.tagName.dropFirst())
            : release.tagName
        return LatestRelease(version: version,
                             ipaURL: ipa.browserDownloadURL)
    }

    private static func isNewer(_ candidate: String,
                                than current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    private var versionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"]
            as? String ?? "?"
        return "\(version) (\(build))"
    }
}
