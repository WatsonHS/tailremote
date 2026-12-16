#pragma once
#include "media/CapturePolicy.h"
#include "Input.h"
#include "Loopback.h"
#include "RtcMedia.h"
#ifdef TAILREMOTE_USE_TAILCORE_RS
#include <tailcore.h>
#else
#include <tailrtc.h>
#endif
#include <atomic>
#include <chrono>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <utility>

namespace tv {
struct Rtc {
    Rtc();
    ~Rtc();
    Rtc(const Rtc&) = delete;
    Rtc& operator=(const Rtc&) = delete;
    void startHevcProbe();
    bool hevcSupported() const { return hevc_.load(std::memory_order_acquire); }
    bool ensureHevcSupported();
private:
    std::atomic_bool hevc_{false};
    std::atomic_bool probeStarted_{false};
    std::thread probeThread_;
};

struct SessionDiag {
    std::string connectionState;
    std::string iceState;
    std::string encoder;
    std::string capture;
    std::string colorConvert;
    std::string error;
    std::string transportBackend;
    int width = 0;
    int height = 0;
    int fps = 0;
    int framesEncoded = 0;
    int fecOverheadPct = 0;
    uint64_t fecPacketsSent = 0;
    uint64_t connectedAtMs = 0;
};

class Session {
public:
    Session(Rtc&, Display, int fps, int maxBitrate, bool showCursor = false);
    ~Session();
#ifdef TAILREMOTE_USE_TAILCORE_RS
    bool valid() const { return !closed_.load(std::memory_order_acquire); }
#else
    bool valid() const { return transport_ != nullptr; }
#endif

    bool updateStream(std::optional<int> fps, std::optional<int> maxBitrate,
                      std::optional<bool> showCursor = std::nullopt, std::string* err = nullptr,
                      std::optional<std::pair<int, int>> maxSize = std::nullopt);
    bool switchDisplay(Display display, std::optional<int> fps, std::optional<int> maxBitrate,
                       std::optional<bool> showCursor = std::nullopt,
                       std::optional<std::string> expectedDisplayId = std::nullopt);
    std::string currentDisplayId() const;
    bool answer(const std::string& offer, const std::string& ip, bool audio,
                std::string& sdpOut, std::string& errOut,
                const std::string& codec = "", const std::string& preferredCodec = "",
                bool direct = false, int hevcLevel = 0, int maxWidth = 0, int maxHeight = 0);
    std::shared_ptr<StreamStats> stats = std::make_shared<StreamStats>();
    SessionDiag diagnostics() const;
    bool expired() const;
    void displayChanged();
    void sendMessage(const std::string& text);

private:
    static void onConnectedCb(void* ud);
#ifdef TAILREMOTE_USE_TAILCORE_RS
    static void onDisconnectedCb(void* ud, int reason);
    static void onRequestKeyframeCb(void* ud);
    static void onTargetBitrateCb(void* ud, uint64_t bps, uint32_t fecOverheadPct);
    static void onDataChannelOpenCb(void* ud, const char* label);
    static void onDataChannelMessageCb(void* ud, const char* label, const uint8_t* data, size_t len, int isBinary);
#else
    static void onDisconnectedCb(void* ud);
    static void onRequestKeyframeCb(void* ud);
    static void onTargetBitrateCb(void* ud, uint32_t bps);
    static void onDataChannelOpenCb(void* ud, const char* label);
    static void onDataChannelMessageCb(void* ud, const uint8_t* data, size_t len);
#endif

    void configureStream(int fps, int maxBitrate);
    void startVideoLocked(VideoCodec codec, H264Profile h264Profile, CaptureFitPolicy fitPolicy);
    void syncAudioLocked(bool wantAudio);

    Rtc& rtc_;
    Display display_;
    Input input_;
#ifdef TAILREMOTE_USE_TAILCORE_RS
    tailcore_session_t* transport_ = nullptr;
    tailcore_codec_t negotiatedCodec_ = TAILCORE_CODEC_H264;
    bool pacerStarted_ = false;
#else
    tailrtc_t* transport_ = nullptr;
    tailrtc_video_codec_t negotiatedCodec_ = TAILRTC_CODEC_H264;
#endif
    CaptureFitPolicy fitPolicy_{};
    std::unique_ptr<VideoPipeline> video_;
    Loopback loopback_;

    int fps_, maxBitrate_, startBitrate_;
    std::atomic_bool offered_{false};
    bool rateConfigured_ = false;
    std::string remoteIceUfrag_;
    std::string remoteIcePwd_;
    std::chrono::steady_clock::time_point created_ = std::chrono::steady_clock::now();
    std::atomic_bool connected_{false};
    std::atomic_bool closed_{false};
    std::atomic_bool dcOpen_{false};
    std::atomic<uint64_t> connectedAtMs_{0};
    std::atomic<uint64_t> lastKeyframeReqMs_{0};
    std::atomic<uint64_t> lastSasReqMs_{0};
    std::atomic<uint64_t> peerEventCount_{0};
    bool timerPeriodActive_ = false;
    std::atomic<int> maxBitrateAtomic_{25000000};
    std::atomic<int> lastTargetBitrate_{4000000};
    mutable std::mutex negotiation_;
    std::mutex videoMutex_;
    mutable std::mutex displayIdMutex_;
    mutable std::mutex livenessMutex_;
    mutable ActiveStreamLivenessState liveness_;
    std::string displayId_;
};
} // namespace tv
