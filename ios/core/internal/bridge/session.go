package bridge

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/interceptor"
	"github.com/pion/interceptor/pkg/twcc"
	"github.com/pion/logging"
	"github.com/pion/rtcp"
	"github.com/pion/rtp"
	"github.com/pion/transport/v5/packetio"
	"github.com/pion/webrtc/v4"
)

const (
	srtpRTPBufferBytes  = 4 << 20 // 4 MiB (~3,200 packets) vs Pion's 1 MB default
	srtpRTCPBufferBytes = 1 << 20
	srtpReplayWindow    = 2048    // vs Pion's 64-packet default
	maxNACKSeqsPerRTCP  = 48      // matches TailRTC's rtx_max_pkts cap
	pliCooldownMillis   = 1200    // prevents 600ms back-to-back 4K IDR bursts during congestion
)

type rttSample struct {
	at    time.Time
	rttMs float64
}

type pionLoggerFactory struct {
	session *Session
}

func (f *pionLoggerFactory) NewLogger(scope string) logging.LeveledLogger {
	return &pionScopeLogger{session: f.session, scope: scope}
}

type pionScopeLogger struct {
	session *Session
	scope   string
}

func (l *pionScopeLogger) Trace(string)          {}
func (l *pionScopeLogger) Tracef(string, ...any) {}
func (l *pionScopeLogger) Debug(string)          {}
func (l *pionScopeLogger) Debugf(string, ...any) {}
func (l *pionScopeLogger) Info(msg string)       { l.handle("info", msg) }
func (l *pionScopeLogger) Infof(format string, args ...any) {
	if l.scope == "srtp" || l.scope == "mux" {
		l.handle("info", fmt.Sprintf(format, args...))
	}
}
func (l *pionScopeLogger) Warn(msg string)                  { l.handle("warn", msg) }
func (l *pionScopeLogger) Warnf(format string, args ...any) { l.handle("warn", fmt.Sprintf(format, args...)) }
func (l *pionScopeLogger) Error(msg string)                 { l.handle("error", msg) }
func (l *pionScopeLogger) Errorf(format string, args ...any) {
	l.handle("error", fmt.Sprintf(format, args...))
}

func (l *pionScopeLogger) handle(level, msg string) {
	if l.session == nil {
		return
	}
	if level == "info" {
		if l.scope == "srtp" {
			l.session.srtpDecryptErrs.Add(1)
		} else if l.scope == "mux" && strings.Contains(msg, "full") {
			l.session.pionWarns.Add(1)
		} else {
			return
		}
	} else {
		l.session.pionWarns.Add(1)
	}
	l.session.logPionThrottled(l.scope, level, msg)
}

// countedPacketBuffer wraps packetio.Buffer with a larger limit and counts any ErrFull drops
// while preserving full ReadWithAttributes / WriteWithAttributes / SetReadDeadline support.
type countedPacketBuffer struct {
	*packetio.Buffer
	drops *atomic.Uint64
}

func (b *countedPacketBuffer) Read(buf []byte) (int, error) {
	n, _, err := b.Buffer.Read(buf, nil)
	return n, err
}

func (b *countedPacketBuffer) Write(buf []byte) (int, error) {
	n, err := b.Buffer.Write(buf, nil)
	if errors.Is(err, packetio.ErrFull) && b.drops != nil {
		b.drops.Add(1)
	}
	return n, err
}

func (b *countedPacketBuffer) ReadWithAttributes(buf []byte, attrs packetio.Attributes) (int, packetio.Attributes, error) {
	return b.Buffer.Read(buf, attrs)
}

func (b *countedPacketBuffer) WriteWithAttributes(buf []byte, attrs packetio.Attributes) (int, error) {
	n, err := b.Buffer.Write(buf, attrs)
	if errors.Is(err, packetio.ErrFull) && b.drops != nil {
		b.drops.Add(1)
	}
	return n, err
}

type SessionConfig struct {
	HostURL         string `json:"hostURL"`
	DisplayID       string `json:"displayID"`
	FPS             int    `json:"fps"`
	Audio           bool   `json:"audio"`
	ShowCursor      bool   `json:"showCursor"`
	Codec           string `json:"codec"`           // "auto", "H265", "H264"
	MaxBitrateMbps  int    `json:"maxBitrateMbps"`  // 0 = default, 3 = data saver
	MaxWidth        int    `json:"maxWidth"`        // e.g. 3840
	MaxHeight       int    `json:"maxHeight"`       // e.g. 2160
	AutoResolution  bool   `json:"autoResolution"`  // pick 4K on live P2P vs 1920x1200 on live relay
	SwitchDirection bool   `json:"switchDirection"` // override reverse-control warning
}

type SessionStateEvent struct {
	State     string `json:"state"` // connecting, connected, disconnected, failed, closed
	SessionID string `json:"sessionID,omitempty"`
	Codec     string `json:"codec,omitempty"`
	Error     string `json:"error,omitempty"`
	ErrorCode string `json:"errorCode,omitempty"`
}

type SessionStats struct {
	Codec             string  `json:"codec"`
	FPS               float64 `json:"fps"`
	BitrateKbps       float64 `json:"bitrateKbps"`
	FramesReceived    uint64  `json:"framesReceived"`
	PacketsLost       uint64  `json:"packetsLost"`
	RTXRecovered      uint64  `json:"rtxRecovered"`
	KeyframesReceived uint64  `json:"keyframesReceived"`
	Direct            bool    `json:"direct"`
	NetworkPath       string  `json:"networkPath"` // "direct", "relay:sfo", ""
	Endpoint          string  `json:"endpoint,omitempty"`
	RTTMs             float64 `json:"rttMs"`
	ICEState          string  `json:"iceState"`
	ConnState         string  `json:"connState"`
}

type SessionCallbacks struct {
	OnState      func(ev SessionStateEvent)
	OnStats      func(stats SessionStats)
	OnControl    func(rawJSON string)
	OnVideoFrame func(codec int, data []byte, ptsMicros int64, isKeyframe bool)
	OnAudioFrame func(opusPayload []byte, ptsMicros int64)
	OnLog        func(line string)
}

