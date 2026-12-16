# `tailcore-rs` 架构设计文档：以 Rust 替换 TailRTC 传输与会话内核

> **定位**：面向长期自用的“壳留原生、核换 Rust”演进方案  
> **目标目录**：`tailcore/`（独立 Cargo Workspace，与上游 `tailrtc/` 平行共存，支持构建期与运行期 A/B 切换）  
> **关联路线图**：[`docs/ROADMAP.md`](ROADMAP.md)

---

## 1. 背景与设计原则

### 1.1 为什么只换内核，不重写整套项目
对当前仓库的代码盘点表明，TailRemote 并非“几千行玩具”，而是一个 ~13.8 万行的跨平台工程：
- **真正重、且已趟平系统深坑的资产在 Host 平台层**：`windows/`（3.2 万行 C++：WGC + DXGI + Session 0 Tray Bridge、Secure Desktop/UAC 兜底、HDR→SDR 白点缩放、多 GPU LUID 硬件编码、签名虚拟屏 VDD、Windows Service）与 `macos/`（2.5 万行 Swift：ScreenCaptureKit、VideoToolbox、AudioToolbox、`CGVirtualDisplay` 私有封装与物理模式恢复、`PrivilegedInputDaemon` 锁屏提权输入）。用 Rust 重写这些 COM / Apple 私有框架几乎没有收益，反而增加大量 `unsafe` 和 FFI 胶水。
- **真正导致“理想化 / 玩具感”的短板全部集中在传输协议核（`tailrtc/`，2.0 万行 C11）与多端重复的控制面**：
  1. **无 FEC 前向纠错**：仅支持 NACK + RTX，5G + 家宽 RTT 13~91ms 抖动下单包丢失就要等至少 1 RTT 重传或触发 4K IDR 风暴；
  2. **Pacer 与 BWE 强绑定 LAN 假设**：`tailrtc/src/tailrtc_media.c` 在未过载时采用 `2.5x` 突发倍率、`<15ms` 给 `256 KiB` burst 并在帧中途绕过 Pacer；`tailrtc/src/bwe.c` 将 `qdelay > 95ms` 判过载，极易同时冲爆国内家宽 30~50 Mbps 上行令牌桶并把 5G TDD 周期抖动误判为拥塞；
  3. **缓冲窗口偏小且丢帧策略粗暴**：TX Slab 固定 `1024` 槽、RTX 历史固定 `2048` 包，排队超过 120~180ms 或 socket stall > 150ms 即清空整个队列并强制请求新 IDR，高分辨率下易引发连锁卡顿；
  4. **移动网络漫游与通道能力残缺**：单 UDP socket、无 ICE Restart / 漫游、STUN consent 30s 超时即断链；`tailrtc_send_datachannel` 仅暴露单一有序文本通道，未把不可靠无序低延迟鼠标流与可靠按键/控制流分离；
  5. **Host 端强耦合外部 `tailscale` CLI，且会话/策略逻辑在 Swift 与 C++ 双写**。

### 1.2 核心设计原则
1. **放下上游“0.5 MB 安装包”执念**：上游为极限压缩体积放弃了 FEC、成熟加密/协议库与完备状态机。面向长期自用，允许 Host 体积从 `0.5 MB` 放宽至 `3~8 MB`，换取工业级健壮性、零 C 加密交叉编译成本与完整可测性。
2. **复用现有切口，零破坏接入**：macOS 已有 [`MediaTransportBackend.swift`](../macos/Sources/TailRemote/Media/MediaTransportBackend.swift) 协议抽象，Windows 仅在 [`Session.h`](../windows/host/rtc/Session.h) 中通过 188 行的 [`tailrtc.h`](../tailrtc/include/tailrtc.h) 调用底层传输。`tailcore-rs` 通过静态库 + 稳定 C ABI 直接插入该边界。
3. **保留“浏览器随时连”的轻量优势，同时不锁死原生客户端上限（一核双模）**：
   - **桌面端**：Chrome / Safari（PWA 独立窗口 + Pointer Lock + Keyboard Lock）配合服务端 FEC + 5G BWE 即可达成 ~90% 原生体验，保留零安装入口价值极大；
   - **移动端（iPhone Duo / iOS）**：因必须应用内 `tsnet`（不顶掉代理 VPN）、折叠铰链半折笔记本交互、物理网卡蜂窝直出，**必须是原生 App**；
   - **一核双模**：Rust 内核一期做好 **Mode 1（增强标准 WebRTC）**，桌面浏览器与 iOS `libwebrtc` 同时受益；架构上预留 **Mode 2（Native RS-FEC 极速协议）**，按真机压测结果决定是否启用，实现平滑演进。
