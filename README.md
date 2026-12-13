# Runner15

非官方的 Runner 远程客户端，面向 iOS 15 设备。从零实现，不使用官方 iOS 代码；
协议依据官方桌面端仓库 [yicheng47/runner](https://github.com/yicheng47/runner)（MIT）
公开的远程协议规格 `docs/features/archive/836-web-remote-control.md`。

## 功能

- **账号接入**：设备码注册（浏览器批准）、节点列表查看、下拉刷新、注销。
- **节点切换**：点在线节点经 relay 连接（`/relay/client`）。
- **PIN 配对**：首次连接某节点输入主机 6 位 PIN，CPace
  （ristretto255-SHA512）+ Noise XXpsk3 握手；之后 Noise IK 重连。
  每个节点一对客户端密钥，按节点指纹存 Keychain；主机端可在设备列表撤销。
- **会话列表/切换**：companion protocol v1 overview，平铺列表按状态
  排序（等你 > 运行中 > 启动中 > 空闲 > 已停止/出错），同状态内按
  project 与会话标题，实时状态与未读标记。
- **快速切换**：会话列表标题栏菜单切节点；终端页左边缘右滑（或工具栏
  按钮）拉出抽屉，内含节点列表与当前节点会话列表，点按切换，
  当前会话高亮。
- **会话对话（终端）**：SwiftTerm 渲染，attach 快照（含 REP 续接语义）+
  实时输出，软键盘输入与快捷键栏（Esc/Tab/Ctrl/方向键/^C），
  手机接管终端尺寸，桌面接管时显示提示并可重新接管；双指捏合调
  字号，终端页保持屏幕常亮，有会话新变为"等你"时震动提醒。
- **断线自动重连**：channel 断开后指数退避重连（上限 60 秒带抖动），
  界面显示重连状态；恢复后自动刷新会话列表并重新 attach 当前终端
  （原为尺寸控制方才重新接管，否则不抢尺寸）。
- **节点待处理标记**：前台时对已配对在线节点保持 follow 连接，
  有会话等你或任务待回答时节点行显示橙色"待处理"计数；进后台
  全部断开。每个被 follow 的节点占主机一个 channel（上限 16）。

配对加密与 companion 解码在本地包 `Packages/RunnerCore`，CI 用官方
channel golden vectors（`runner-core/src/companion/channel/vectors/`）
对拍 CPace、Noise 握手帧与 records。

## 安装

CI 产出未签名 IPA（GitHub Actions artifact `Runner15-ipa`），用
[TrollStore](https://github.com/opa334/TrollStore) 安装到 iOS 15 设备。
未签名 IPA 无法通过 App Store / TestFlight 分发。

## 构建

工程由 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 生成，不提交 `.xcodeproj`：

```sh
brew install xcodegen
xcodegen generate
open Runner15.xcodeproj
swift test --package-path Packages/RunnerCore
```

Deployment target iOS 15.0，Swift + SwiftUI。依赖：SwiftTerm（终端渲染）、
swift-sodium 的 Clibsodium（ristretto255）。身份密钥、注册 credential 与
配对密钥存于 Keychain。

## 说明

- **与 hub/主机的通信尽可能少**：请求种类、频率与连接数不超出
  官方 desktop 客户端的范围；不轮询、不自创保活节奏，新请求
  先对照 desktop 的调用逻辑再加。

- 本客户端在账号中以一台"电脑"的身份注册（与桌面版客户端相同的方式）；
  服务端只接受 platform 为 macos/windows/linux，因此上报 `linux`，
  hostname / osVersion / runnerVersion 如实上报。
- 官方服务为 private beta，客户端接口并非对第三方承诺的 API，
  可能随时变更或停止对非官方客户端的支持。
- app 在前台时保持 /relay/host 在线连接，hub 中本设备显示在线；
  切到后台即断开显示离线（iOS 不允许后台常驻连接）。
- 已知限制：仅 relay 路由（无 Tailscale 直连）；不含新建会话/任务、
  mission feed 回复、文件浏览等桌面功能；终端尺寸由手机接管时会改变
  主机端 PTY 尺寸（桌面会显示远程控制提示）。