type Session struct {
	node      *Node
	callbacks SessionCallbacks

	mu          sync.Mutex
	pc          *webrtc.PeerConnection
	inputDC     *webrtc.DataChannel
	mouseDC     *webrtc.DataChannel
	hostBaseURL string
	sessionID   string
	cancel      context.CancelFunc
	videoDepkt  *VideoDepacketizer
	videoSSRC   atomic.Uint32
	negotiated  atomic.Value // string ("H265" / "H264")

	pointerSeq     atomic.Uint32
	lastPLIMillis  atomic.Int64
	videoReadySent atomic.Bool

	// Metrics
	framesTotal     atomic.Uint64
	bytesTotal      atomic.Uint64
	packetsLost     atomic.Uint64
	rtxRecovered    atomic.Uint64
	lateRTX         atomic.Uint64
	srtpBufDrops    atomic.Uint64
	srtpDecryptErrs atomic.Uint64
	udpQueueDrops   atomic.Uint64
	pionWarns       atomic.Uint64
	keyframesTotal  atomic.Uint64
	videoFrames1    atomic.Uint64
	videoBytes1     atomic.Uint64
	lossLogMu       sync.Mutex
	lastLossLogAt   time.Time
	suppLossPkts    uint64
	suppLossEvents  uint64
	pionLogMu       sync.Mutex
	lastPionLogAt   time.Time
	pathMu          sync.Mutex
	lastPath        *PeerPathInfo
	rttHistory      []rttSample
}

func NewSession(node *Node, cb SessionCallbacks) *Session {
	s := &Session{
		node:      node,
		callbacks: cb,
	}
	s.negotiated.Store("")
	return s
}

func (s *Session) logf(format string, args ...any) {
	if s.callbacks.OnLog != nil {
		s.callbacks.OnLog(fmt.Sprintf(format, args...))
	}
}

func (s *Session) emitState(ev SessionStateEvent) {
	if s.callbacks.OnState != nil {
		s.callbacks.OnState(ev)
	}
}