4. **iOS `tsnet` 继续留在 Go 层**：Rust 生态目前无等价于 `tailscale.com/tsnet` 的完整控制面 + MagicSock + Disco + DERP 实现。iOS 侧保留 Go `tsnet` 作为纯粹的「应用内 Tailscale 隧道 + 本机透明 UDP 转发器」，不重复造轮子。

---

## 2. 总体架构：一核双模（Dual-Mode Rust Core）

```text
┌────────────────────────────────────────────────────────────────────────────┐
│                        Native OS Host Shell (保留不变)                      │
│   macOS: Swift (ScreenCaptureKit / VideoToolbox / VirtualDisplay / Daemon) │
│   Windows: C++ (WGC / DXGI / TrayBridge / MFT / SecureDesktop / VDD)       │
└─────────────────────────────────────┬──────────────────────────────────────┘
                                      │  极薄 C ABI (tailcore.h，零拷贝帧/音频输入)
                                      ▼
┌────────────────────────────────────────────────────────────────────────────┐
│                     tailcore-rs (Cargo Workspace)                          │
│                                                                            │
│  ┌──────────────────────┐  ┌──────────────────────┐  ┌──────────────────┐  │
│  │ tailcore-proto       │  │ tailcore-bwe         │  │ tailcore-fec     │  │
│  │ • 帧/音频/控制模型    │  │ • 5G 抗抖动 Trendline│  │ • 自适应冗余策略 │  │
│  │ • 双通道输入路由      │  │ • 家宽平滑 Pacer     │  │ • ULPFEC / Flex  │  │
│  │ • 热更新码率/分辨率   │  │ • IDR 跨间隔切片发送 │  │ • Reed-Solomon   │  │
│  └──────────┬───────────┘  └──────────┬───────────┘  └────────┬─────────┘  │
│             └─────────────────────────┼───────────────────────┘            │
│                                       ▼                                    │
│  ┌────────────────────────────────┐   ┌─────────────────────────────────┐  │
│  │ Mode 1: tailcore-webrtc (一期) │   │ Mode 2: tailcore-native (预留)  │  │
│  │ • Sans-I/O str0m + dimpl DTLS  │   │ • 自定义 UDP + 64-bit SessionID │  │
│  │ • FlexFEC-03 / ULPFEC+RED      │   │ • reed-solomon-simd MDS FEC     │  │
│  │ • 大窗口 RTX + 双 DataChannel   │   │ • Wi-Fi↔5G 毫秒级无缝漫游       │  │
│  │ • ICE Restart + 音频最高优先    │   │ • 支持 HEVC 4:4:4 / 10-bit HDR  │  │
│  └───────────────▲────────────────┘   └────────────────▲────────────────┘  │
└──────────────────┼─────────────────────────────────────┼───────────────────┘
                   │                                     │
      桌面浏览器 (Chrome/Safari)                 自研原生客户端 (iOS / 未来桌面)
      iOS 原生 App (libwebrtc + tsnet)           (复用同一份 tailcore-native 接收核)
```

---

## 3. Cargo Workspace 与 Crate 拆分

建议在仓库根目录新建独立目录 `tailcore/`，不侵入上游目录结构：

```text
tailcore/
├── Cargo.toml                  # Workspace 定义 (resolver = "2")
├── cbindgen.toml               # 自动生成 include/tailcore.h
├── include/
│   └── tailcore.h              # 生成并受版本控制的 C11 头文件
└── crates/
    ├── tailcore-proto/         # 公共类型：编码帧、音频包、DataChannel 类型、动态配置、统计快照
    ├── tailcore-bwe/           # 5G / 家宽友好型拥塞控制、Token-Bucket Pacer、IDR 平滑器
    ├── tailcore-fec/           # 动态 FEC 控制器 + ULPFEC/RED + FlexFEC-03 + Reed-Solomon(MDS)
    ├── tailcore-webrtc/        # Mode 1：基于 str0m (Sans-I/O) + dimpl 的增强 WebRTC 发送引擎
    ├── tailcore-native/        # Mode 2（二期按需）：端到端共享的私有 UDP + RS-FEC 收发引擎
    ├── tailcore-ffi/           # C ABI 静态库导出（cdylib/staticlib），封装线程池、I/O 与 catch_unwind
    └── tailcore-sim/           # 确定性网络混沌测试框架（模拟 5G 抖动/家宽限速/突发丢包/切网）
```

