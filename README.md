# Runner15

非官方的 Runner 远程客户端，面向 iOS 15 设备。从零实现，不使用官方 iOS 代码；
协议依据官方桌面端仓库 [yicheng47/runner](https://github.com/yicheng47/runner)（MIT）
公开的远程协议规格 `docs/features/archive/836-web-remote-control.md`。

## 功能进度

- **M1（当前）**：账号注册（设备码流程，浏览器批准）、节点列表查看、下拉刷新、注销。
- M2（计划）：PIN 配对（CPace + Noise）、会话列表、终端对话。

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
```

Deployment target iOS 15.0，Swift + SwiftUI，无第三方依赖。
身份密钥与注册 credential 存于 Keychain。

## 说明

- 本客户端在账号中以一台"电脑"的身份注册（与桌面版客户端相同的方式）；
  服务端只接受 platform 为 macos/windows/linux，因此上报 `linux`，
  hostname / osVersion / runnerVersion 如实上报。
- 官方服务为 private beta，客户端接口并非对第三方承诺的 API，
  可能随时变更或停止对非官方客户端的支持。