func (s *Session) Connect(cfg SessionConfig) error {
	s.Disconnect()

	srv := s.node.Server()
	if srv == nil {
		return errors.New("tailscale node is not running")
	}
	v4, v6 := srv.TailscaleIPs()
	if !v4.IsValid() && !v6.IsValid() {
		return errors.New("tailscale node has no tailnet IP yet; finish login first")
	}

	baseURL, err := s.node.NormalizeHostURL(cfg.HostURL)
	if err != nil {
		return err
	}

	httpClient, err := s.node.HTTPClient(false)
	if err != nil {
		return err
	}

	if cfg.FPS <= 0 {
		cfg.FPS = 60
	}
	if cfg.MaxWidth <= 0 {
		cfg.MaxWidth = 3840
	}
	if cfg.MaxHeight <= 0 {
		cfg.MaxHeight = 2160
	}

	// Probe live Tailscale path BEFORE sending /api/offer so AutoResolution and Auto bitrate
	// always use real-time P2P vs Relay state (never stale host-list cache after switching Wi-Fi <-> 5G).
	liveProbeCtx, liveProbeCancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	initialPath, probeErr := s.node.ProbePeerPath(liveProbeCtx, baseURL)
	liveProbeCancel()
	if probeErr == nil && initialPath != nil {
		s.pathMu.Lock()
		s.lastPath = initialPath
		s.pathMu.Unlock()
		isRelay := !initialPath.Direct && strings.HasPrefix(initialPath.NetworkPath, "relay:")
		if cfg.AutoResolution {
			if isRelay {
				cfg.MaxWidth = 1920
				cfg.MaxHeight = 1200
				if cfg.FPS > 60 {
					cfg.FPS = 60
				}
			} else if initialPath.Direct {
				cfg.MaxWidth = 3840
				cfg.MaxHeight = 2160
			}
		}
		// Smart Auto bitrate cap when caller left MaxBitrateMbps == 0:
		// - Relay: 8 Mbps
		// - Direct WAN / 5G (RTT >= 12ms): 20 Mbps (crisp 4K60 HEVC while keeping TailRTC's
		//   2.5x pacer bursts safely within residential 30-50 Mbps uplinks and 5G NR jitter budgets)
		// - Direct LAN (RTT < 12ms): uncapped (host default 50 Mbps)
		if cfg.MaxBitrateMbps == 0 {
			if isRelay {
				cfg.MaxBitrateMbps = 8
			} else if initialPath.Direct {
				if initialPath.RTTMs >= 12.0 {
					cfg.MaxBitrateMbps = 20
				} else if initialPath.RTTMs <= 0 {
					cfg.MaxBitrateMbps = 25
				}
			}
		}
		if isRelay {
			s.logf("[session] live path is %s (%.0fms) -> %dx%d@%dfps cap=%dMbps",
				initialPath.NetworkPath, initialPath.RTTMs, cfg.MaxWidth, cfg.MaxHeight, cfg.FPS, cfg.MaxBitrateMbps)
		} else if initialPath.Direct {
			s.logf("[session] live path is Direct P2P (%s, %.0fms) -> %dx%d@%dfps cap=%dMbps",
				initialPath.Endpoint, initialPath.RTTMs, cfg.MaxWidth, cfg.MaxHeight, cfg.FPS, cfg.MaxBitrateMbps)
		}
	}

	s.emitState(SessionStateEvent{State: "connecting"})

	// Resolve displayID automatically if caller omitted it.
	if strings.TrimSpace(cfg.DisplayID) == "" {
		stCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		hs, err := fetchHostStatusWithClient(stCtx, httpClient, baseURL)
		cancel()
		if err != nil {
			s.emitState(SessionStateEvent{State: "failed", Error: err.Error()})
			return err
		}
		for _, d := range hs.Displays {
			if d.Primary {
				cfg.DisplayID = d.ID
				break
			}
		}
		if cfg.DisplayID == "" && len(hs.Displays) > 0 {
			cfg.DisplayID = hs.Displays[0].ID
		}
		if cfg.DisplayID == "" {
			err := errors.New("remote host reported no available displays")
			s.emitState(SessionStateEvent{State: "failed", Error: err.Error()})
			return err
		}
	}

	// Configure MediaEngine with HEVC (H.265 Main Level 5.1), H.264 High Level 5.2, and Opus.
	mediaEngine := &webrtc.MediaEngine{}
	rtcpFeedback := []webrtc.RTCPFeedback{
		{Type: "nack"},
		{Type: "nack", Parameter: "pli"},
		{Type: "ccm", Parameter: "fir"},
		{Type: "transport-cc"},
	}

	h265Codec := webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:     webrtc.MimeTypeH265,
			ClockRate:    90000,
			SDPFmtpLine:  "profile-id=1;tier-flag=0;level-id=153;tx-mode=SRST",
			RTCPFeedback: rtcpFeedback,
		},
		PayloadType: 98,
	}
	h265RTX := webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeRTX,
			ClockRate:   90000,
			SDPFmtpLine: "apt=98",
		},
		PayloadType: 99,
	}
	h264Codec := webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:     webrtc.MimeTypeH264,
			ClockRate:    90000,
			SDPFmtpLine:  "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640034",
			RTCPFeedback: rtcpFeedback,
		},
		PayloadType: 96,
	}
	h264RTX := webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeRTX,
			ClockRate:   90000,
			SDPFmtpLine: "apt=96",
		},
		PayloadType: 97,
	}
	opusCodec := webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeOpus,
			ClockRate:   48000,
			Channels:    2,
			SDPFmtpLine: "minptime=10;useinbandfec=1",
		},
		PayloadType: 111,
	}

	codecPref := strings.ToUpper(strings.TrimSpace(cfg.Codec))
	if codecPref == "" {
		codecPref = "AUTO"
	}

	if codecPref == "H264" {
		if err := mediaEngine.RegisterCodec(h264Codec, webrtc.RTPCodecTypeVideo); err != nil {
			return err
		}
		if err := mediaEngine.RegisterCodec(h264RTX, webrtc.RTPCodecTypeVideo); err != nil {
			return err
		}
		if err := mediaEngine.RegisterCodec(h265Codec, webrtc.RTPCodecTypeVideo); err != nil {
			return err
		}
		if err := mediaEngine.RegisterCodec(h265RTX, webrtc.RTPCodecTypeVideo); err != nil {
			return err
		}
	} else {
		if err := mediaEngine.RegisterCodec(h265Codec, webrtc.RTPCodecTypeVideo); err != nil {
			return err
		}
		if err := mediaEngine.RegisterCodec(h265RTX, webrtc.RTPCodecTypeVideo); err != nil {
			return err
		}
		if err := mediaEngine.RegisterCodec(h264Codec, webrtc.RTPCodecTypeVideo); err != nil {
			return err
		}
		if err := mediaEngine.RegisterCodec(h264RTX, webrtc.RTPCodecTypeVideo); err != nil {
			return err
		}
	}
	if err := mediaEngine.RegisterCodec(opusCodec, webrtc.RTPCodecTypeAudio); err != nil {
		return err
	}

	interceptorReg := &interceptor.Registry{}
	// Register standard RTCP reports + stats + fast 25ms TWCC feedback, while deliberately
	// omitting Pion's default nack.GeneratorInterceptor: in Pion v4, RTX repair packets bypass
	// the primary stream interceptor, causing Pion's default NACK generator to spam duplicate
	// NACKs forever for already-recovered packets. Instead, Session drives RTX-aware NACKs
	// directly from VideoDepacketizer.MissingSeqs() after merging primary + RTX packets.
	if err := webrtc.ConfigureRTCPReports(interceptorReg); err != nil {
		return err
	}
	if err := webrtc.ConfigureSimulcastExtensionHeaders(mediaEngine); err != nil {
		return err
	}
	if err := webrtc.ConfigureStatsInterceptor(interceptorReg); err != nil {
		return err
	}
	if err := webrtc.ConfigureTWCCSenderWithOptions(
		mediaEngine,
		interceptorReg,
		twcc.SendInterval(25*time.Millisecond),
	); err != nil {
		return err
	}

	// Bind pion/ice exclusively onto tsnet userspace UDP sockets with enlarged SRTP buffers
	// and a 2048-packet SRTP replay window so 4K keyframe bursts never overflow Pion's 1MB
	// SRTP queue or fail the default 64-packet replay window.
	tsTransport := NewTSNetTransport(srv)
	tsTransport.SetDropCounter(&s.udpQueueDrops)
	settingEngine := webrtc.SettingEngine{}
	settingEngine.SetNet(tsTransport)
	settingEngine.SetNetworkTypes([]webrtc.NetworkType{
		webrtc.NetworkTypeUDP4,
		webrtc.NetworkTypeUDP6,
	})
	settingEngine.SetIncludeLoopbackCandidate(false)
	settingEngine.SetICETimeouts(6*time.Second, 12*time.Second, 2*time.Second)
	settingEngine.SetReceiveMTU(2048)
	settingEngine.SetSRTPReplayProtectionWindow(srtpReplayWindow)
	settingEngine.LoggerFactory = &pionLoggerFactory{session: s}
	settingEngine.BufferFactory = func(packetType packetio.BufferPacketType, ssrc uint32) io.ReadWriteCloser {
		buf := packetio.NewBuffer()
		if packetType == packetio.RTPBufferPacket {
			buf.SetLimitSize(srtpRTPBufferBytes)
			return &countedPacketBuffer{Buffer: buf, drops: &s.srtpBufDrops}
		}
		buf.SetLimitSize(srtpRTCPBufferBytes)
		return &countedPacketBuffer{Buffer: buf}
	}

	api := webrtc.NewAPI(
		webrtc.WithMediaEngine(mediaEngine),
		webrtc.WithInterceptorRegistry(interceptorReg),
		webrtc.WithSettingEngine(settingEngine),
	)

	pc, err := api.NewPeerConnection(webrtc.Configuration{
		ICEServers: []webrtc.ICEServer{},
	})
	if err != nil {
		s.emitState(SessionStateEvent{State: "failed", Error: err.Error()})
		return err
	}

	sessCtx, sessCancel := context.WithCancel(context.Background())

	// Create TailRemote's two DataChannels: reliable "input" and unordered unreliable "mouse".
	inputDC, err := pc.CreateDataChannel("input", nil)
	if err != nil {
		sessCancel()
		_ = pc.Close()
		return err
	}
	orderedFalse := false
	maxRetransmitsZero := uint16(0)
	mouseDC, err := pc.CreateDataChannel("mouse", &webrtc.DataChannelInit{
		Ordered:        &orderedFalse,
		MaxRetransmits: &maxRetransmitsZero,
	})
	if err != nil {
		sessCancel()
		_ = pc.Close()
		return err
	}

	videoTr, err := pc.AddTransceiverFromKind(webrtc.RTPCodecTypeVideo, webrtc.RTPTransceiverInit{
		Direction: webrtc.RTPTransceiverDirectionRecvonly,
	})
	if err != nil {
		sessCancel()
		_ = pc.Close()
		return err
	}
	if codecPref == "H264" {
		_ = videoTr.SetCodecPreferences([]webrtc.RTPCodecParameters{h264Codec, h264RTX, h265Codec, h265RTX})
	} else {
		_ = videoTr.SetCodecPreferences([]webrtc.RTPCodecParameters{h265Codec, h265RTX, h264Codec, h264RTX})
	}

	if cfg.Audio {
		if _, err := pc.AddTransceiverFromKind(webrtc.RTPCodecTypeAudio, webrtc.RTPTransceiverInit{
			Direction: webrtc.RTPTransceiverDirectionRecvonly,
		}); err != nil {
			sessCancel()
			_ = pc.Close()
			return err
		}
	}

	s.mu.Lock()
	s.pc = pc
	s.inputDC = inputDC
	s.mouseDC = mouseDC
	s.hostBaseURL = baseURL
	s.cancel = sessCancel
	s.videoDepkt = nil
	s.videoReadySent.Store(false)
	s.videoSSRC.Store(0)
	s.framesTotal.Store(0)
	s.bytesTotal.Store(0)
	s.packetsLost.Store(0)
	s.rtxRecovered.Store(0)
	s.lateRTX.Store(0)
	s.srtpBufDrops.Store(0)
	s.srtpDecryptErrs.Store(0)
	s.udpQueueDrops.Store(0)
	s.pionWarns.Store(0)
	s.keyframesTotal.Store(0)
	s.videoFrames1.Store(0)
	s.videoBytes1.Store(0)
	s.lossLogMu.Lock()
	s.lastLossLogAt = time.Time{}
	s.suppLossPkts = 0
	s.suppLossEvents = 0
	s.lossLogMu.Unlock()
	s.pionLogMu.Lock()
	s.lastPionLogAt = time.Time{}
	s.pionLogMu.Unlock()
	s.pathMu.Lock()
	s.lastPath = initialPath
	s.rttHistory = nil
	if initialPath != nil && initialPath.RTTMs > 0 {
		s.rttHistory = []rttSample{{at: time.Now(), rttMs: initialPath.RTTMs}}
	}
	s.pathMu.Unlock()
	s.mu.Unlock()

	s.attachHandlers(sessCtx, pc, inputDC)

	offer, err := pc.CreateOffer(nil)
	if err != nil {
		s.Disconnect()
		s.emitState(SessionStateEvent{State: "failed", Error: err.Error()})
		return err
	}

	gatherComplete := webrtc.GatheringCompletePromise(pc)
	if err := pc.SetLocalDescription(offer); err != nil {
		s.Disconnect()
		s.emitState(SessionStateEvent{State: "failed", Error: err.Error()})
		return err
	}

	select {
	case <-gatherComplete:
	case <-time.After(5 * time.Second):
		s.logf("[webrtc] ICE gathering timed out, proceeding with gathered candidates")
	case <-sessCtx.Done():
		return context.Canceled
	}

	localDesc := pc.LocalDescription()
	if localDesc == nil {
		s.Disconnect()
		return errors.New("missing local SDP after gathering")
	}

	offerBody := map[string]any{
		"sdp":        localDesc.SDP,
		"displayID":  cfg.DisplayID,
		"fps":        cfg.FPS,
		"audio":      cfg.Audio,
		"showCursor": cfg.ShowCursor,
		"maxWidth":   cfg.MaxWidth,
		"maxHeight":  cfg.MaxHeight,
	}
	if cfg.MaxBitrateMbps > 0 {
		offerBody["maxBitrateMbps"] = cfg.MaxBitrateMbps
	}
	if codecPref == "H265" || codecPref == "HEVC" {
		offerBody["codec"] = "H265"
		offerBody["preferredCodec"] = "H265"
		offerBody["hevcLevel"] = 153
	} else if codecPref == "H264" {
		offerBody["codec"] = "H264"
		offerBody["preferredCodec"] = "H264"
	} else {
		offerBody["preferredCodec"] = "H265"
		offerBody["hevcLevel"] = 153
	}
	if cfg.SwitchDirection {
		offerBody["switchDirection"] = true
	}

	rawOffer, _ := json.Marshal(offerBody)
	reqCtx, reqCancel := context.WithTimeout(sessCtx, 12*time.Second)
	defer reqCancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, baseURL+"/api/offer", bytes.NewReader(rawOffer))
	if err != nil {
		s.Disconnect()
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", baseURL)

	resp, err := httpClient.Do(req)
	if err != nil {
		s.Disconnect()
		s.emitState(SessionStateEvent{State: "failed", Error: err.Error()})
		return err
	}
	respBytes, readErr := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	resp.Body.Close()
	if readErr != nil {
		s.Disconnect()
		s.emitState(SessionStateEvent{State: "failed", Error: readErr.Error()})
		return readErr
	}

	if resp.StatusCode != http.StatusOK {
		var errPayload struct {
			Error string `json:"error"`
			Code  string `json:"code"`
		}
		_ = json.Unmarshal(respBytes, &errPayload)
		msg := errPayload.Error
		if msg == "" {
			msg = fmt.Sprintf("HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(respBytes)))
		}
		s.Disconnect()
		s.emitState(SessionStateEvent{State: "failed", Error: msg, ErrorCode: errPayload.Code})
		return errors.New(msg)
	}

	var answer struct {
		SessionID string `json:"sessionID"`
		SDP       string `json:"sdp"`
	}
	if err := json.Unmarshal(respBytes, &answer); err != nil || answer.SDP == "" {
		s.Disconnect()
		err := errors.New("invalid SDP answer from TailRemote host")
		s.emitState(SessionStateEvent{State: "failed", Error: err.Error()})
		return err
	}

	s.mu.Lock()
	s.sessionID = answer.SessionID
	s.mu.Unlock()

	if err := pc.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeAnswer,
		SDP:  answer.SDP,
	}); err != nil {
		s.Disconnect()
		s.emitState(SessionStateEvent{State: "failed", Error: fmt.Sprintf("SetRemoteDescription: %v", err)})
		return err
	}

	go s.statsLoop(sessCtx, pc)
	return nil
}

