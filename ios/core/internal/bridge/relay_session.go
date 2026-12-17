package bridge

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"
)

// NegotiateRequest is sent from Swift (WebRTCSessionManager) to Go TailBridge so Go can:
// 1. Probe the live Tailscale path and select optimal Auto resolution / bitrate caps.
// 2. Bind a loopback <-> tsnet transparent UDP relay.
// 3. Rewrite Offer SDP candidates to the tsnet socket and POST /api/offer over tsnet HTTPS.
// 4. Rewrite Answer SDP candidates to 127.0.0.1:<relayLocalPort> for Google libwebrtc.
type NegotiateRequest struct {
	HostURL         string `json:"hostURL"`
	OfferSDP        string `json:"offerSDP"`
	DisplayID       string `json:"displayID"`
	FPS             int    `json:"fps"`
	Audio           bool   `json:"audio"`
	ShowCursor      bool   `json:"showCursor"`
	Codec           string `json:"codec"`           // "auto", "H265", "H264"
	MaxBitrateMbps  int    `json:"maxBitrateMbps"`  // 0 = auto, 3 = data saver
	MaxWidth        int    `json:"maxWidth"`        // e.g. 3840
	MaxHeight       int    `json:"maxHeight"`       // e.g. 2160
	AutoResolution  bool   `json:"autoResolution"`  // 4K on Direct P2P vs 1920x1200 on Relay
	SwitchDirection bool   `json:"switchDirection"` // override reverse-control warning
}

// NegotiateResponse returns the rewritten Answer SDP and session metadata to Swift.
type NegotiateResponse struct {
	SessionID       string        `json:"sessionID"`
	AnswerSDP       string        `json:"answerSDP"`
	Codec           string        `json:"codec"`
	DisplayID       string        `json:"displayID"`
	RelayLocalPort  int           `json:"relayLocalPort"`
	RelayTSPort     int           `json:"relayTSPort"`
	RemoteCandidate string        `json:"remoteCandidate"`
	ErrorCode       string        `json:"errorCode,omitempty"`
	InitialPath     *PeerPathInfo `json:"initialPath,omitempty"`
}

// RelayStats exposes live Tailscale path + transparent UDP relay counters for Swift stats merging.
type RelayStats struct {
	Active               bool             `json:"active"`
	SessionID            string           `json:"sessionID,omitempty"`
	Direct               bool             `json:"direct"`
	NetworkPath          string           `json:"networkPath"`
	Endpoint             string           `json:"endpoint,omitempty"`
	RTTMs                float64          `json:"rttMs"`
	PeakRTTMs            float64          `json:"peakRttMs"`
	Counters             UDPRelayCounters `json:"counters"`
	HostTransportBackend string           `json:"hostTransportBackend,omitempty"`
	HostEncoder          string           `json:"hostEncoder,omitempty"`
	HostFecOverheadPct   int              `json:"hostFecOverheadPct,omitempty"`
	HostFecPacketsSent   uint64           `json:"hostFecPacketsSent,omitempty"`
}

type RelayCallbacks struct {
	OnControl func(rawJSON string)
	OnLog     func(line string)
}

type rttSample struct {
	at    time.Time
	rttMs float64
}

// RelaySession manages the active Tailscale signaling + transparent UDP relay for libwebrtc.
type RelaySession struct {
	node      *Node
	callbacks RelayCallbacks

	mu                  sync.Mutex
	relay               *UDPRelay
	directLegs          []*DirectRelayLeg
	cancel              context.CancelFunc
	hostBaseURL         string
	sessionID           string
	userMaxBitrateMbps  int
	userFPS             int
	userMaxWidth        int
	userMaxHeight       int
	autoResolution      bool
	startedAtRelayRes   bool
	throttledForRelay   bool
	relaySince          time.Time
	sentSustainedRelay  bool
	appliedBitrateMbps  int // -1 = unset, 0 = uncapped, >0 = Mbps cap
	appliedFPS          int
	appliedMaxWidth     int
	appliedMaxHeight    int
	httpClientOverride  *http.Client // optional override for unit tests
	probeTrigger        chan struct{}

	pathMu               sync.Mutex
	lastPath             *PeerPathInfo
	rttHistory           []rttSample
	hostTransportBackend string
	hostEncoder          string
	hostFecOverheadPct   int
	hostFecPacketsSent   uint64
}

func NewRelaySession(node *Node, cb RelayCallbacks) *RelaySession {
	return &RelaySession{
		node:               node,
		callbacks:          cb,
		appliedBitrateMbps: -1,
		probeTrigger:       make(chan struct{}, 1),
	}
}

func (s *RelaySession) logf(format string, args ...any) {
	if s.callbacks.OnLog != nil {
		s.callbacks.OnLog(fmt.Sprintf(format, args...))
	}
}

