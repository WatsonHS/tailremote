# TailRemote Monorepo 技术演进与改造路线图

> **仓库位置**：`/Users/huangsheng/Development/TailRemote`
> **远端约定**：`origin` → `https://github.com/WatsonHS/tailremote.git`（个人 Fork），`upstream` → `https://github.com/LewisOrton/tailremote.git`（上游主线）
> **Rust 内核设计文档**：[`docs/DESIGN_TAILCORE_RS.md`](DESIGN_TAILCORE_RS.md)（壳留原生、核换 Rust 的 `tailcore-rs` 架构、C ABI 与一核双模设计）

---

## 1. 背景与核心目标

我们希望打造一套**不顶掉手机日常代理 VPN、开箱即连家里 Windows（RTX 4090）与多台 Mac、在 5G 移动网络下依然接近原生丝滑度**的自控远程桌面方案，并针对主力设备 **iPhone Duo** 做好折叠形态与键鼠体验适配。

### 不可妥协的核心约束
1. **绝对不占 iOS 系统 VPN（`NEPacketTunnelProvider`）**：Tailscale 必须以 `tsnet` 形式内嵌在 App 进程内，手机上常开的代理软件（Fake-IP TUN）保持零干扰。
2. **国内网络与代理共存友好**：UDP 打洞（WireGuard / STUN）绕过代理直出物理网卡（`en0` / `pdp_ip0`），TCP 控制面与 DERP 兼容代理 Fake-IP 与 5G 双栈环境，支持设置开关一键回退走代理（海外主机场景）。
3. **跨平台统一可控**：Monorepo 同时承载上游 Fork（`tailrtc/`、`windows/`、`macos/`、`linux/`、`web/`）与自研原生客户端（`ios/`），既能无冲突同步上游更新，也能端到端联合改造传输协议。
4. **iPhone Duo 原生体验**：支持内外屏切换不断连、避让挖孔/铰链安全区、半折自动笔记本模式（上半屏画面 + 下半屏触控板与快捷键条）。

---

## 2. 当前基线与已定位的瓶颈

### 已完成并验证的能力（`ios/` 当前基线）
- **应用内 `tsnet` 节点与零配置发现**：App 内登录 Tailnet（持久化状态免重复认证），冷启动自动并发探测 Tailnet 节点 `:7443`，实时获取 Direct P2P / DERP Relay 路径与真实 Disco RTT。
- **5G + 代理共存补丁（`ios/scripts/patch_tailscale_magicsock.py`）**：
  - `netns_darwin.go`：仅对 UDP 套接字执行物理网卡 `IP_BOUND_IF` 绑定，TCP 保持系统路由兼容代理；
  - `derphttp_client.go`：3 阶段 Region 级错峰 Happy-Eyeballs（优先 `tcp4 HostName` → `tcp4 IPv4` → `tcp6`），彻底解决 5G IPv6 + IPv4-only 代理导致的 DERP `EOF` 死循环；
  - `sockopts.go`：Darwin/iOS UDP 缓冲自适应阶梯降级（iPhone Duo 实测稳定拿到完整 `7 MiB` `SO_RCVBUF/SO_SNDBUF`）。
- **智能链路策略**：支持 Wi-Fi 优先、强制 5G 蜂窝直出（不关系统 Wi-Fi）、以及智能优选（Wi-Fi 退化自动切蜂窝）。
- **iOS 原生交互与 iPhone Duo 适配**：精密触控板 / 直触双模式、完整键码映射、剪切板同步、WoL 唤醒、半折笔记本模式。

### 实测暴露的两大架构瓶颈（为什么要开启 Phase 1 + Phase 2）
在 5G 蜂窝直连外部 Windows 主机（`DESKTOP-LKT3DB1`，4K 120Hz RTX 4090，实测家宽公网 RTT 会在 **13ms ~ 91ms** 波动）的真机压测中，我们证明了两个结构性问题：

1. **客户端 WebRTC 引擎瓶颈（Go `pion/webrtc/v4` 并非专业播放端）**
   - `pion/webrtc` 定位偏服务端/SFU，缺少类似 Chrome/Safari `libwebrtc` 的工业级视频接收管线（自适应 JitterBuffer、RTX 感知 NACK、FrameBuffer、卡死自恢复、硬件 VSync 节奏同步），需要手工维护大量脆弱逻辑（已踩过 Pion NACK 忽略 RTX、50 槽 `repairStreamChannel`、64 包 SRTP 重放窗口、重排队列雪崩、PLI 冷却导致永久定格等坑）。
   - 而 `TailRTC` 服务端本身是以 Chrome/Safari 的 **`libwebrtc`** 为标准目标开发测试的。
