# TailRemote iOS（内置应用内 Tailscale 客户端）

为 [LewisOrton/tailremote](https://github.com/LewisOrton/tailremote) 打造的原生 iOS 客户端。核心特色：

- **应用内独立 Tailscale（`tsnet`）**：不申请 iOS `NEPacketTunnelProvider` 系统 VPN 权限，**不会顶掉 Shadowrocket / Surge / Clash / Loon / Sing-box 等常开代理**。
- **零手动输地址**：直接读取 Tailnet 节点列表并并发探测在线主机的 `:7443/api/status`，打开 App 点一下即可连接。
- **Host 端零改动**：App 在 Tailnet 内拥有独立 `100.x.y.z` IP，TCP `7443` 信令与 WebRTC UDP 媒体包全程通过 `tsnet` 收发，原生通过 Host 端的 `Tailscale Serve` 与 `tailscale_only` 安全校验。
- **端到端低延迟硬解（Google 官方 `libwebrtc` + VideoToolbox）**：Go 核心层退居纯粹的「应用内 `tsnet` 隧道 + 本机 `127.0.0.1 ↔ tsnet` 透明 UDP 转发桥 + SDP 候选改写」，由 Google 官方 `WebRTC.xcframework`（搭配自定义 `VideoToolboxHEVCDecoder` 与 `RTCMTLVideoView` Metal 硬件渲染）接管全链路 ICE/DTLS/SRTP/TWCC/NACK/RTX/FEC、HEVC/H.264 硬解、Opus 音频播放及双 DataChannel（可靠 `input` + 不可靠 `mouse`）。
- **iPhone Duo 原生深度适配（iOS 27.1+）**：
  - 使用 Xcode 27.3 / iOS 27.3 SDK 编译，支持 7.6" 内屏全屏铺满、四方向旋转与多任务分屏（`UIRequiresFullScreen = false`）。
  - 接入官方 `GeometryProxy.reservedRegions(kind: .division / .occlusion)` 与 `UIHingeInteraction`，避让屏下摄像头和非对称 Safe Area，折叠/展开切换时保持 WebRTC 会话不断连。
  - **专属「半折笔记本模式（Laptop / Tabletop Mode）」**：半折水平放置时（或点击顶部笔记本图标手动开启），上半屏严格位于铰链上方显示远程桌面，下半屏自动变为大面积 MacBook 风格精密触控板 + 左/中/右键 + 完整快捷键条，手指完全不遮挡画面。
  - 展开态内屏（`≥ 600pt`）主机列表自动切换为双列卡片网格，折叠态外屏自动回归紧凑单列。

## 目录结构

```text
ios/
├── core/                         # Go 核心层（tsnet 节点/发现 + 本机透明 UDP 转发 + SDP 改写）
│   ├── internal/bridge/          # 纯 Go 逻辑与单元测试
│   └── capi/                     # 导出给 Swift 的 C ABI
├── scripts/
│   └── build_xcframework.sh      # 编译 iphoneos-arm64 + iphonesimulator-arm64 的 TailBridge.xcframework
├── Frameworks/
│   └── TailBridge.xcframework/   # 生成的静态库框架（gitignored）
└── app/
    ├── project.yml               # XcodeGen 工程配置（自动引入 stasel/WebRTC 158.0.0）
    ├── TailRemoteIOS/            # SwiftUI + Google libwebrtc + VideoToolbox HEVC + Metal + 多点触控
    └── TailRemoteIOSTests/       # iOS 单元测试
```

## 快速构建与真机安装

### 1. 构建 Go 核心库（如修改了 `ios/core/`）

```bash
cd ios
./scripts/build_xcframework.sh
```

### 2. 生成并用 Xcode 打开工程

```bash
cd ios/app
xcodegen generate
open TailRemoteIOS.xcodeproj
```

### 3. 安装到 iPhone

1. 在 Xcode 左侧选择 `TailRemoteIOS` -> **Signing & Capabilities**。
2. 将 **Team** 改为你自己的 Apple ID（免费个人账号或开发者账号均可），必要时把 **Bundle Identifier** 改成唯一前缀（例如 `com.yourname.tailremote.ios`）。
3. 连接 iPhone，点击 **Run (⌘R)** 安装。

## 与手机代理软件共存建议

虽然本 App 不会顶掉你的系统代理 VPN，但如果你的代理软件开了“全局代理”把所有 UDP 流量都转发到远端机场节点，Tailscale 的 WireGuard 直连打洞可能会退化为中继。建议保持常规分流规则（局域网与国内 IP 直连），即可兼顾 **日常代理不断 + 家中电脑满速 P2P 低延迟直连**。