func (s *RelaySession) NegotiateOffer(reqCfg NegotiateRequest) (*NegotiateResponse, error) {
	s.Close()

	srv := s.node.Server()
	if srv == nil {
		return nil, errors.New("tailscale node is not running")
	}
	v4, v6 := srv.TailscaleIPs()
	if !v4.IsValid() && !v6.IsValid() {
		return nil, errors.New("tailscale node has no tailnet IP yet; finish login first")
	}
	if strings.TrimSpace(reqCfg.OfferSDP) == "" {
		return nil, errors.New("empty local offer SDP")
	}

	baseURL, err := s.node.NormalizeHostURL(reqCfg.HostURL)
	if err != nil {
		return nil, err
	}
	httpClient, err := s.node.HTTPClient(false)
	if err != nil {
		return nil, err
	}

	if reqCfg.FPS <= 0 {
		reqCfg.FPS = 60
	}
	if reqCfg.MaxWidth <= 0 {
		reqCfg.MaxWidth = 3840
	}
	if reqCfg.MaxHeight <= 0 {
		reqCfg.MaxHeight = 2160
	}

	userFPS := normalizeSupportedFPS(reqCfg.FPS)
	userMaxBitrate := reqCfg.MaxBitrateMbps
	userMaxWidth := reqCfg.MaxWidth
	userMaxHeight := reqCfg.MaxHeight
	startedAtRelayRes := false
	throttledForRelay := false

	// Probe live Tailscale path BEFORE posting /api/offer so Auto resolution and bitrate
	// always reflect real-time Direct P2P (LAN vs Wi-Fi WAN vs 5G Cellular) vs DERP Relay status.
	onCellular := s.node != nil && s.node.IsOnCellular()
	preferredIf := ""
	if s.node != nil {
		preferredIf = s.node.ActivePhysicalInterface()
	}
	liveProbeCtx, liveProbeCancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	initialPath, probeErr := s.node.ProbePeerPath(liveProbeCtx, baseURL)
	liveProbeCancel()
	if probeErr == nil && initialPath != nil {
		isRelay := !initialPath.Direct && strings.HasPrefix(initialPath.NetworkPath, "relay:")
		if reqCfg.AutoResolution {
			if isRelay {
				if initialPath.RTTMs >= 200.0 {
					// High-RTT overseas DERP (e.g. sfo/sea): cap resolution to 1280x720@30fps
					// so keyframes stay small and stream remains responsive under <2 Mbps.
					reqCfg.MaxWidth = 1280
					reqCfg.MaxHeight = 720
				} else {
					reqCfg.MaxWidth = 1920
					reqCfg.MaxHeight = 1200
				}
				startedAtRelayRes = true
				if reqCfg.FPS > 30 {
					reqCfg.FPS = 30
				}
			} else if initialPath.Direct {
				if onCellular || initialPath.RTTMs >= 25.0 {
					// 5G Cellular / higher-RTT WAN Direct P2P: 1920x1200@60fps keeps unpaced host
					// I-frame micro-bursts small enough to avoid carrier CGNAT / 5G RLC tail drops
					// while staying razor-sharp on iPhone Duo's display.
					reqCfg.MaxWidth = 1920
					reqCfg.MaxHeight = 1200
				} else if initialPath.RTTMs >= 12.0 {
					// Low-RTT Wi-Fi WAN Direct P2P (e.g. 14-24ms city-wide fiber): crisp 1440p60.
					reqCfg.MaxWidth = 2560
					reqCfg.MaxHeight = 1440
				} else {
					// LAN Direct P2P (<12ms): full native 4K60.
					reqCfg.MaxWidth = 3840
					reqCfg.MaxHeight = 2160
				}
			}
		}
		relayCap := relayTargetBitrateMbps(initialPath.RTTMs)
		directCap := directTargetBitrateMbps(initialPath.RTTMs, onCellular)
		if reqCfg.MaxBitrateMbps == 0 {
			if isRelay {
				reqCfg.MaxBitrateMbps = relayCap
				throttledForRelay = true
			} else if initialPath.Direct {
				reqCfg.MaxBitrateMbps = directCap
			}
		} else if isRelay && reqCfg.MaxBitrateMbps > relayCap {
			reqCfg.MaxBitrateMbps = relayCap
			throttledForRelay = true
		}
		if isRelay {
			s.logf("[session] live path is %s (%.0fms, cell=%v) -> %dx%d@%dfps cap=%dMbps",
				initialPath.NetworkPath, initialPath.RTTMs, onCellular, reqCfg.MaxWidth, reqCfg.MaxHeight, reqCfg.FPS, reqCfg.MaxBitrateMbps)
		} else if initialPath.Direct {
			s.logf("[session] live path is Direct P2P (%s, %.0fms, cell=%v) -> %dx%d@%dfps cap=%dMbps",
				initialPath.Endpoint, initialPath.RTTMs, onCellular, reqCfg.MaxWidth, reqCfg.MaxHeight, reqCfg.FPS, reqCfg.MaxBitrateMbps)
		}
	}

	// Resolve primary displayID automatically when omitted.
	if strings.TrimSpace(reqCfg.DisplayID) == "" {
		stCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		hs, err := fetchHostStatusWithClient(stCtx, httpClient, baseURL)
		cancel()
		if err != nil {
			return nil, err
		}
		for _, d := range hs.Displays {
			if d.Primary {
				reqCfg.DisplayID = d.ID
				break
			}
		}
		if reqCfg.DisplayID == "" && len(hs.Displays) > 0 {
			reqCfg.DisplayID = hs.Displays[0].ID
		}
		if reqCfg.DisplayID == "" {
			return nil, errors.New("remote host reported no available displays")
		}
	}

	// Probe physical direct legs (USB/LAN/dual-WAN STUN) right before POST /api/offer so
	// symmetric CGNAT port snapshots are fresh (not stalled behind ProbePeerPath).
	prepared := prepareDirectLegs(preferredIf, s.logf)
	closeUnusedLegs := func() {
		prepared.closeAll()
	}

	// Pre-seed local loopback peer if libwebrtc already gathered 127.0.0.1:<port>.
	localLoopbackPeer, _ := ExtractLoopbackCandidate(reqCfg.OfferSDP)
	relay, err := NewTSNetUDPRelay(srv, localLoopbackPeer)
	if err != nil {
		closeUnusedLegs()
		return nil, err
	}

	allPrepared := append([]*DirectRelayLeg{prepared.usb, prepared.lan}, prepared.wan...)
	offerCands := buildOfferCandidates(relay.TSNetIP(), relay.TSNetPort(), allPrepared)
	rewrittenOffer, err := RewriteOfferSDPMulti(reqCfg.OfferSDP, offerCands)
	if err != nil {
		closeUnusedLegs()
		relay.Close()
		return nil, err
	}

	codecPref := strings.ToUpper(strings.TrimSpace(reqCfg.Codec))
	if codecPref == "" {
		codecPref = "AUTO"
	}
	offerBody := map[string]any{
		"sdp":              rewrittenOffer,
		"displayID":        reqCfg.DisplayID,
		"fps":              reqCfg.FPS,
		"audio":            reqCfg.Audio,
		"showCursor":       reqCfg.ShowCursor,
		"maxWidth":         reqCfg.MaxWidth,
		"maxHeight":        reqCfg.MaxHeight,
		"directCandidates": true,
	}
	var punchHints []*PunchHint
	for _, wl := range prepared.wan {
		if wl == nil || wl.natHint == nil {
			continue
		}
		dup := false
		for _, prev := range punchHints {
			if prev.PublicIP == wl.natHint.PublicIP {
				dup = true
				break
			}
		}
		if !dup {
			punchHints = append(punchHints, wl.natHint)
		}
		if len(punchHints) >= 2 {
			break
		}
	}
	if len(punchHints) > 0 {
		offerBody["punchHint"] = punchHints[0]
		if len(punchHints) > 1 {
			offerBody["punchHints"] = punchHints
		}
	}
	if reqCfg.MaxBitrateMbps > 0 {
		offerBody["maxBitrateMbps"] = reqCfg.MaxBitrateMbps
	}
	if codecPref == "H265" || codecPref == "HEVC" {
		offerBody["codec"] = "H265"
		offerBody["preferredCodec"] = "H265"
		offerBody["hevcLevel"] = 156
	} else if codecPref == "H264" {
		offerBody["codec"] = "H264"
		offerBody["preferredCodec"] = "H264"
	} else {
		offerBody["preferredCodec"] = "H265"
		offerBody["hevcLevel"] = 156
	}
	if reqCfg.SwitchDirection {
		offerBody["switchDirection"] = true
	}

	rawOffer, _ := json.Marshal(offerBody)
	reqCtx, reqCancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer reqCancel()

	httpReq, err := http.NewRequestWithContext(reqCtx, http.MethodPost, baseURL+"/api/offer", bytes.NewReader(rawOffer))
	if err != nil {
		closeUnusedLegs()
		relay.Close()
		return nil, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("Origin", baseURL)

	resp, err := httpClient.Do(httpReq)
	if err != nil {
		closeUnusedLegs()
		relay.Close()
		return nil, err
	}
	respBytes, readErr := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	resp.Body.Close()
	if readErr != nil {
		closeUnusedLegs()
		relay.Close()
		return nil, readErr
	}

	if resp.StatusCode != http.StatusOK {
		closeUnusedLegs()
		relay.Close()
		var errPayload struct {
			Error string `json:"error"`
			Code  string `json:"code"`
		}
		_ = json.Unmarshal(respBytes, &errPayload)
		msg := errPayload.Error
		if msg == "" {
			msg = fmt.Sprintf("HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(respBytes)))
		}
		if errPayload.Code != "" {
			// Return structured response with ErrorCode so Swift can show reverse-control prompt cleanly.
			return &NegotiateResponse{ErrorCode: errPayload.Code}, errors.New(msg)
		}
		return nil, errors.New(msg)
	}

	var answer struct {
		SessionID string     `json:"sessionID"`
		SDP       string     `json:"sdp"`
		NatInfo   *PunchHint `json:"natInfo,omitempty"`
	}
	if err := json.Unmarshal(respBytes, &answer); err != nil || answer.SDP == "" {
		closeUnusedLegs()
		relay.Close()
		return nil, errors.New("invalid SDP answer from TailRemote host")
	}

	candidates := ExtractRemoteCandidates(answer.SDP)
	remoteTarget := SelectRemoteCandidate(candidates, relay.TSNetIP().Is4())
	if remoteTarget == nil {
		closeUnusedLegs()
		relay.Close()
		return nil, errors.New("host SDP answer contained no reachable UDP candidate")
	}
	relay.SetRemoteAddr(remoteTarget)

	remoteUSB, remoteLAN, remoteWAN := ClassifyDirectRemoteCandidates(answer.SDP)
	s.logf("[direct] remote candidates: usb=%v lan=%v wan=%v ts=%v", remoteUSB, remoteLAN, remoteWAN, remoteTarget)
	var activeLegs []*DirectRelayLeg
	var activeWANLegs []*DirectRelayLeg
	var attachedDesc []string
	attach := func(leg *DirectRelayLeg, remote *net.UDPAddr) {
		if leg == nil {
			return
		}
		if remote == nil {
			leg.Close()
			return
		}
		lp, aerr := leg.StartForwarding(remote, localLoopbackPeer)
		if aerr != nil {
			s.logf("[direct] failed to start %s(%s) relay leg: %v", leg.kind, leg.ifName, aerr)
			leg.Close()
			return
		}
		activeLegs = append(activeLegs, leg)
		if leg.kind == directLegWAN {
			activeWANLegs = append(activeWANLegs, leg)
		}
		attachedDesc = append(attachedDesc, fmt.Sprintf("%s[%s](127.0.0.1:%d->%s)", leg.kind, leg.ifName, lp, remote.String()))
	}
	if prepared.usb == nil && remoteUSB != nil {
		// Fallback: host advertised 169.254.x.x (USB-C); try an unbound OS UDP socket so iOS
		// routes link-local traffic straight out the USB NCM interface even if unnamed/late.
		if fbUSB, ferr := newDirectRelayLeg(directLegUSB, "", "0.0.0.0:0", netip.Addr{}); ferr == nil {
			prepared.usb = fbUSB
		}
	}
	attach(prepared.usb, remoteUSB)
	attach(prepared.lan, remoteLAN)
	for _, wl := range prepared.wan {
		attach(wl, remoteWAN)
	}
	prepared.usb = nil
	prepared.lan = nil
	prepared.wan = nil

	answerCands := buildAnswerCandidates(relay.LocalPort(), activeLegs)
	rewrittenAnswer, err := RewriteAnswerSDPMulti(answer.SDP, answerCands)
	if err != nil {
		for _, leg := range activeLegs {
			leg.Close()
		}
		relay.Close()
		return nil, err
	}

	detectedCodec := DetectAnswerVideoCodec(answer.SDP)
	sessCtx, sessCancel := context.WithCancel(context.Background())

	s.mu.Lock()
	s.relay = relay
	s.directLegs = activeLegs
	s.cancel = sessCancel
	s.hostBaseURL = baseURL
	s.sessionID = answer.SessionID
	s.userMaxBitrateMbps = userMaxBitrate
	s.userFPS = userFPS
	s.userMaxWidth = userMaxWidth
	s.userMaxHeight = userMaxHeight
	s.autoResolution = reqCfg.AutoResolution
	s.startedAtRelayRes = startedAtRelayRes
	s.throttledForRelay = throttledForRelay
	s.relaySince = time.Time{}
	s.sentSustainedRelay = false
	s.appliedBitrateMbps = reqCfg.MaxBitrateMbps
	s.appliedFPS = normalizeSupportedFPS(reqCfg.FPS)
	s.appliedMaxWidth = reqCfg.MaxWidth
	s.appliedMaxHeight = reqCfg.MaxHeight
	s.mu.Unlock()

	s.pathMu.Lock()
	s.lastPath = initialPath
	s.rttHistory = nil
	s.hostTransportBackend = ""
	s.hostEncoder = ""
	s.hostFecOverheadPct = 0
	s.hostFecPacketsSent = 0
	if initialPath != nil && initialPath.RTTMs > 0 {
		s.rttHistory = []rttSample{{at: time.Now(), rttMs: initialPath.RTTMs}}
	}
	s.pathMu.Unlock()

	s.logf("[session] libwebrtc relay ready: 127.0.0.1:%d <-> %s:%d <-> %s (codec=%s sid=%s)",
		relay.LocalPort(), relay.TSNetIP(), relay.TSNetPort(), remoteTarget.String(), detectedCodec, answer.SessionID)
	if len(attachedDesc) > 0 {
		s.logf("[session] direct ICE legs attached: %s", strings.Join(attachedDesc, ", "))
	}
	if len(activeWANLegs) > 0 {
		hostHint := answer.NatInfo
		if hostHint == nil && remoteWAN != nil {
			hostHint = &PunchHint{
				PublicIP: remoteWAN.IP.String(),
				BasePort: remoteWAN.Port,
			}
		}
		for _, wl := range activeWANLegs {
			wl.StartPunch(sessCtx, hostHint, s.logf)
		}
	}

	go s.pathMonitorLoop(sessCtx, baseURL)

	return &NegotiateResponse{
		SessionID:       answer.SessionID,
		AnswerSDP:       rewrittenAnswer,
		Codec:           detectedCodec,
		DisplayID:       reqCfg.DisplayID,
		RelayLocalPort:  relay.LocalPort(),
		RelayTSPort:     relay.TSNetPort(),
		RemoteCandidate: remoteTarget.String(),
		InitialPath:     initialPath,
	}, nil
}

// RenegotiateOffer performs a mid-session SDP renegotiation (such as a libwebrtc ICE restart
// after a Wi-Fi <-> 5G switchover or stalled media path) while reusing the active UDPRelay
// and session ID. Posts to /api/sessions/<id>/renegotiate and automatically falls back to
// /api/sessions/<id>/audio when talking to older hosts.
func (s *RelaySession) RenegotiateOffer(localOfferSDP string) (string, error) {
	if strings.TrimSpace(localOfferSDP) == "" {
		return "", errors.New("empty renegotiation offer SDP")
	}

	s.mu.Lock()
	relay := s.relay
	legs := append([]*DirectRelayLeg(nil), s.directLegs...)
	baseURL := s.hostBaseURL
	sid := s.sessionID
	client := s.httpClientOverride
	s.mu.Unlock()

	if relay == nil || baseURL == "" || sid == "" {
		return "", errors.New("no active relay session to renegotiate")
	}
	if client == nil {
		var err error
		client, err = s.node.HTTPClient(false)
		if err != nil {
			return "", err
		}
	}

	if newLocalPeer, err := ExtractLoopbackCandidate(localOfferSDP); err == nil && newLocalPeer != nil {
		relay.SetLocalPeerAddr(newLocalPeer)
		for _, leg := range legs {
			leg.SetLocalPeerAddr(newLocalPeer)
		}
	}

	offerCands := buildOfferCandidates(relay.TSNetIP(), relay.TSNetPort(), legs)
	rewrittenOffer, err := RewriteOfferSDPMulti(localOfferSDP, offerCands)
	if err != nil {
		return "", err
	}

	rawBody, err := json.Marshal(map[string]any{"sdp": rewrittenOffer})
	if err != nil {
		return "", err
	}

	postTo := func(endpoint string) (int, []byte, error) {
		reqCtx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
		defer cancel()
		req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, baseURL+endpoint, bytes.NewReader(rawBody))
		if err != nil {
			return 0, nil, err
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Origin", baseURL)
		resp, err := client.Do(req)
		if err != nil {
			return 0, nil, err
		}
		defer resp.Body.Close()
		b, readErr := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
		return resp.StatusCode, b, readErr
	}

	status, respBytes, err := postTo("/api/sessions/" + sid + "/renegotiate")
	if err != nil {
		return "", err
	}
	if status == http.StatusNotFound {
		// Backward compatibility with hosts exposing renegotiation only under /audio.
		status, respBytes, err = postTo("/api/sessions/" + sid + "/audio")
		if err != nil {
			return "", err
		}
	}
	if status != http.StatusOK {
		return "", fmt.Errorf("renegotiate HTTP %d: %s", status, strings.TrimSpace(string(respBytes)))
	}

	var answer struct {
		SDP string `json:"sdp"`
	}
	if err := json.Unmarshal(respBytes, &answer); err != nil || strings.TrimSpace(answer.SDP) == "" {
		return "", errors.New("invalid renegotiation SDP answer from host")
	}

	if candidates := ExtractRemoteCandidates(answer.SDP); len(candidates) > 0 {
		if remoteTarget := SelectRemoteCandidate(candidates, relay.TSNetIP().Is4()); remoteTarget != nil {
			relay.SetRemoteAddr(remoteTarget)
		}
	}
	remoteUSB, remoteLAN, remoteWAN := ClassifyDirectRemoteCandidates(answer.SDP)
	for _, leg := range legs {
		switch leg.kind {
		case directLegUSB:
			leg.SetRemoteAddr(remoteUSB)
		case directLegLAN:
			leg.SetRemoteAddr(remoteLAN)
		case directLegWAN:
			leg.SetRemoteAddr(remoteWAN)
		}
	}

	answerCands := buildAnswerCandidates(relay.LocalPort(), legs)
	rewrittenAnswer, err := RewriteAnswerSDPMulti(answer.SDP, answerCands)
	if err != nil {
		return "", err
	}
	s.logf("[session] mid-session ICE restart/renegotiation applied (sid=%s relay=127.0.0.1:%d)", sid, relay.LocalPort())
	return rewrittenAnswer, nil
}

func relayTargetBitrateMbps(rttMs float64) int {
	switch {
	case rttMs >= 200.0:
		return 2
	case rttMs >= 100.0:
		return 4
	default:
		return 5
	}
}

// directTargetBitrateMbps selects a safe Auto bitrate cap for Direct P2P based on link RTT and
// whether the client is on 5G cellular (prevents unpaced host 4K micro-bursts from causing
// tail-drop loss avalanches over broadband uplink + 5G RLC queues).
func directTargetBitrateMbps(rttMs float64, onCellular bool) int {
	switch {
	case onCellular && rttMs >= 25.0:
		return 8
	case onCellular:
		return 10
	case rttMs >= 25.0:
		return 12
	case rttMs >= 12.0:
		return 15
	case rttMs <= 0:
		return 25
	default:
		return 0 // LAN (<12ms): uncapped
	}
}

func normalizeSupportedFPS(fps int) int {
	switch {
	case fps <= 30:
		return 30
	case fps <= 60:
		return 60
	case fps <= 90:
		return 90
	default:
		return 120
	}
}

func (s *RelaySession) emitControl(payload map[string]any) {
	if s.callbacks.OnControl == nil {
		return
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return
	}
	s.callbacks.OnControl(string(raw))
}

func (s *RelaySession) triggerImmediateProbe() {
	select {
	case s.probeTrigger <- struct{}{}:
	default:
	}
}

// OnPhysicalInterfaceSwitched reacts immediately when iOS switches physical networks
// (e.g., Wi-Fi en0 -> Cellular pdp_ip0) during an active session:
// 1. On switch to Cellular, immediately caps the remote host stream to 6 Mbps / 30 fps
//    via POST /api/sessions/<id>/stream so uncapped 4K60 LAN traffic never saturates the
//    DERP TCP connection or starves Tailscale Disco P2P hole-punching messages.
// 2. Schedules follow-up Disco path probes after magicsock finishes rebinding so 5G Direct
//    P2P upgrades and bitrate restoration happen as fast as possible.
func (s *RelaySession) OnPhysicalInterfaceSwitched(ifName string) {
	s.mu.Lock()
	active := s.sessionID != "" && s.hostBaseURL != ""
	s.mu.Unlock()
	if !active {
		return
	}

	isCellular := strings.HasPrefix(ifName, "pdp_ip")
	if activeLeg := s.activeDirectLeg(6 * time.Second); activeLeg != nil &&
		(activeLeg.kind == directLegUSB || activeLeg.kind == directLegLAN) {
		s.logf("[session] physical interface switched -> %s ignored (active direct:%s leg)", ifName, activeLeg.kind)
		return
	}
	s.logf("[session] physical interface switched -> %s during active session (cellular=%v)", ifName, isCellular)

	if isCellular {
		if err := s.applyRelayThrottle("interface-switch-cellular", 200.0); err != nil {
			s.logf("[session] cellular pre-throttle warning: %v", err)
		}
		s.emitControl(map[string]any{
			"type":      "path-degraded-to-relay",
			"reason":    "interface-cellular",
			"interface": ifName,
		})
	}

	// Nudge pathMonitorLoop after magicsock's immediate + settle Rebind/ReSTUN passes
	// so Disco pings actively punch P2P on the new interface.
	go func() {
		for _, d := range []time.Duration{
			1200 * time.Millisecond,
			2000 * time.Millisecond,
			2500 * time.Millisecond,
			3500 * time.Millisecond,
			4500 * time.Millisecond,
		} {
			time.Sleep(d)
			s.mu.Lock()
			stillActive := s.sessionID != ""
			s.mu.Unlock()
			if !stillActive {
				return
			}
			s.triggerImmediateProbe()
		}
	}()
}

func clampTargetResolution(w, h, userW, userH int) (int, int) {
	if userW > 0 && userW < w {
		w = userW
	}
	if userH > 0 && userH < h {
		h = userH
	}
	return w, h
}

func relayTargetResolution(rttMs float64, userW, userH int) (int, int) {
	if rttMs >= 200.0 {
		return clampTargetResolution(1280, 720, userW, userH)
	}
	return clampTargetResolution(1920, 1200, userW, userH)
}

func directTargetResolution(rttMs float64, onCellular bool, userW, userH int) (int, int) {
	if onCellular || rttMs >= 25.0 {
		return clampTargetResolution(1920, 1200, userW, userH)
	}
	if rttMs >= 12.0 {
		return clampTargetResolution(2560, 1440, userW, userH)
	}
	return clampTargetResolution(3840, 2160, userW, userH)
}

// applyRelayThrottle dynamically lowers the active host stream based on DERP RTT
// (2 Mbps for overseas >=200ms DERP, 4-5 Mbps for regional DERP, always 30 fps and
// respecting any stricter user limit) without tearing down the WebRTC session.
func (s *RelaySession) applyRelayThrottle(reason string, rttMs float64) error {
	_, err := s.applyRelayThrottleWithOptions(reason, rttMs, false)
	return err
}

func (s *RelaySession) applyRelayThrottleWithOptions(reason string, rttMs float64, includeResolution bool) (bool, error) {
	s.mu.Lock()
	baseURL := s.hostBaseURL
	sid := s.sessionID
	userCap := s.userMaxBitrateMbps
	userFPS := s.userFPS
	userMaxW := s.userMaxWidth
	userMaxH := s.userMaxHeight
	autoRes := s.autoResolution
	alreadyAppliedCap := s.appliedBitrateMbps
	alreadyAppliedFPS := s.appliedFPS
	alreadyAppliedW := s.appliedMaxWidth
	alreadyAppliedH := s.appliedMaxHeight
	s.mu.Unlock()

	if baseURL == "" || sid == "" {
		return false, nil
	}

	targetCap := relayTargetBitrateMbps(rttMs)
	if userCap > 0 && userCap < targetCap {
		targetCap = userCap
	}
	targetFPS := 30
	if userFPS > 0 && userFPS < targetFPS {
		targetFPS = normalizeSupportedFPS(userFPS)
	}
	targetW, targetH := 0, 0
	if includeResolution && autoRes {
		targetW, targetH = relayTargetResolution(rttMs, userMaxW, userMaxH)
	}

	resDiffers := targetW > 0 && targetH > 0 && (alreadyAppliedW != targetW || alreadyAppliedH != targetH)
	if alreadyAppliedCap == targetCap && alreadyAppliedFPS == targetFPS && !resDiffers {
		s.mu.Lock()
		s.throttledForRelay = true
		s.mu.Unlock()
		return targetW > 0 && targetH > 0, nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	resUpdated, err := s.postStreamUpdate(ctx, baseURL, sid, targetCap, targetFPS, targetW, targetH)
	if err != nil {
		return false, err
	}

	s.mu.Lock()
	if s.sessionID == sid {
		s.throttledForRelay = true
		s.appliedBitrateMbps = targetCap
		s.appliedFPS = targetFPS
		if resUpdated && targetW > 0 && targetH > 0 {
			s.appliedMaxWidth = targetW
			s.appliedMaxHeight = targetH
			s.startedAtRelayRes = true
		}
	}
	s.mu.Unlock()

	if resUpdated && targetW > 0 && targetH > 0 {
		s.logf("[session] live stream throttled+resized (%s, rtt=%.0fms) -> %dx%d cap=%dMbps fps=%d",
			reason, rttMs, targetW, targetH, targetCap, targetFPS)
	} else {
		s.logf("[session] live stream throttled (%s, rtt=%.0fms) -> cap=%dMbps fps=%d", reason, rttMs, targetCap, targetFPS)
	}
	return resUpdated, nil
}

// restoreDirectStreamProfile lifts relay throttling live via POST /api/sessions/<id>/stream
// once Direct P2P is established (20 Mbps cap for WAN/5G Direct >=12ms, uncapped for LAN).
func (s *RelaySession) restoreDirectStreamProfile(rttMs float64, reason string) (int, error) {
	capMbps, _, err := s.restoreDirectStreamProfileWithOptions(rttMs, reason, false)
	return capMbps, err
}

func (s *RelaySession) restoreDirectStreamProfileWithOptions(rttMs float64, reason string, includeResolution bool) (int, bool, error) {
	s.mu.Lock()
	baseURL := s.hostBaseURL
	sid := s.sessionID
	userCap := s.userMaxBitrateMbps
	userFPS := s.userFPS
	userMaxW := s.userMaxWidth
	userMaxH := s.userMaxHeight
	autoRes := s.autoResolution
	alreadyAppliedCap := s.appliedBitrateMbps
	alreadyAppliedFPS := s.appliedFPS
	alreadyAppliedW := s.appliedMaxWidth
	alreadyAppliedH := s.appliedMaxHeight
	s.mu.Unlock()

	if baseURL == "" || sid == "" {
		return 0, false, nil
	}

	targetCap := userCap // 0 means uncapped (null in JSON)
	onCellular := s.node != nil && s.node.IsOnCellular()
	if activeLeg := s.activeDirectLeg(6 * time.Second); activeLeg != nil &&
		(activeLeg.kind == directLegUSB || activeLeg.kind == directLegLAN) {
		onCellular = false
	}
	autoDirectCap := directTargetBitrateMbps(rttMs, onCellular)
	if autoDirectCap > 0 && (targetCap == 0 || targetCap > autoDirectCap) {
		targetCap = autoDirectCap
	}
	targetFPS := normalizeSupportedFPS(userFPS)
	if targetFPS <= 0 {
		targetFPS = 60
	}
	targetW, targetH := 0, 0
	if includeResolution && autoRes {
		targetW, targetH = directTargetResolution(rttMs, onCellular, userMaxW, userMaxH)
	}

	resDiffers := targetW > 0 && targetH > 0 && (alreadyAppliedW != targetW || alreadyAppliedH != targetH)
	if alreadyAppliedCap == targetCap && alreadyAppliedFPS == targetFPS && !resDiffers {
		s.mu.Lock()
		s.throttledForRelay = false
		if targetW > 0 && targetH > 0 {
			s.startedAtRelayRes = false
		}
		s.mu.Unlock()
		return targetCap, targetW > 0 && targetH > 0, nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	resUpdated, err := s.postStreamUpdate(ctx, baseURL, sid, targetCap, targetFPS, targetW, targetH)
	if err != nil {
		return 0, false, err
	}

	s.mu.Lock()
	if s.sessionID == sid {
		s.throttledForRelay = false
		s.appliedBitrateMbps = targetCap
		s.appliedFPS = targetFPS
		if resUpdated && targetW > 0 && targetH > 0 {
			s.appliedMaxWidth = targetW
			s.appliedMaxHeight = targetH
			s.startedAtRelayRes = false
		}
	}
	s.mu.Unlock()

	if resUpdated && targetW > 0 && targetH > 0 {
		s.logf("[session] live stream restored+resized (%s, rtt=%.0fms) -> %dx%d cap=%dMbps fps=%d",
			reason, rttMs, targetW, targetH, targetCap, targetFPS)
	} else {
		s.logf("[session] live stream restored (%s, rtt=%.0fms) -> cap=%dMbps fps=%d", reason, rttMs, targetCap, targetFPS)
	}
	return targetCap, resUpdated, nil
}

func (s *RelaySession) postStreamUpdate(ctx context.Context, baseURL, sessionID string, maxBitrateMbps int, fps int, maxWidth int, maxHeight int) (bool, error) {
	s.mu.Lock()
	client := s.httpClientOverride
	s.mu.Unlock()
	if client == nil {
		var err error
		client, err = s.node.HTTPClient(false)
		if err != nil {
			return false, err
		}
	}

	body := map[string]any{
		"updateBitrate": true,
		"fps":           normalizeSupportedFPS(fps),
	}
	if maxBitrateMbps > 0 {
		body["maxBitrateMbps"] = maxBitrateMbps
	} else {
		body["maxBitrateMbps"] = nil
	}
	if maxWidth > 0 && maxHeight > 0 {
		body["maxWidth"] = maxWidth
		body["maxHeight"] = maxHeight
	}
	raw, err := json.Marshal(body)
	if err != nil {
		return false, err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, baseURL+"/api/sessions/"+sessionID+"/stream", bytes.NewReader(raw))
	if err != nil {
		return false, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", baseURL)

	resp, err := client.Do(req)
	if err != nil {
		return false, err
	}
	defer resp.Body.Close()
	respBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return false, fmt.Errorf("POST /stream HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(respBytes)))
	}
	var ack struct {
		ResolutionUpdated bool `json:"resolutionUpdated"`
	}
	_ = json.Unmarshal(respBytes, &ack)
	return ack.ResolutionUpdated, nil
}

func (s *RelaySession) pollHostStats(ctx context.Context, baseURL string) {
	s.mu.Lock()
	sid := s.sessionID
	client := s.httpClientOverride
	s.mu.Unlock()
	if baseURL == "" || sid == "" {
		return
	}
	if client == nil {
		var err error
		client, err = s.node.HTTPClient(false)
		if err != nil {
			return
		}
	}
	reqCtx, cancel := context.WithTimeout(ctx, 1200*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, baseURL+"/api/sessions/"+sid+"/stats", nil)
	if err != nil {
		return
	}
	req.Header.Set("Origin", baseURL)
	resp, err := client.Do(req)
	if err != nil {
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 16*1024))
	if err != nil {
		return
	}
	var hostStats struct {
		TransportBackend      string `json:"transportBackend"`
		EncoderImplementation string `json:"encoderImplementation"`
		FecOverheadPct        int    `json:"fecOverheadPct"`
		FecPacketsSent        uint64 `json:"fecPacketsSent"`
	}
	if json.Unmarshal(raw, &hostStats) != nil {
		return
	}
	s.pathMu.Lock()
	if hostStats.TransportBackend != "" {
		s.hostTransportBackend = hostStats.TransportBackend
	}
	if hostStats.EncoderImplementation != "" {
		s.hostEncoder = hostStats.EncoderImplementation
	}
	s.hostFecOverheadPct = hostStats.FecOverheadPct
	s.hostFecPacketsSent = hostStats.FecPacketsSent
	s.pathMu.Unlock()
}

func (s *RelaySession) pathMonitorLoop(ctx context.Context, baseURL string) {
	s.pathMu.Lock()
	sawRelay := s.lastPath != nil && !s.lastPath.Direct && strings.HasPrefix(s.lastPath.NetworkPath, "relay:")
	s.pathMu.Unlock()

	probe := func() bool {
		probeCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		info, err := s.node.ProbePeerPath(probeCtx, baseURL)
		cancel()
		if activeLeg := s.activeDirectLeg(6 * time.Second); activeLeg != nil {
			ep := ""
			if r := activeLeg.RemoteAddr(); r != nil {
				ep = r.String()
			}
			estRTT := 12.0
			switch activeLeg.kind {
			case directLegUSB:
				estRTT = 1.0
			case directLegLAN:
				estRTT = 2.0
			case directLegWAN:
				if s.node != nil && s.node.IsOnCellular() {
					estRTT = 25.0
				}
			}
			info = &PeerPathInfo{
				Direct:      true,
				NetworkPath: "direct:" + activeLeg.kind,
				Endpoint:    ep,
				RTTMs:       estRTT,
			}
			err = nil
		}
		if err != nil || info == nil {
			return sawRelay
		}
		s.pathMu.Lock()
		s.lastPath = info
		if info.RTTMs > 0 {
			now := time.Now()
			s.rttHistory = append(s.rttHistory, rttSample{at: now, rttMs: info.RTTMs})
			cutoff := now.Add(-30 * time.Second)
			keep := 0
			for keep < len(s.rttHistory) && s.rttHistory[keep].at.Before(cutoff) {
				keep++
			}
			if keep > 0 {
				s.rttHistory = append([]rttSample(nil), s.rttHistory[keep:]...)
			}
		}
		s.pathMu.Unlock()

		s.pollHostStats(ctx, baseURL)

		isRelay := !info.Direct && strings.HasPrefix(info.NetworkPath, "relay:")
		if isRelay {
			justDegraded := !sawRelay
			sawRelay = true
			if err := s.applyRelayThrottle("path-degraded-to-relay", info.RTTMs); err != nil {
				s.logf("[session] relay throttle failed: %v", err)
			}
			var shouldDowngradeRes bool
			s.mu.Lock()
			if s.relaySince.IsZero() {
				s.relaySince = time.Now()
			}
			// If a 4K Direct session falls back to DERP Relay and cannot punch P2P within 6s
			// (e.g. Double Symmetric NAT), first attempt a live zero-reconnect resolution downgrade
			// via POST /stream; fall back to Swift reconnect only for older hosts.
			if s.autoResolution && !s.startedAtRelayRes && !s.sentSustainedRelay && time.Since(s.relaySince) >= 6*time.Second {
				s.sentSustainedRelay = true
				shouldDowngradeRes = true
			}
			s.mu.Unlock()

			if justDegraded {
				s.logf("[session] path degraded -> %s (%.0fms); throttled stream to protect DERP + Disco", info.NetworkPath, info.RTTMs)
				s.emitControl(map[string]any{
					"type":        "path-degraded-to-relay",
					"networkPath": info.NetworkPath,
					"rttMs":       info.RTTMs,
				})
			}
			if shouldDowngradeRes {
				resUpdated, err := s.applyRelayThrottleWithOptions("sustained-relay-live-resize", info.RTTMs, true)
				if err == nil && resUpdated {
					s.logf("[session] sustained relay >6s (%s, %.0fms); downgraded resolution live without reconnect", info.NetworkPath, info.RTTMs)
					s.emitControl(map[string]any{
						"type":        "path-live-resized",
						"networkPath": info.NetworkPath,
						"rttMs":       info.RTTMs,
					})
				} else {
					s.logf("[session] sustained relay >6s on 4K session (%s, %.0fms); requesting resolution downgrade", info.NetworkPath, info.RTTMs)
					s.emitControl(map[string]any{
						"type":        "path-sustained-relay",
						"networkPath": info.NetworkPath,
						"rttMs":       info.RTTMs,
					})
				}
			}
			return true
		}

		if info.Direct {
			s.mu.Lock()
			s.relaySince = time.Time{}
			s.sentSustainedRelay = false
			wasThrottled := s.throttledForRelay
			startedRelayRes := s.startedAtRelayRes
			s.mu.Unlock()

			if sawRelay || wasThrottled {
				sawRelay = false
				if startedRelayRes {
					restoredCap, resUpdated, err := s.restoreDirectStreamProfileWithOptions(info.RTTMs, "path-upgraded-live-resize", true)
					if err == nil && resUpdated {
						s.logf("[session] path upgraded relay -> Direct P2P (%s, %.0fms); upgraded resolution live without reconnect", info.Endpoint, info.RTTMs)
						s.emitControl(map[string]any{
							"type":              "path-restored-direct",
							"endpoint":          info.Endpoint,
							"rttMs":             info.RTTMs,
							"bitrateMbps":       restoredCap,
							"resolutionUpdated": true,
						})
					} else {
						s.logf("[session] path upgraded relay -> Direct P2P (%s, %.0fms); notifying UI for resolution upgrade", info.Endpoint, info.RTTMs)
						s.emitControl(map[string]any{
							"type":     "path-upgraded-to-direct",
							"endpoint": info.Endpoint,
							"rttMs":    info.RTTMs,
						})
					}
				} else {
					restoredCap, err := s.restoreDirectStreamProfile(info.RTTMs, "path-restored-direct")
					if err != nil {
						s.logf("[session] live restore after P2P upgrade failed: %v", err)
					}
					s.emitControl(map[string]any{
						"type":        "path-restored-direct",
						"endpoint":    info.Endpoint,
						"rttMs":       info.RTTMs,
						"bitrateMbps": restoredCap,
					})
				}
			}
		}
		return false
	}

	onRelay := sawRelay
	select {
	case <-ctx.Done():
		return
	case <-time.After(400 * time.Millisecond):
		onRelay = probe()
	}

	for {
		interval := 3 * time.Second
		if onRelay {
			// Faster Disco ping cadence while on DERP relay to accelerate 5G P2P hole-punching.
			interval = 2 * time.Second
		}
		timer := time.NewTimer(interval)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-s.probeTrigger:
			timer.Stop()
			onRelay = probe()
		case <-timer.C:
			onRelay = probe()
		}
	}
}

func (s *RelaySession) Stats() RelayStats {
	s.mu.Lock()
	relay := s.relay
	legs := append([]*DirectRelayLeg(nil), s.directLegs...)
	sid := s.sessionID
	s.mu.Unlock()

	out := RelayStats{
		Active:    relay != nil,
		SessionID: sid,
	}
	if relay != nil {
		c := relay.Counters()
		for _, leg := range legs {
			lc := leg.Counters()
			c.TXPackets += lc.TXPackets
			c.RXPackets += lc.RXPackets
			c.TXBytes += lc.TXBytes
			c.RXBytes += lc.RXBytes
			c.TXErrors += lc.TXErrors
			c.RXErrors += lc.RXErrors
		}
		out.Counters = c
	}

	s.pathMu.Lock()
	lp := s.lastPath
	hostBackend := s.hostTransportBackend
	hostEncoder := s.hostEncoder
	hostFecPct := s.hostFecOverheadPct
	hostFecPkts := s.hostFecPacketsSent
	var peak float64
	cutoff := time.Now().Add(-30 * time.Second)
	for _, sample := range s.rttHistory {
		if !sample.at.Before(cutoff) && sample.rttMs > peak {
			peak = sample.rttMs
		}
	}
	s.pathMu.Unlock()

	out.HostTransportBackend = hostBackend
	out.HostEncoder = hostEncoder
	out.HostFecOverheadPct = hostFecPct
	out.HostFecPacketsSent = hostFecPkts

	if lp != nil {
		out.Direct = lp.Direct
		out.NetworkPath = lp.NetworkPath
		out.Endpoint = lp.Endpoint
		out.RTTMs = lp.RTTMs
		if peak == 0 {
			peak = lp.RTTMs
		}
		out.PeakRTTMs = peak
	}
	if activeLeg := pickActiveDirectLeg(legs, 6*time.Second); activeLeg != nil {
		out.Direct = true
		out.NetworkPath = "direct:" + activeLeg.kind
		if r := activeLeg.RemoteAddr(); r != nil {
			out.Endpoint = r.String()
		}
		switch activeLeg.kind {
		case directLegUSB:
			out.RTTMs = 1
		case directLegLAN:
			if out.RTTMs <= 0 || out.RTTMs > 20 {
				out.RTTMs = 2
			}
		}
	}
	return out
}

func (s *RelaySession) activeDirectLeg(within time.Duration) *DirectRelayLeg {
	s.mu.Lock()
	legs := append([]*DirectRelayLeg(nil), s.directLegs...)
	s.mu.Unlock()
	return pickActiveDirectLeg(legs, within)
}

func pickActiveDirectLeg(legs []*DirectRelayLeg, within time.Duration) *DirectRelayLeg {
	for _, want := range []string{directLegUSB, directLegLAN, directLegWAN} {
		for _, leg := range legs {
			if leg != nil && leg.kind == want && leg.HasRecentMedia(within) {
				return leg
			}
		}
	}
	return nil
}

func buildOfferCandidates(tsIP netip.Addr, tsPort int, legs []*DirectRelayLeg) []SDPCandidate {
	cands := []SDPCandidate{
		{IP: tsIP.Unmap(), Port: tsPort, Priority: prioOfferTailscale, Type: "host"},
	}
	wanIdx := 0
	for _, leg := range legs {
		if leg == nil || leg.osPort <= 0 {
			continue
		}
		switch leg.kind {
		case directLegUSB:
			if leg.localIP.IsValid() {
				cands = append(cands, SDPCandidate{
					IP: leg.localIP, Port: leg.osPort, Priority: prioOfferUSB, Type: "host",
				})
			}
		case directLegLAN:
			if leg.localIP.IsValid() {
				cands = append(cands, SDPCandidate{
					IP: leg.localIP, Port: leg.osPort, Priority: prioOfferLAN, Type: "host",
				})
			}
		case directLegWAN:
			if leg.natHint != nil && leg.natHint.BasePort > 0 {
				if pubIP, err := netip.ParseAddr(leg.natHint.PublicIP); err == nil {
					prio := prioOfferWAN
					if wanIdx > 0 {
						prio = prioOfferWANAlt
					}
					wanIdx++
					cands = append(cands, SDPCandidate{
						IP: pubIP.Unmap(), Port: leg.natHint.BasePort, Priority: prio,
						Type: "srflx", RelIP: leg.localIP, RelPort: leg.osPort,
					})
				}
			}
		}
	}
	return cands
}

func buildAnswerCandidates(tsLocalPort int, legs []*DirectRelayLeg) []SDPCandidate {
	lo := netip.AddrFrom4([4]byte{127, 0, 0, 1})
	cands := make([]SDPCandidate, 0, len(legs)+1)
	if len(legs) == 0 {
		return []SDPCandidate{{IP: lo, Port: tsLocalPort, Priority: 2122260223, Type: "host"}}
	}
	wanIdx := 0
	for _, leg := range legs {
		if leg == nil {
			continue
		}
		lp := leg.LocalPort()
		if lp <= 0 {
			continue
		}
		var prio uint32
		switch leg.kind {
		case directLegUSB:
			prio = prioAnswerUSB
		case directLegLAN:
			prio = prioAnswerLAN
		case directLegWAN:
			prio = prioAnswerWAN
			if wanIdx > 0 {
				prio = prioAnswerWANAlt
			}
			wanIdx++
		default:
			prio = prioAnswerWANAlt
		}
		cands = append(cands, SDPCandidate{IP: lo, Port: lp, Priority: prio, Type: "host"})
	}
	cands = append(cands, SDPCandidate{IP: lo, Port: tsLocalPort, Priority: prioAnswerTailscale, Type: "host"})
	return cands
}

func (s *RelaySession) Close() {
	s.mu.Lock()
	cancel := s.cancel
	relay := s.relay
	legs := s.directLegs
	baseURL := s.hostBaseURL
	sid := s.sessionID
	s.cancel = nil
	s.relay = nil
	s.directLegs = nil
	s.hostBaseURL = ""
	s.sessionID = ""
	s.throttledForRelay = false
	s.startedAtRelayRes = false
	s.autoResolution = false
	s.relaySince = time.Time{}
	s.sentSustainedRelay = false
	s.appliedBitrateMbps = -1
	s.appliedFPS = 0
	s.appliedMaxWidth = 0
	s.appliedMaxHeight = 0
	s.userMaxWidth = 0
	s.userMaxHeight = 0
	s.mu.Unlock()

	s.pathMu.Lock()
	s.hostTransportBackend = ""
	s.hostEncoder = ""
	s.hostFecOverheadPct = 0
	s.hostFecPacketsSent = 0
	s.pathMu.Unlock()

	if cancel != nil {
		cancel()
	}
	for _, leg := range legs {
		leg.Close()
	}
	if relay != nil {
		relay.Close()
	}
	if baseURL != "" && sid != "" {
		// Best-effort DELETE /api/sessions/<id> so remote host stops capture immediately.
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