func (s *Session) attachHandlers(ctx context.Context, pc *webrtc.PeerConnection, inputDC *webrtc.DataChannel) {
	inputDC.OnOpen(func() {
		s.logf("[webrtc] input DataChannel open")
		// Ask host for an immediate IDR keyframe once channel opens.
		_ = inputDC.SendText("request-keyframe")
	})

	inputDC.OnMessage(func(msg webrtc.DataChannelMessage) {
		if !msg.IsString {
			return
		}
		text := string(msg.Data)
		if text == "display-configuration-changed" || text == "direction-switched" {
			ev, _ := json.Marshal(map[string]string{"type": text})
			if s.callbacks.OnControl != nil {
				s.callbacks.OnControl(string(ev))
			}
			return
		}
		if strings.HasPrefix(text, "{") && s.callbacks.OnControl != nil {
			s.callbacks.OnControl(text)
		}
	})

	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		s.logf("[webrtc] connection state: %s", state.String())
		s.mu.Lock()
		sid := s.sessionID
		active := s.pc == pc
		s.mu.Unlock()
		if !active {
			return
		}
		codec, _ := s.negotiated.Load().(string)
		switch state {
		case webrtc.PeerConnectionStateConnected:
			s.emitState(SessionStateEvent{State: "connected", SessionID: sid, Codec: codec})
		case webrtc.PeerConnectionStateDisconnected:
			s.emitState(SessionStateEvent{State: "disconnected", SessionID: sid, Codec: codec})
		case webrtc.PeerConnectionStateFailed:
			s.emitState(SessionStateEvent{State: "failed", SessionID: sid, Error: "WebRTC peer connection failed"})
		case webrtc.PeerConnectionStateClosed:
			s.emitState(SessionStateEvent{State: "closed", SessionID: sid})
		}
	})

	pc.OnTrack(func(track *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
		mime := strings.ToLower(track.Codec().MimeType)
		s.logf("[webrtc] remote track: kind=%s mime=%s ssrc=%d", track.Kind().String(), mime, track.SSRC())

		switch track.Kind() {
		case webrtc.RTPCodecTypeVideo:
			if strings.Contains(mime, "rtx") {
				go s.readVideoRTXTrack(ctx, pc, track)
				return
			}
			codecID := VideoCodecH264
			codecLabel := "H264"
			if strings.Contains(mime, "h265") || strings.Contains(mime, "hevc") {
				codecID = VideoCodecH265
				codecLabel = "H265"
			}
			s.videoSSRC.Store(uint32(track.SSRC()))
			s.negotiated.Store(codecLabel)
			depkt := s.ensureVideoDepacketizer(codecID)
			go s.readVideoTrack(ctx, pc, track, depkt)

		case webrtc.RTPCodecTypeAudio:
			go s.readAudioTrack(ctx, track)
		}
	})
}