### 3.1 核心 Crate 关键技术选型与设计要点

#### 1) `tailcore-webrtc`：为什么选 `str0m` + `dimpl`（而不是 `webrtc-rs`）
- **`str0m`（`v0.26.x`）是 Sans-I/O 架构**：内部不偷偷起 Tokio 运行时或隐藏线程，所有时钟推进（`handle_timeout`）、UDP 收发（`poll_output` / `handle_input`）都由 `tailcore-ffi` 的单会话高优先级 I/O 线程显式驱动，**与 TailRemote 现有的单线程低延迟 UDP I/O 模型完全一致**，避免 Tokio 调度抖动和额外锁竞争。
- **`dimpl`（`v0.9.x`）是纯 Rust、零 `unsafe` DTLS 1.2/1.3**：彻底移除 C 版对 Mbed TLS 3.6.4 / OpenSSL 3 的外部构建依赖，在 Apple Silicon macOS 与 Windows x64 MSVC 静态 CRT (`/MT`) 下都能一条 `cargo build` 直接编通。
- **为什么需要外挂 `tailcore-fec` 与 `tailcore-bwe`**：`str0m` 核心面向通用 SFU，未内置 FlexFEC-03 / ULPFEC 封包，且其默认拥塞控制针对通用会议场景。借助 Sans-I/O 边界，我们在 `tailcore-webrtc` 中接管：
  - SDP Offer 解析与 Answer 协商（保留并优先协商 `flexfec-03` 或 `red`+`ulpfec`，对不支持的旧客户端优雅回退至纯 NACK+RTX，100% 向下兼容原版 `web/`）；
  - RTP 封包后、SRTP 加密前的 FEC 保护组生成（或旁路 FlexFEC 独立 SSRC 流发送）；
  - 统一的发送队列调度器：**Audio（无 Pacing 最高优先） > SCTP 控制/键鼠 > NACK RTX > FEC 冗余包 > 常规视频分片**。

#### 2) `tailcore-bwe`：针对国内家宽 + 5G 弱网的 4 项硬改造
直接对标现有 C11 [`bwe.c`](../tailrtc/src/bwe.c) 与 [`tailrtc_media.c`](../tailrtc/src/tailrtc_media.c) 的实测问题：

| 痛点模块 | 现有 C11 `tailrtc` 行为 | `tailcore-bwe` 改进方案 |
| --- | --- | --- |
| **Pacer 突发控制** | 无过载时 `pacing_mult = 2.5`、`<15ms` 时 `clean_floor = 256 KiB`，且 `clean_lan && tx_mid_frame` 直接绕过 Pacer | 引入 `NetworkProfile`（`Lan` / `Wan` / `Cellular` 自适应识别）：公网/5G 下限制 `pacing_mult = 1.25~1.5`、`max_burst <= 16~24 KiB`，杜绝单帧瞬间冲爆家宽 30~50 Mbps 上行令牌桶 |
| **IDR 关键帧峰值** | 300KB 4K IDR 一次性塞进 Slab 并高速倾倒 | **IDR 子帧平滑切片**：大关键帧在 `1.5 ~ 2.5` 个帧周期内均匀 pacing 发送，并与编码器联动压低关键帧瞬时 QP 峰值 |
| **5G TDD 抖动抗误杀** | 固定 `BWE_OVERUSE_TIME_MS = 85ms`、`qdelay_ms > 95ms` 强制判过载 | 增加**抖动基线估计（RTT P10 vs P90 差值）**：动态抬高 Trendline 触发门槛与持续时间窗（抖动大时要求更长持续斜率才降码），区分“5G 无线帧调度抖动”与“真实持续排队拥塞” |
| **队头积压与丢帧** | Slab 固定 1024 槽，超时 120~180ms 清空整队并强制请求新 IDR（引发恶性循环） | 发送队列按 **帧边界** 组织 + RTX 历史窗口扩大至 `4096` 包（且按时间 1500ms 上限淘汰）；拥塞积压时优先丢弃过期非参考/旧 P 帧，**绝不因轻微排队清光整个队列去反复触发 4K IDR** |