2. **协议层缺少 FEC 前向纠错（5G 高抖动丢包时的体验上限）**
   - 上游 `TailRTC` 仅支持 **NACK + RTX** 重传，**不支持 ULPFEC / FlexFEC**。
   - 在 5G + 家宽 RTT 13~91ms 抖动下，哪怕随机丢 1 个包也要等待至少 1 个 RTT 补发或触发 4K IDR 关键帧，导致 Windows 开始菜单等连续高频动画容易丢帧/发涩；而 Moonlight（Sunshine/Apollo）与 UU 远程之所以在 5G 下极度丝滑，核心就在于**每帧自带 FEC 冗余包，随机丢包 <1ms 本地无感恢复**。

---

## 3. 分阶段改造计划

### Phase 1（✅ 已完成）：方案 A —— iOS 端替换为 Google 官方 `libwebrtc`（保持零系统 VPN）

**核心目标**：彻底淘汰 Go `pion/webrtc/v4` 与手写视频接收管线，用 **Google 官方 C++ `libwebrtc`（`WebRTC.xcframework`）** 接管所有 WebRTC 媒体与拥塞控制，`tsnet` 退居纯粹的「应用内 Tailscale 隧道 + 本机透明 UDP 转发器」。

#### 架构设计
```text
[Windows / macOS Host (TailRemote / TailRTC)]
          ▲
          │ WireGuard P2P / DERP (Tailnet 100.x.y.z)
          ▼
┌───────────────────────────────────────────────────────────┐
│ iOS App 进程（零系统 VPN，不干扰代理软件）                 │
│                                                           │
│  ┌─────────────────────────────────────────────────────┐  │
│  │ Go TailBridge (tsnet)                               │  │
│  │  • Tailnet 认证、节点发现、Disco RTT 探测、HTTPS API│  │
│  │  • 本机透明 UDP 转发桥：127.0.0.1:<local> ↔ 100.x:p │  │
│  │  • /api/offer 与 /api/answer SDP Candidate 地址改写 │  │
│  └─────────────────────────▲───────────────────────────┘  │
│                            │ Loopback UDP (原始加密 DTLS/SRTP/STUN)
│  ┌─────────────────────────▼───────────────────────────┐  │
│  │ Google 官方 libwebrtc (WebRTC.xcframework)          │  │
│  │  • ICE / DTLS / SRTP / TWCC / NACK / RTX / FEC      │  │
│  │  • 自适应 JitterBuffer / FrameBuffer / PLI 恢复     │  │
│  │  • VideoToolbox HEVC(H.265) / H.264 硬解 + 渲染     │  │
│  │  • Opus 音频播放 + DataChannel (input / mouse)      │  │
│  └─────────────────────────────────────────────────────┘  │
└───────────────────────────────────────────────────────────┘
```

#### 关键实现步骤
1. **选型与验证 `WebRTC.xcframework`**
   - 核验支持 **iOS arm64 + HEVC (H.265) VideoToolbox 硬解 + H.264 + Opus + FlexFEC/ULPFEC** 的发行包（对比 `stasel/WebRTC` 最新版与 `livekit/webrtc-xcframework`，确认 H.265 `RTCVideoDecoderFactory` 是否默认启用；必要时使用官方自定义 `RTCVideoDecoder` 包装 VideoToolbox）。
   - 通过 XcodeGen (`ios/app/project.yml`) 以 SPM 或本地 XCFramework 方式引入。
2. **Go 核心层大瘦身（`ios/core/`）**
   - **保留**：`tsnet_node.go`（节点管理、服务发现、Disco RTT 探测、物理网卡切换、HTTP/HTTPS 客户端）、`input_encode.go`（或移至 Swift）、`netns_darwin.go` / `derphttp_client.go` / `sockopts.go` 补丁。
   - **新增**：极简 `udp_relay.go`（每会话创建一个 `127.0.0.1` UDP 套接字 ↔ `tsnet` UDP 套接字双向透传循环 + 4 MiB gVisor 缓冲）与 `sdp_rewrite.go`（Offer 将本机候选改写为 `tsnet` IP:Port，Answer 将远端主机 `100.x.y.z:Port` 改写为本机转发口 `127.0.0.1:RelayPort`）。
   - **移除**：`pion/webrtc/v4`、`pion/srtp`、`pion/ice` 依赖，`rtp_depacketizer.go`、`pion_tsnet.go`、手写 NACK/PLI 调度器以及 CGO 视频/音频帧回调热路径（大幅减少 Go 内存分配、GC 停顿和包体积）。
3. **Swift 侧接入 `RTCPeerConnection`（`ios/app/TailRemoteIOS/`）**
   - 新增 `WebRTCSessionManager.swift`：管理 `RTCPeerConnection`、创建 `input`（可靠有序）与 `mouse`（不可靠无序）两个 DataChannel、配置 H.265/H.264 编解码偏好、接收 `RTCVideoTrack` 绑定到 `RTCMTLVideoView`（Metal 硬件渲染），以及通过 `RTCPeerConnection.statistics` 每秒采集真实 FPS / 码率 / 丢包 / RTX / Jitter / 渲染帧统计。
   - 复用现有全部 SwiftUI 界面、触控板/键鼠手势、iPhone Duo 铰链半折模式、设置页和智能链路切换逻辑。