func (s *Session) ensureVideoDepacketizer(codecID int) *VideoDepacketizer {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.videoDepkt == nil || s.videoDepkt.codec != codecID {
		s.videoDepkt = NewVideoDepacketizer(codecID)
	}
	return s.videoDepkt
}

func (s *Session) emitVideoResults(pc *webrtc.PeerConnection, depkt *VideoDepacketizer, frames []*VideoFrame, lost bool) {
	if lost {
		var lostDelta uint64 = 1
		var ev *LossEvent
		if depkt != nil {
			ev = depkt.TakeLastLoss()
			if ev != nil && ev.MissingCount > 0 {
				lostDelta = uint64(ev.MissingCount)
			}
		}
		s.packetsLost.Add(lostDelta)
		if ev != nil {
			s.logLossThrottled(ev)
		}
		s.requestKeyframeThrottled(pc, s.videoSSRC.Load())
	}
	for _, frame := range frames {
		s.framesTotal.Add(1)
		s.videoFrames1.Add(1)
		if frame.IsKeyframe {
			s.keyframesTotal.Add(1)
			if s.videoReadySent.CompareAndSwap(false, true) {
				s.sendRawControl("video-ready")
			}
		}
		if s.callbacks.OnVideoFrame != nil {
			s.callbacks.OnVideoFrame(frame.Codec, frame.Data, frame.PTSMicros, frame.IsKeyframe)
		}
	}
}

func (s *Session) logLossThrottled(ev *LossEvent) {
	now := time.Now()
	s.lossLogMu.Lock()
	if !s.lastLossLogAt.IsZero() && now.Sub(s.lastLossLogAt) < 250*time.Millisecond {
		s.suppLossPkts += uint64(ev.MissingCount)
		s.suppLossEvents++
		s.lossLogMu.Unlock()
		return
	}
	suppPkts := s.suppLossPkts
	suppEvents := s.suppLossEvents
	s.suppLossPkts = 0
	s.suppLossEvents = 0
	s.lastLossLogAt = now
	s.lossLogMu.Unlock()

	if suppEvents > 0 {
		s.logf("[session] loss: gap=%d..%d (%d pkts, waited=%dms, pending=%d, rtxTotal=%d, +%d pkts/%d events)",
			ev.FromSeq, ev.ToSeq, ev.MissingCount, ev.WaitedMs, ev.PendingCount, s.rtxRecovered.Load(), suppPkts, suppEvents)
	} else {
		s.logf("[session] loss: gap=%d..%d (%d pkts, waited=%dms, pending=%d, rtxTotal=%d)",
			ev.FromSeq, ev.ToSeq, ev.MissingCount, ev.WaitedMs, ev.PendingCount, s.rtxRecovered.Load())
	}
}

func (s *Session) logPionThrottled(scope, level, msg string) {
	now := time.Now()
	s.pionLogMu.Lock()
	if !s.lastPionLogAt.IsZero() && now.Sub(s.lastPionLogAt) < 500*time.Millisecond {
		s.pionLogMu.Unlock()
		return
	}
	s.lastPionLogAt = now
	s.pionLogMu.Unlock()
	s.logf("[pion/%s/%s] %s", scope, level, msg)
}

func (s *Session) handleVideoPacket(pc *webrtc.PeerConnection, depkt *VideoDepacketizer, pkt *rtp.Packet, isRTX bool) {
	s.bytesTotal.Add(uint64(len(pkt.Payload)))
	s.videoBytes1.Add(uint64(len(pkt.Payload)))

	frames, lost, stale := depkt.PushDetailed(pkt, time.Now())
	if isRTX {
		if stale {
			s.lateRTX.Add(1)
		} else {
			s.rtxRecovered.Add(1)
		}
	}
	s.emitVideoResults(pc, depkt, frames, lost)
}

func (s *Session) recordRTTSample(rttMs float64, now time.Time) (peakMs float64) {
	if rttMs <= 0 {
		return s.peakRTTMs(now)
	}
	s.pathMu.Lock()
	defer s.pathMu.Unlock()
	cutoff := now.Add(-30 * time.Second)
	kept := s.rttHistory[:0]
	for _, sample := range s.rttHistory {
		if sample.at.After(cutoff) {
			kept = append(kept, sample)
		}
	}
	kept = append(kept, rttSample{at: now, rttMs: rttMs})
	s.rttHistory = kept
	for _, sample := range kept {
		if sample.rttMs > peakMs {
			peakMs = sample.rttMs
		}
	}
	return peakMs
}