#### 3) `tailcore-fec`：FEC + RTX 双保险自适应策略
- **Mode 1（WebRTC 标准兼容）**：
  - 优先协商 **FlexFEC-03（RFC 8627）**（独立 SSRC、灵活保护跨帧/单帧掩码、不改变主视频 RTP Payload 结构，对 `libwebrtc` / Chrome 友好）；
  - 若对端仅支持 RED+ULPFEC（如部分 Safari 版本），自动降级到 **RFC 5109 ULPFEC + RFC 2198 RED**；
  - 若对端均未声明，自动关闭 FEC（零破坏兼容）。
- **自适应冗余率控制器**：
  - **干净内网**（`RTT < 12ms && smoothed_loss < 0.2% && jitter < 5ms`）：冗余率 `0%`（零带宽浪费）；
  - **5G / 公网常规抖动**（`jitter > 15ms` 或出现零星 NACK）：开启基线 `8%~12%` 冗余，**IDR 关键帧与大运动帧额外加权至 `20%~25%`**；
  - **轻中度丢包**（`1% ~ 8%`）：按实测丢包率 × 1.5~2.0 动态跟踪，封顶 `30%`（防止 FEC 自身把瓶颈链路打满），并与目标视频编码码率联动扣减（`video_bps = total_bwe_bps * (1 - fec_overhead)`）；
  - **协同机制**：对已被 FEC 覆盖的包短延迟响应 NACK，避免收端同一帧同时触发大量冗余 RTX。

#### 4) `tailcore-native`（Mode 2 预留）：突破浏览器天花板的逃生舱
仅在 Mode 1 落地并实测后按需开启，不阻塞一期交付：
- **协议封装**：极简定长包头（`Magic + Version + 64-bit SessionID + Flags + FrameID + SliceIdx/Total + FECGroupID`），载荷使用 `reed-solomon-simd` 生成 `(K data + M parity)` 纠删码分片；
- **无缝切网漫游**：基于 `64-bit SessionID` + AEAD 认证，手机 Wi-Fi ↔ 5G 切换导致源 IP/端口变更时，Host 收到合法认证包即原子切换对端地址，**无需重握手、零断流**；
- **画质突破**：支持传递 `HEVC 4:4:4` 与 `10-bit HDR` 元数据（Host 侧编码器配合开启对应 Profile 即可）；
- **双向代码复用**：Host（macOS/Windows）与客户端（iOS/未来桌面 App）链接同一份 `tailcore-native` Rust crate，收发端 FEC 与拥塞状态机 100% 同源对齐。

---

## 4. C ABI 契约设计（`tailcore/include/tailcore.h`）

设计原则：**保持与现有 [`tailrtc.h`](../tailrtc/include/tailrtc.h) 高度同构（方便 Host 侧低成本切换），同时一次性补齐双通道、FEC 配置、动态流参数与详细诊断统计。**