4. **Phase 1 验收标准**
   - 5G + 代理常开下直连 Windows（4K60 HEVC）与两台 Mac 稳定出画、音画同步；
   - 连续快速开关 Windows 开始菜单、拖动窗口、锁屏恢复均**零卡死、零花屏**；
   - 对比 `libwebrtc` `RTCStatisticsReport` 中的 `packetsLost` / `nackCount` / `pliCount` / `jitterBufferDelay`，验证端到端表现与 Safari/Chrome 一致；
   - `TailBridge.xcframework` 体积显著缩小，Go 单测覆盖 SDP 改写与本地 UDP 双向转发。

---

### Phase 2（✅ 2A/2B 核心完成，采用「壳留原生、核换 Rust」`tailcore/` 方案）

为保持 `tailrtc/` 100% 零改动、便于无冲突合并上游更新，服务端深度传输改造已落地为独立 Rust 工作区 `tailcore/`（详见 [`docs/DESIGN_TAILCORE_RS.md`](DESIGN_TAILCORE_RS.md)），并与 macOS / Windows / iOS 端到端打通：

1. **线级 RFC 2198 RED + RFC 5109 ULPFEC 前向纠错（✅ 已完成）**
   - 在 `tailcore-fec` + `tailcore-webrtc` 中零分叉 `str0m 0.26.0` 实现标准 WebRTC RED + ULPFEC（Google `libwebrtc`、Chrome/Safari 原生解码兼容）；
   - **动态冗余策略**：局域网无丢包自动保持 `0%` 零开销，弱网依据精确 RFC 3550 RTCP RR 丢包增量自适应开启 `10% ~ 30%` 冗余，已通过真实 `libwebrtc` M158 零 RTX 6/6 单包 0ms 字节级恢复验证（`test14`）。
2. **面向国内家宽上行与 5G 抖动的 Pacer & BWE 调优（✅ 已完成）**
   - `tailcore-bwe` 落地 5G 抖动容忍趋势过滤、平滑令牌桶 Pacer 与 IDR 峰值限流，通过 `test06`（20→2→10 Mbps 阶梯限速）与 `test08`（空闲抖动防 BWE 塌陷）验证。
3. **控制面无缝切网与热调分辨率（✅ 已完成）**
   - 双 DataChannel 解耦（`mouse` 不可靠无序通道优先发送，不被大剪贴板阻塞，`test12` 验证）；
   - macOS / Windows / iOS 全链路会话内 ICE Restart（`POST /api/sessions/{id}/renegotiate` + 自动兼容旧主机回退 `/audio`，`test13` 验证）；
   - macOS / Windows / iOS 三端 `/api/sessions/{id}/stream` 支持会话内热调 `maxWidth`/`maxHeight` + 码率/FPS，DERP 中转 ↔ P2P 直连原地升级画质免黑屏重连；
   - macOS（含 Release 版）与 Windows `/stats` 透出 `transportBackend`、`fecOverheadPct`、`fecPacketsSent`，iOS 诊断面板实时可见。
4. **后续待按需增强（真机压测驱动）**
   - iPhone Duo 折叠↔展开态自动匹配 Windows VDD / macOS 虚拟显示器比例；
   - 若真机 5G 压测发现突发连续丢包仍需加强，按需开启 Phase 3 `tailcore-native`（Mode 2）。

---

### Phase 3：工程规范、上游同步与真机验证

#### 上游同步策略（保持 Monorepo 干净）
- `ios/` 目录与 `docs/ROADMAP.md` 均独立于上游目录结构，日常同步上游只需：
  ```bash
  git fetch upstream
  git merge upstream/main
  ```
- 改造 `tailrtc/`、`windows/`、`macos/` 时尽量做到**模块化、可配置、可开关**（例如 FEC 通过 SDP 协商自动启用/关闭，保持对原版 Web 前端 100% 向下兼容），并在 `tests/` 补充 C 单元测试。

#### 真机测试矩阵
| 场景 | 目标主机 | 网络路径 | 核心验收指标 |
|---|---|---|---|
| 场景 1（主力） | `DESKTOP-LKT3DB1`（Win 4K120 RTX 4090） | iPhone Duo 5G + 常开代理 → Direct P2P | 开始菜单/滚动动画流畅无吞帧、0 卡死、低丢包/FEC 恢复率高 |
| 场景 2（内网） | `MacBook Pro` / `Mac Studio` | Wi-Fi / 5G → Direct P2P | 低延迟（< 30ms）、满帧 60/120fps、高画质无伪影 |
| 场景 3（弱网切换） | 任意主机 | Wi-Fi ↔ 5G 切换 / 锁屏切后台恢复 | 自动恢复出画不断死，码率与路径状态自动刷新 |
| 场景 4（折叠形态） | 任意主机 | iPhone Duo 折叠 ↔ 展开 ↔ 半折笔记本 | 画面自适应无拉伸、触控坐标精准无偏移、会话不断连 |