func (s *Session) peakRTTMs(now time.Time) float64 {
	s.pathMu.Lock()
	defer s.pathMu.Unlock()
	cutoff := now.Add(-30 * time.Second)
	var peak float64
	for _, sample := range s.rttHistory {
		if sample.at.After(cutoff) && sample.rttMs > peak {
			peak = sample.rttMs
		}
	}
	if peak > 0 {
		return peak
	}
	if s.lastPath != nil && s.lastPath.RTTMs > 0 {
		return s.lastPath.RTTMs
	}
	return 35.0
}

func computeReorderWait(peakRTTMs float64, isRelay bool) time.Duration {
	if isRelay {
		wait := time.Duration(peakRTTMs*2.2+70.0) * time.Millisecond
		if wait < 180*time.Millisecond {
			wait = 180 * time.Millisecond
		}
		if wait > 260*time.Millisecond {
			wait = 260 * time.Millisecond
		}
		return wait
	}
	wait := time.Duration(peakRTTMs*2.2+50.0) * time.Millisecond
	if wait < 140*time.Millisecond {
		wait = 140 * time.Millisecond
	}
	if wait > 240*time.Millisecond {
		wait = 240 * time.Millisecond
	}
	return wait
}

func computeNACKRetryInterval(peakRTTMs float64) time.Duration {
	retryEvery := time.Duration(peakRTTMs*1.4) * time.Millisecond
	if retryEvery < 45*time.Millisecond {
		retryEvery = 45 * time.Millisecond
	}
	if retryEvery > 100*time.Millisecond {
		retryEvery = 100 * time.Millisecond
	}
	return retryEvery
}

func (s *Session) readVideoTrack(ctx context.Context, pc *webrtc.PeerConnection, track *webrtc.TrackRemote, depkt *VideoDepacketizer) {
	s.logf("[webrtc] video track active: codec=%s ssrc=%d hasRTX=%v rtxSSRC=%d", track.Codec().MimeType, track.SSRC(), track.HasRTX(), track.RtxSSRC())
	s.RequestKeyframe()

	// Combined RTX-aware NACK scheduler + deadline flusher (instant wakeup ONLY on new gaps
	// + 10ms tick). Never calls track.SetReadDeadline() concurrently with readVideoTrack so
	// ReadRTP() is never interrupted into a deadline-exceeded spin loop during active bursts.
	nackWakeCh := make(chan struct{}, 1)
	var lastPrimaryRx atomic.Int64
	lastPrimaryRx.Store(time.Now().UnixNano())

	go func() {
		type nackState struct {
			count    int
			lastSent time.Time
		}
		sent := make(map[uint16]nackState, 128)
		senderSSRC := uint32(time.Now().UnixNano() & 0xFFFFFFFF)
		if senderSSRC == 0 {
			senderSSRC = 0x5452494F
		}

		processNACKAndFlush := func(now time.Time, fromTick bool) {
			if !depkt.NeedsRTXPoll(now) {
				if len(sent) > 0 {
					clear(sent)
				}
				return
			}

			// Only nudge TrackRemote.ReadRTP() on the 10ms tick when primary RTP has gone
			// idle (>= 15ms without a primary packet), e.g. tail end of a UI animation.
			// During active streaming, ReadRTP() already drains repairStreamChannel before
			// every primary packet with zero deadline contention.
			if fromTick && now.UnixNano()-lastPrimaryRx.Load() >= int64(15*time.Millisecond) {
				_ = track.SetReadDeadline(now)
			}

			// 1. Issue RTX-aware NACKs for genuinely missing sequence numbers.
			// Scan up to 256 missing seqs (skipping already-exhausted ones) and send at most
			// maxNACKSeqsPerRTCP (48, matching TailRTC's rtx_max_pkts) per RTCP packet so
			// newer gaps are never starved behind old unrecoverable gaps.
			missing := depkt.MissingSeqs(now, 256)
			if len(missing) > 0 {
				missingSet := make(map[uint16]struct{}, len(missing))
				for _, seq := range missing {
					missingSet[seq] = struct{}{}
				}
				for seq := range sent {
					if _, ok := missingSet[seq]; !ok {
						delete(sent, seq)
					}
				}

				retryEvery := computeNACKRetryInterval(s.peakRTTMs(now))

				var due []uint16
				for _, seq := range missing {
					if len(due) >= maxNACKSeqsPerRTCP {
						break
					}
					st := sent[seq]
					if st.count == 0 || (st.count < 4 && now.Sub(st.lastSent) >= retryEvery) {
						due = append(due, seq)
						sent[seq] = nackState{count: st.count + 1, lastSent: now}
					}
				}
				if len(due) > 0 {
					if mediaSSRC := s.videoSSRC.Load(); mediaSSRC != 0 {
						_ = pc.WriteRTCP([]rtcp.Packet{
							&rtcp.TransportLayerNack{
								SenderSSRC: senderSSRC,
								MediaSSRC:  mediaSSRC,
								Nacks:      rtcp.NackPairsFromSequenceNumbers(due),
							},
						})
					}
				}
			} else if len(sent) > 0 {
				clear(sent)
			}

			// 2. Drain stalled packets once reorder wait window expires.
			frames, lost := depkt.FlushExpired(now)
			if len(frames) > 0 || lost {
				s.emitVideoResults(pc, depkt, frames, lost)
			}
		}

		t := time.NewTicker(10 * time.Millisecond)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-nackWakeCh:
				processNACKAndFlush(time.Now(), false)
			case now := <-t.C:
				processNACKAndFlush(now, true)
			}
		}
	}()

	hadGap := false
	hasLastPrimarySeq := false
	var lastPrimarySeq uint16
	for {
		if ctx.Err() != nil {
			return
		}

		pkt, attrs, err := track.ReadRTP()
		if err != nil {
			if errors.Is(err, os.ErrDeadlineExceeded) {
				_ = track.SetReadDeadline(time.Time{})
				continue
			}
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				_ = track.SetReadDeadline(time.Time{})
				continue
			}
			if ctx.Err() == nil {
				s.logf("[webrtc] video track ended: %v", err)
			}
			return
		}
		isRTX := attrs != nil && attrs.Get(webrtc.AttributeRtxSsrc) != nil
		newDiscontinuity := false
		if !isRTX {
			lastPrimaryRx.Store(time.Now().UnixNano())
			if hasLastPrimarySeq && pkt.SequenceNumber != lastPrimarySeq+1 {
				newDiscontinuity = true
			}
			lastPrimarySeq = pkt.SequenceNumber
			hasLastPrimarySeq = true
		}
		s.handleVideoPacket(pc, depkt, pkt, isRTX)
		hasGap := depkt.HasPendingGap()
		// Wake NACK scheduler immediately ONLY when a brand-new gap opens or another packet
		// drops, avoiding 1000+/s lock contention while in-order packets flow behind a gap.
		if hasGap && (!hadGap || newDiscontinuity) {
			select {
			case nackWakeCh <- struct{}{}:
			default:
			}
		}
		hadGap = hasGap
	}
}