```c
#ifndef TAILCORE_H
#define TAILCORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define TAILCORE_ABI_VERSION 1u

typedef struct tailcore_session_s tailcore_session_t;

typedef enum {
    TAILCORE_MODE_WEBRTC = 0,     /* Mode 1: 标准 WebRTC (浏览器 + iOS libwebrtc) */
    TAILCORE_MODE_NATIVE_FEC = 1  /* Mode 2: 私有 UDP + RS-FEC (预留) */
} tailcore_mode_t;

typedef enum {
    TAILCORE_CODEC_H264 = 0,
    TAILCORE_CODEC_H265 = 1
} tailcore_video_codec_t;

typedef enum {
    TAILCORE_FEC_OFF = 0,
    TAILCORE_FEC_AUTO = 1,        /* 优先 FlexFEC-03 -> ULPFEC+RED -> 自适应冗余 */
    TAILCORE_FEC_ULPFEC = 2,
    TAILCORE_FEC_FLEXFEC = 3,
    TAILCORE_FEC_REED_SOLOMON = 4 /* Mode 2 专用 */
} tailcore_fec_mode_t;

typedef enum {
    TAILCORE_DC_RELIABLE = 0,     /* "input"：按键、文本、剪贴板、控制 JSON */
    TAILCORE_DC_UNRELIABLE = 1    /* "mouse"：高频相对/绝对指针移动 (ordered=false, maxRetransmits=0) */
} tailcore_dc_kind_t;

typedef enum {
    TAILCORE_NET_AUTO = 0,
    TAILCORE_NET_LAN = 1,
    TAILCORE_NET_WAN = 2,
    TAILCORE_NET_CELLULAR = 3     /* 启用 5G 抗抖动 BWE 与保守突发 Pacing */
} tailcore_network_hint_t;

typedef struct tailcore_config_s {
    uint32_t abi_version;         /* 必须为 TAILCORE_ABI_VERSION */
    tailcore_mode_t mode;
    void *user_data;

    /* 生命周期与控制回调（均从独立 I/O 线程回调，严禁阻塞） */
    void (*on_connected)(void *user_data);
    void (*on_disconnected)(void *user_data, int reason_code);
    void (*on_request_keyframe)(void *user_data);
    void (*on_target_bitrate)(void *user_data, uint32_t video_bitrate_bps);
    void (*on_datachannel_open)(void *user_data, tailcore_dc_kind_t kind, const char *label);
    void (*on_datachannel_message)(void *user_data,
                                   tailcore_dc_kind_t kind,
                                   const uint8_t *data,
                                   size_t len,
                                   int is_binary);

    /* 传输参数 */
    uint32_t min_bitrate_bps;
    uint32_t max_bitrate_bps;
    uint16_t mtu;
    int tailscale_only;           /* 1 = 仅允许 100.64.0.0/10 与 fd7a:115c:a1e0::/48 */
    tailcore_fec_mode_t fec_mode;
    uint8_t fec_max_overhead_pct; /* 默认 25 (0..50) */
    tailcore_network_hint_t network_hint;
} tailcore_config_t;

typedef struct tailcore_video_frame_s {
    tailcore_video_codec_t codec;
    const uint8_t *data;
    size_t len;
    int is_avcc;                  /* 1 = 4-byte BE length-prefixed, 0 = Annex B */
    uint32_t rtp_timestamp_90khz;
    int is_keyframe;
    const uint8_t *vps; size_t vps_len;
    const uint8_t *sps; size_t sps_len;
    const uint8_t *pps; size_t pps_len;
} tailcore_video_frame_t;

typedef struct tailcore_stream_profile_s {
    uint32_t min_bitrate_bps;     /* 0 表示保持当前 */
    uint32_t max_bitrate_bps;     /* 0 表示保持当前 */
    uint16_t target_fps;          /* 0 表示保持当前 */
    tailcore_fec_mode_t fec_mode;
    uint8_t fec_max_overhead_pct;
    tailcore_network_hint_t network_hint;
} tailcore_stream_profile_t;

typedef struct tailcore_stats_s {
    int connected;
    int ice_connected;
    int dtls_connected;
    tailcore_mode_t active_mode;
    tailcore_video_codec_t negotiated_codec;
    tailcore_fec_mode_t negotiated_fec;

    uint64_t packets_sent;
    uint64_t bytes_sent;
    uint64_t frames_sent;
    uint64_t keyframes_sent;
    uint64_t fec_packets_sent;
    uint64_t fec_bytes_sent;
    uint64_t retransmitted_packets_sent;
    uint64_t dropped_frames;
    uint64_t pli_count;
    uint64_t nack_count;
    uint64_t audio_packets_sent;

    double rtt_ms;
    double jitter_ms;
    double qdelay_ms;
    double pacer_delay_ms;
    uint32_t target_video_bitrate_bps;
    uint32_t estimated_link_bitrate_bps;
    uint8_t active_fec_overhead_pct;
    uint8_t negotiated_video_pt;
    uint8_t negotiated_rtx_pt;
    uint8_t negotiated_fec_pt;
    uint8_t negotiated_audio_pt;
    int audio_enabled;
    int sctp_connected;
    char negotiated_fmtp[128];
} tailcore_stats_t;

/* 会话生命周期 */
tailcore_session_t *tailcore_create(const tailcore_config_t *config);
void tailcore_destroy(tailcore_session_t *s);
void tailcore_set_preferred_codec(tailcore_session_t *s, const char *codec);
void tailcore_set_tailscale_only(tailcore_session_t *s, int enabled);
uint16_t tailcore_local_port(const tailcore_session_t *s);

/* SDP 协商与 ICE Restart / 音频重协商 */
int tailcore_handle_offer(tailcore_session_t *s,
                          const char *offer_sdp,
                          const char *const *host_ips,
                          size_t host_ip_count,
                          char *answer_buf,
                          size_t answer_cap);

int tailcore_renegotiate_offer(tailcore_session_t *s,
                               const char *offer_sdp,
                               const char *const *host_ips,
                               size_t host_ip_count,
                               char *answer_buf,
                               size_t answer_cap);

/* 运行时动态热调整（无需断连重建，线程安全） */
int tailcore_update_profile(tailcore_session_t *s, const tailcore_stream_profile_t *profile);

/* 热路径媒体与控制发送（线程安全） */
int tailcore_send_video_frame(tailcore_session_t *s, const tailcore_video_frame_t *frame);
int tailcore_send_audio_packet(tailcore_session_t *s,
                               const uint8_t *opus_data,
                               size_t len,
                               uint32_t rtp_ts_48khz);
int tailcore_send_datachannel(tailcore_session_t *s,
                              tailcore_dc_kind_t kind,
                              const uint8_t *data,
                              size_t len,
                              int is_binary);

/* 诊断与状态 */
void tailcore_get_stats(const tailcore_session_t *s, tailcore_stats_t *out);

#ifdef __cplusplus
}
#endif

#endif /* TAILCORE_H */
```