// readVideoRTXTrack unwraps RFC 4588 RTX packets ([2-byte big-endian OSN][original payload])
// and feeds them into the same VideoDepacketizer reorder buffer as the primary video track.
func (s *Session) readVideoRTXTrack(ctx context.Context, pc *webrtc.PeerConnection, track *webrtc.TrackRemote) {
	for {
		if ctx.Err() != nil {
			return
		}
		pkt, _, err := track.ReadRTP()
		if err != nil {
			return
		}
		if len(pkt.Payload) < 2 {
			continue
		}
		s.mu.Lock()
		depkt := s.videoDepkt
		s.mu.Unlock()
		if depkt == nil {
			continue
		}
		osn := binary.BigEndian.Uint16(pkt.Payload[0:2])
		restored := *pkt
		restored.SequenceNumber = osn
		restored.Payload = pkt.Payload[2:]
		s.handleVideoPacket(pc, depkt, &restored, true)
	}
}

func (s *Session) readAudioTrack(ctx context.Context, track *webrtc.TrackRemote) {
	var baseInit bool
	var baseTS uint32
	for {
		if ctx.Err() != nil {
			return
		}
		pkt, _, err := track.ReadRTP()
		if err != nil {
			return
		}
		if len(pkt.Payload) == 0 {
			continue
		}
		if !baseInit {
			baseInit = true
			baseTS = pkt.Timestamp
		}
		// 48kHz RTP timestamp -> microseconds: ticks * 1_000_000 / 48_000 = ticks * 125 / 6
		ptsMicros := int64((uint64(pkt.Timestamp-baseTS) * 125) / 6)
		if s.callbacks.OnAudioFrame != nil {
			s.callbacks.OnAudioFrame(pkt.Payload, ptsMicros)
		}
	}
}

func (s *Session) statsLoop(ctx context.Context, pc *webrtc.PeerConnection) {
	ticker := time.NewTicker(1 * time.Second)
	defer ticker.Stop()

	// Periodically probe live Tailscale P2P vs DERP path and RTT (also nudges P2P upgrade).
	go func() {
		s.pathMu.Lock()
		sawRelay := s.lastPath != nil && !s.lastPath.Direct && strings.HasPrefix(s.lastPath.NetworkPath, "relay:")
		s.pathMu.Unlock()

		probe := func() {
			s.mu.Lock()
			baseURL := s.hostBaseURL
			s.mu.Unlock()
			if baseURL == "" {
				return
			}
			if info, err := s.node.ProbePeerPath(ctx, baseURL); err == nil && info != nil {
				s.pathMu.Lock()
				s.lastPath = info
				s.pathMu.Unlock()

				peakRTT := s.recordRTTSample(info.RTTMs, time.Now())

				// Adapt reorder wait window to 30s peak path latency (not a single lucky minimum
				// sample!) so RTX survives real 5G/WAN jitter spikes without premature loss.
				// Adds 0ms latency whenever packets arrive in order.
				s.mu.Lock()
				depkt := s.videoDepkt
				s.mu.Unlock()
				if depkt != nil {
					isRelay := !info.Direct && strings.HasPrefix(info.NetworkPath, "relay:")
					if peakRTT > 0 {
						depkt.SetReorderWait(computeReorderWait(peakRTT, isRelay))
					} else if info.Direct {
						depkt.SetReorderWait(reorderWaitP2P)
					} else {
						depkt.SetReorderWait(reorderWaitRelay)
					}
				}

				if !info.Direct && strings.HasPrefix(info.NetworkPath, "relay:") {
					sawRelay = true
				} else if info.Direct && sawRelay {
					sawRelay = false
					s.logf("[session] path upgraded relay -> Direct P2P (%s, %.0fms); triggering quality refresh", info.Endpoint, info.RTTMs)
					s.RequestKeyframe()
					if s.callbacks.OnControl != nil {
						payload, _ := json.Marshal(map[string]any{
							"type":     "path-upgraded-to-direct",
							"endpoint": info.Endpoint,
							"rttMs":    info.RTTMs,
						})
						s.callbacks.OnControl(string(payload))
					}
				}
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(400 * time.Millisecond):
			probe()
		}
		pathTicker := time.NewTicker(3 * time.Second)
		defer pathTicker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-pathTicker.C:
				probe()
			}
		}
	}()

	tickCount := 0
	awaitingKFTicks := 0
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			tickCount++
			frames := s.videoFrames1.Swap(0)
			bytes1s := s.videoBytes1.Swap(0)
			codec, _ := s.negotiated.Load().(string)

			// Watchdog: if VideoDepacketizer is still gating P-frames waiting for an IDR
			// keyframe (e.g. an earlier PLI was throttled or dropped in flight), re-request
			// a keyframe automatically so the stream can NEVER stay permanently frozen at 0fps.
			s.mu.Lock()
			depkt := s.videoDepkt
			s.mu.Unlock()
			if pc.ConnectionState() == webrtc.PeerConnectionStateConnected && depkt != nil && depkt.AwaitingKeyframe() {
				awaitingKFTicks++
				s.requestKeyframeThrottled(pc, s.videoSSRC.Load())
				if awaitingKFTicks >= 2 && awaitingKFTicks%2 == 0 {
					s.sendRawControl("request-keyframe")
					s.logf("[session] awaiting keyframe for %ds -> resent PLI + DataChannel request-keyframe", awaitingKFTicks)
				}
			} else {
				awaitingKFTicks = 0
			}

			s.pathMu.Lock()
			lp := s.lastPath
			s.pathMu.Unlock()

			stats := SessionStats{
				Codec:             codec,
				FPS:               float64(frames),
				BitrateKbps:       float64(bytes1s*8) / 1000.0,
				FramesReceived:    s.framesTotal.Load(),
				PacketsLost:       s.packetsLost.Load(),
				RTXRecovered:      s.rtxRecovered.Load(),
				KeyframesReceived: s.keyframesTotal.Load(),
				ICEState:          pc.ICEConnectionState().String(),
				ConnState:         pc.ConnectionState().String(),
			}
			if lp != nil {
				stats.Direct = lp.Direct
				stats.NetworkPath = lp.NetworkPath
				stats.Endpoint = lp.Endpoint
				stats.RTTMs = lp.RTTMs
			}
			if tickCount%5 == 0 && stats.ConnState == "connected" {
				s.logf("[session] stats fps=%.0f kbps=%.0f lost=%d rtx=%d lateRtx=%d kf=%d srtpDrop=%d srtpErr=%d udpDrop=%d pionWarn=%d path=%s rtt=%.0fms peakRtt=%.0fms",
					stats.FPS, stats.BitrateKbps, stats.PacketsLost, stats.RTXRecovered, s.lateRTX.Load(),
					stats.KeyframesReceived, s.srtpBufDrops.Load(), s.srtpDecryptErrs.Load(),
					s.udpQueueDrops.Load(), s.pionWarns.Load(), stats.NetworkPath, stats.RTTMs, s.peakRTTMs(time.Now()))
			}
			if s.callbacks.OnStats != nil {
				s.callbacks.OnStats(stats)
			}
		}
	}
}

func (s *Session) requestKeyframeThrottled(pc *webrtc.PeerConnection, mediaSSRC uint32) {
	now := time.Now().UnixMilli()
	prev := s.lastPLIMillis.Load()
	if now-prev < pliCooldownMillis {
		return
	}
	if !s.lastPLIMillis.CompareAndSwap(prev, now) {
		return
	}
	// Send a single PLI (not PLI + DataChannel request-keyframe simultaneously) to avoid
	// forcing the host encoder to emit two back-to-back massive 4K IDR bursts.
	if pc != nil && mediaSSRC != 0 {
		_ = pc.WriteRTCP([]rtcp.Packet{
			&rtcp.PictureLossIndication{MediaSSRC: mediaSSRC},
		})
		return
	}
	s.sendRawControl("request-keyframe")
}

func (s *Session) RequestKeyframe() {
	s.mu.Lock()
	pc := s.pc
	s.mu.Unlock()
	ssrc := s.videoSSRC.Load()
	if pc != nil && ssrc != 0 {
		_ = pc.WriteRTCP([]rtcp.Packet{
			&rtcp.PictureLossIndication{MediaSSRC: ssrc},
		})
	}
	s.sendRawControl("request-keyframe")
}

func (s *Session) sendRawControl(text string) {
	s.mu.Lock()
	dc := s.inputDC
	s.mu.Unlock()
	if dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
		_ = dc.SendText(text)
	}
}

func (s *Session) nextSeq() uint32 {
	v := s.pointerSeq.Add(1)
	if v == 0 {
		v = s.pointerSeq.Add(1)
	}
	return v
}

// SendMouseMove sends a normalized (0..1) mouse move event.
// Uses the unreliable "mouse" channel for hover moves and reliable "input" during drag.
func (s *Session) SendMouseMove(x, y float64, modifiers uint8, dragging bool) {
	s.mu.Lock()
	target := s.mouseDC
	if dragging || target == nil || target.ReadyState() != webrtc.DataChannelStateOpen {
		target = s.inputDC
	}
	s.mu.Unlock()
	if target == nil || target.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	frame := EncodeMouseMove(x, y, modifiers, s.nextSeq())
	_ = target.Send(frame)
}

func (s *Session) SendMouseButton(down bool, button uint8, x, y float64, modifiers uint8) {
	s.mu.Lock()
	dc := s.inputDC
	s.mu.Unlock()
	if dc == nil || dc.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	frame := EncodeMouseButton(down, button, x, y, modifiers, s.nextSeq())
	_ = dc.Send(frame)
}

func (s *Session) SendWheel(x, y float64, dx, dy float32, isPixel, hasCoords bool, modifiers uint8) {
	s.mu.Lock()
	dc := s.inputDC
	s.mu.Unlock()
	if dc == nil || dc.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	frame := EncodeWheel(x, y, dx, dy, isPixel, hasCoords, modifiers)
	_ = dc.Send(frame)
}

func (s *Session) SendKey(down bool, code string, modifiers uint8, isRepeat bool) {
	s.mu.Lock()
	dc := s.inputDC
	s.mu.Unlock()
	if dc == nil || dc.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	frame := EncodeKey(down, code, modifiers, isRepeat)
	if len(frame) > 0 {
		_ = dc.Send(frame)
	}
}

func (s *Session) SendText(text string) {
	if text == "" {
		return
	}
	s.mu.Lock()
	dc := s.inputDC
	s.mu.Unlock()
	if dc == nil || dc.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	_ = dc.SendText(string(EncodeText(text)))
}

func (s *Session) SendMagnify(phase string, x, y, amount float64) {
	s.mu.Lock()
	dc := s.inputDC
	s.mu.Unlock()
	if dc == nil || dc.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	_ = dc.SendText(string(EncodeMagnify(phase, x, y, amount)))
}

func (s *Session) Disconnect() {
	s.mu.Lock()
	cancel := s.cancel
	pc := s.pc
	baseURL := s.hostBaseURL
	sid := s.sessionID
	s.cancel = nil
	s.pc = nil
	s.inputDC = nil
	s.mouseDC = nil
	s.sessionID = ""
	s.hostBaseURL = ""
	s.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if pc != nil {
		_ = pc.Close()
	}
	if baseURL != "" && sid != "" {
		// Best-effort DELETE /api/sessions/<id> so host stops capture immediately.
		go func(u, id string) {
			client, err := s.node.HTTPClient(false)
			if err != nil {
				return
			}
			ctx, c := context.WithTimeout(context.Background(), 3*time.Second)
			defer c()
			req, err := http.NewRequestWithContext(ctx, http.MethodDelete, u+"/api/sessions/"+id, nil)
			if err != nil {
				return
			}
			req.Header.Set("Origin", u)
			if resp, err := client.Do(req); err == nil {
				resp.Body.Close()
			}
		}(baseURL, sid)
	}
}