### 4.1 FFI 安全与并发契约
- **零 Panic 跨界**：`tailcore-ffi` 所有 `extern "C"` 函数统一经 `std::panic::catch_unwind` 包裹，异常转为负错误码并记录日志，不触发进程 UB；
- **严格回调去耦**：`tailcore_destroy()` 必须在 join 停止内部 I/O 线程并返回后才释放句柄，保证销毁返回后绝不再触发任何 `user_data` 回调（消除野指针竞态）；
- **零额外拷贝热路径**：`tailcore_send_video_frame` 在调用线程内完成 NAL 切分与 RTP 预组装并一次性入队，调用返回即可安全复用/释放 `frame->data`。

---

## 5. 跨平台构建集成与 A/B 切换方案

### 5.1 macOS Host 集成（[`macos/Package.swift`](../macos/Package.swift) & [`macos/build.sh`](../macos/build.sh)）
1. **构建产物**：
   ```bash
   cargo build --manifest-path tailcore/Cargo.toml --release --target aarch64-apple-darwin -p tailcore-ffi
   # 产物：tailcore/target/aarch64-apple-darwin/release/libtailcore_ffi.a
   ```
2. **SwiftPM 接入方式**：
   - 新增薄 C 头文件模块 `CTailCore`（包含 `tailcore/include/tailcore.h` + `module.modulemap`），`linkerSettings` 链接 `libtailcore_ffi.a` 及系统框架 `Security`、`SystemConfiguration`、`CoreFoundation`；
   - 在 [`MediaTransportBackend.swift`](../macos/Sources/TailRemote/Media/MediaTransportBackend.swift) 的 `MediaTransportBackendKind` 增加 `case tailcore = "tailcore"`，新增 `TailCoreBackend.swift` 实现同一套 `MediaTransportSession` 协议；
   - 运行时可通过环境变量 `TAILREMOTE_MEDIA_BACKEND=tailcore` 与原版 `tailrtc` 一键 A/B 切换，并直接复用 `macos/Tests/MediaTransportTests/` 的完整黑盒接收端测试套件（含 `UDPImpairmentProxy` 丢包/限速压测）做量化验收！
3. **链接参数注意事项**：
   - `macos/build.sh` 在 `--release` 下启用了大量极限体积裁剪标志（`-flto=thin`、`-no_eh_labels`、`-no_compact_unwind`）。链接 Rust 静态库时，`tailcore-ffi` 的 Cargo release profile 建议设 `panic = "abort"`、`lto = "thin"`、`strip = "symbols"`，并避免对 Rust 产物强制叠加冲突的 Clang `-flto=thin` 对象格式。

### 5.2 Windows Host 集成（[`windows/CMakeLists.txt`](../windows/CMakeLists.txt) & [`windows/build.ps1`](../windows/build.ps1)）
1. **关键避坑：静态 CRT 一致性（`/MT`）**
   - 注意 [`windows/CMakeLists.txt`](../windows/CMakeLists.txt#L18) 强制使用了 `set(CMAKE_MSVC_RUNTIME_LIBRARY MultiThreaded)`（即 `/MT` 静态 CRT）且禁用了 C++ 异常（`/EHs-c-`）。
   - 编译 Windows 侧 `tailcore_ffi.lib` 时**必须**开启静态 CRT，否则 MSVC 链接器会报 `LNK2038` 运行库不匹配：
     ```powershell
     $env:RUSTFLAGS = "-C target-feature=+crt-static"
     cargo build --manifest-path tailcore/Cargo.toml --release --target x86_64-pc-windows-msvc -p tailcore-ffi
     ```
2. **CMake 条件切换**：
   - 在 `windows/CMakeLists.txt` 增加 `option(TAILREMOTE_USE_TAILCORE_RS "Use Rust tailcore engine" OFF)`；
   - 开启时将 `rtc` target 的链接库由 `tailrtc` 切换为 `tailcore_ffi.lib` + `ws2_32 bcrypt ntdll userenv advapi32`，并在 `windows/host/rtc/Session.cpp` 通过条件编译宏（或统一薄封装层）调用 `tailcore_*`；
   - `media`（WGC/DXGI/Encoder）、`host`（Service/VDD/TailHTTP）、`panel` 全部零改动。

### 5.3 上游同步策略
- `tailcore/`、`ios/`、`docs/DESIGN_TAILCORE_RS.md` 均位于上游不存在的独立目录；
- `macos/` 与 `windows/` 中对 `tailcore` 的引用全部通过独立后端文件 + 构建选项开关隔离，日常执行 `git fetch upstream && git merge upstream/main` 几乎零冲突。

---

## 6. 渐进式实施路线与量化验收标准

| 阶段 | 状态 | 核心交付 | 关键验收指标 |
| --- | --- | --- | --- |
| **Phase 1** | ✅ 已完成 | iOS 端淘汰 `pion/webrtc/v4`，迁移至 Google `libwebrtc` (`WebRTC.xcframework`) + `tsnet` 本机透明 UDP 转发桥 + VideoToolbox HEVC 自定义 `RTCVideoDecoder` | 5G + 代理常开直连 Win 4K60 HEVC & Mac 零卡死、零花屏；iOS Go `-race` + Simulator E2E 自动化自测全绿 |
| **Phase 2A（Rust 核 Mode 1）** | ✅ 已完成 | 落地 `tailcore-proto / bwe / fec / webrtc / ffi / sim`（零分叉 `str0m 0.26.0`）；接通 macOS（含 Release 版一键切换）与 Windows (`build.ps1 -TailCore`)；实现真实线级 RFC 2198 RED + RFC 5109 ULPFEC 与 RFC 3550 RR 丢包追踪 | `cargo test` 22/22 PASS；真 `libwebrtc` M158 `MediaTransportTests` 14/14 PASS（4% 丢包+80ms RTT 0 PLI；零 RTX 下 6/6 单包 0ms 字节级 FEC 修复）；`tailrtc/` 保持 100% 零改动 |
| **Phase 2B（控制面与边界增强）** | ✅ 已完成（待真机压测） | 双 DataChannel 真正解耦（`mouse` 不可靠通道优先发送）；macOS/Windows/iOS 端到端会话内 ICE Restart（`/renegotiate` + 404 回退 `/audio`）；三端 `/stream` 零黑屏热调 `maxWidth`/`maxHeight` 与码率/FPS；iOS 诊断面板实时透出主机引擎与 FEC 统计 | `test12`（双 DC 隔离+热更新）& `test13`（会话内 ICE Restart）PASS；iOS 中转↔直连自动原地升降分辨率无黑屏重连 |
| **Phase 3（按需启用 Mode 2）** | ⏸️ 按需待命 | 仅当 Mode 1 真机实测在突发连续丢包 / 4:4:4 清晰度 / 无缝漫游上仍不满足要求时，启用 `tailcore-native`（UDP + `reed-solomon-simd` + Connection ID 漫游） | 浏览器自动走 Mode 1，自研客户端自动协商 Mode 2，切网丢帧 < 100ms、支持 4:4:4/10-bit |
