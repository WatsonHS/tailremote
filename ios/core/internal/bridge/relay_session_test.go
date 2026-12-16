package bridge

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"testing"
)

func TestRelaySessionDynamicThrottleAndDirectRestore(t *testing.T) {
	type streamCall struct {
		Path   string
		Origin string
		Body   map[string]any
	}
	var mu sync.Mutex
	var calls []streamCall

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var body map[string]any
		_ = json.Unmarshal(raw, &body)
		mu.Lock()
		calls = append(calls, streamCall{
			Path:   r.URL.Path,
			Origin: r.Header.Get("Origin"),
			Body:   body,
		})
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	}))
	defer srv.Close()

	var controlEvents []map[string]any
	var ctrlMu sync.Mutex
	node := NewNode(NodeCallbacks{})
	rs := NewRelaySession(node, RelayCallbacks{
		OnControl: func(rawJSON string) {
			var obj map[string]any
			if json.Unmarshal([]byte(rawJSON), &obj) == nil {
				ctrlMu.Lock()
				controlEvents = append(controlEvents, obj)
				ctrlMu.Unlock()
			}
		},
	})

	// Simulate an active 4K60 uncapped LAN session.
	rs.mu.Lock()
	rs.hostBaseURL = srv.URL
	rs.sessionID = "sess-42"
	rs.userMaxBitrateMbps = 0 // uncapped Auto
	rs.userFPS = 60
	rs.appliedBitrateMbps = 0
	rs.appliedFPS = 60
	rs.httpClientOverride = srv.Client()
	rs.mu.Unlock()

	// 1) Switch to Cellular pdp_ip0 -> must immediately pre-throttle conservatively to 2 Mbps / 30 fps.
	rs.OnPhysicalInterfaceSwitched("pdp_ip0")

	mu.Lock()
	if len(calls) != 1 {
		mu.Unlock()
		t.Fatalf("expected 1 stream update on cellular switch, got %d", len(calls))
	}
	c0 := calls[0]
	mu.Unlock()

	if c0.Path != "/api/sessions/sess-42/stream" {
		t.Fatalf("unexpected stream path: %s", c0.Path)
	}
	if c0.Origin != srv.URL {
		t.Fatalf("expected Origin=%s, got %s", srv.URL, c0.Origin)
	}
	if c0.Body["updateBitrate"] != true || c0.Body["maxBitrateMbps"] != float64(2) || c0.Body["fps"] != float64(30) {
		t.Fatalf("unexpected cellular throttle body: %#v", c0.Body)
	}

	ctrlMu.Lock()
	if len(controlEvents) != 1 || controlEvents[0]["type"] != "path-degraded-to-relay" {
		ctrlMu.Unlock()
		t.Fatalf("expected path-degraded-to-relay control event, got %#v", controlEvents)
	}
	ctrlMu.Unlock()

	// 2) Duplicate high-RTT relay throttle should be a no-op (no HTTP spam).
	if err := rs.applyRelayThrottle("duplicate", 350.0); err != nil {
		t.Fatalf("duplicate applyRelayThrottle: %v", err)
	}
	mu.Lock()
	if len(calls) != 1 {
		mu.Unlock()
		t.Fatalf("expected duplicate throttle to be deduplicated, got %d calls", len(calls))
	}
	mu.Unlock()

	// 2b) Low-RTT regional DERP (50ms) lifts relay cap to 5 Mbps / 30 fps.
	if err := rs.applyRelayThrottle("regional-derp", 50.0); err != nil {
		t.Fatalf("regional applyRelayThrottle: %v", err)
	}
	mu.Lock()
	cRegional := calls[len(calls)-1]
	mu.Unlock()
	if cRegional.Body["maxBitrateMbps"] != float64(5) || cRegional.Body["fps"] != float64(30) {
		t.Fatalf("expected regional DERP cap=5 fps=30, got %#v", cRegional.Body)
	}

	// 3) Upgrade to 5G Cellular Direct P2P (35ms RTT, pdp_ip0) -> restore to 8 Mbps / 60 fps.
	SetDefaultInterface("pdp_ip0")
	capCell, err := rs.restoreDirectStreamProfile(35.0, "5g-direct")
	if err != nil {
		t.Fatalf("restoreDirectStreamProfile(5G): %v", err)
	}
	if capCell != 8 {
		t.Fatalf("expected 5G cellular direct cap=8, got %d", capCell)
	}
	mu.Lock()
	c1 := calls[len(calls)-1]
	mu.Unlock()
	if c1.Body["updateBitrate"] != true || c1.Body["maxBitrateMbps"] != float64(8) || c1.Body["fps"] != float64(60) {
		t.Fatalf("unexpected 5G restore body: %#v", c1.Body)
	}

	// 3b) Wi-Fi WAN Direct P2P (18ms RTT, en0) -> restore to 15 Mbps / 60 fps.
	SetDefaultInterface("en0")
	capWAN, err := rs.restoreDirectStreamProfile(18.0, "wifi-wan-direct")
	if err != nil {
		t.Fatalf("restoreDirectStreamProfile(WiFi WAN): %v", err)
	}
	if capWAN != 15 {
		t.Fatalf("expected Wi-Fi WAN direct cap=15, got %d", capWAN)
	}

	// 4) Return to Wi-Fi LAN Direct P2P (3ms RTT, en0) -> lift cap (null) and keep 60 fps.
	capLAN, err := rs.restoreDirectStreamProfile(3.0, "lan-direct")
	if err != nil {
		t.Fatalf("restoreDirectStreamProfile(LAN): %v", err)
	}
	if capLAN != 0 {
		t.Fatalf("expected LAN direct cap=0 (uncapped), got %d", capLAN)
	}
	mu.Lock()
	c2 := calls[len(calls)-1]
	mu.Unlock()
	if c2.Body["updateBitrate"] != true || c2.Body["maxBitrateMbps"] != nil || c2.Body["fps"] != float64(60) {
		t.Fatalf("unexpected LAN restore body: %#v", c2.Body)
	}

	// 5) Data Saver (user cap = 3 Mbps) must NEVER exceed 3 Mbps on regional relay OR direct restore.
	rs.mu.Lock()
	rs.userMaxBitrateMbps = 3
	rs.appliedBitrateMbps = 3
	rs.appliedFPS = 60
	rs.mu.Unlock()

	if err := rs.applyRelayThrottle("datasaver-relay", 50.0); err != nil {
		t.Fatalf("datasaver applyRelayThrottle: %v", err)
	}
	mu.Lock()
	c3 := calls[len(calls)-1]
	mu.Unlock()
	if c3.Body["maxBitrateMbps"] != float64(3) || c3.Body["fps"] != float64(30) {
		t.Fatalf("expected data-saver relay cap=3 fps=30, got %#v", c3.Body)
	}

	capDS, err := rs.restoreDirectStreamProfile(30.0, "datasaver-direct")
	if err != nil {
		t.Fatalf("datasaver restoreDirectStreamProfile: %v", err)
	}
	if capDS != 3 {
		t.Fatalf("expected data-saver direct cap=3, got %d", capDS)
	}
}

func TestRelaySessionRenegotiateIceRestartAndFallback(t *testing.T) {
	var paths []string
	var receivedOffer string
	var mu sync.Mutex
	allowRenegotiate := true

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var body map[string]any
		_ = json.Unmarshal(raw, &body)
		mu.Lock()
		paths = append(paths, r.URL.Path)
		if s, ok := body["sdp"].(string); ok {
			receivedOffer = s
		}
		allow := allowRenegotiate
		mu.Unlock()

		if strings.HasSuffix(r.URL.Path, "/renegotiate") && !allow {
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte(`{"error":"Unknown endpoint."}`))
			return
		}
		ansSDP := "v=0\r\n" +
			"o=- 1 3 IN IP4 0.0.0.0\r\n" +
			"s=-\r\n" +
			"t=0 0\r\n" +
			"m=video 9 UDP/TLS/RTP/SAVPF 96\r\n" +
			"c=IN IP4 0.0.0.0\r\n" +
			"a=ice-ufrag:newans\r\n" +
			"a=ice-pwd:newanspassword1234567890\r\n" +
			"a=candidate:1 1 udp 2130706431 100.64.0.2 54321 typ host\r\n"
		w.WriteHeader(http.StatusOK)
		_ = json.NewEncoder(w).Encode(map[string]string{"sdp": ansSDP})
	}))
	defer srv.Close()

	localConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen local: %v", err)
	}
	tsConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		localConn.Close()
		t.Fatalf("listen ts: %v", err)
	}
	relay, err := NewUDPRelayFromConns(localConn, tsConn, netip.MustParseAddr("100.64.0.1"), nil, nil)
	if err != nil {
		localConn.Close()
		tsConn.Close()
		t.Fatalf("NewUDPRelayFromConns: %v", err)
	}
	defer relay.Close()

	rs := NewRelaySession(NewNode(NodeCallbacks{}), RelayCallbacks{})
	rs.mu.Lock()
	rs.relay = relay
	rs.hostBaseURL = srv.URL
	rs.sessionID = "sess-ice"
	rs.httpClientOverride = srv.Client()
	rs.mu.Unlock()

	offerSDP := "v=0\r\n" +
		"o=- 1 3 IN IP4 127.0.0.1\r\n" +
		"s=-\r\n" +
		"t=0 0\r\n" +
		"m=video 9 UDP/TLS/RTP/SAVPF 96\r\n" +
		"c=IN IP4 127.0.0.1\r\n" +
		"a=ice-ufrag:newoffer\r\n" +
		"a=ice-pwd:newofferpassword1234567890\r\n" +
		"a=candidate:1 1 udp 2130706431 127.0.0.1 41234 typ host\r\n"

	// 1) Primary /renegotiate route succeeds and updates loopback + remote UDP addresses.
	ans, err := rs.RenegotiateOffer(offerSDP)
	if err != nil {
		t.Fatalf("RenegotiateOffer failed: %v", err)
	}
	if !strings.Contains(receivedOffer, "100.64.0.1") {
		t.Fatalf("expected rewritten offer to carry tsnet IP 100.64.0.1, got:\n%s", receivedOffer)
	}
	if !strings.Contains(ans, "127.0.0.1") {
		t.Fatalf("expected rewritten answer to carry loopback IP 127.0.0.1, got:\n%s", ans)
	}
	if lp := relay.LocalPeerAddr(); lp == nil || lp.Port != 41234 {
		t.Fatalf("expected relay local peer port 41234, got %v", lp)
	}
	if rp := relay.RemoteAddr(); rp == nil || rp.Port != 54321 {
		t.Fatalf("expected relay remote peer port 54321, got %v", rp)
	}

	// 2) Older host returning 404 on /renegotiate cleanly falls back to /audio.
	mu.Lock()
	allowRenegotiate = false
	paths = nil
	mu.Unlock()
	if _, err := rs.RenegotiateOffer(offerSDP); err != nil {
		t.Fatalf("RenegotiateOffer /audio fallback failed: %v", err)
	}
	mu.Lock()
	gotPaths := append([]string(nil), paths...)
	mu.Unlock()
	if len(gotPaths) != 2 || gotPaths[0] != "/api/sessions/sess-ice/renegotiate" || gotPaths[1] != "/api/sessions/sess-ice/audio" {
		t.Fatalf("expected [/renegotiate, /audio] fallback sequence, got %v", gotPaths)
	}
}

func TestRelaySessionLiveResolutionUpgradeAndHostStats(t *testing.T) {
	var mu sync.Mutex
	var bodies []map[string]any
	modernHost := true

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/sessions/sess-live/stream":
			raw, _ := io.ReadAll(r.Body)
			var body map[string]any
			_ = json.Unmarshal(raw, &body)
			mu.Lock()
			bodies = append(bodies, body)
			isModern := modernHost
			mu.Unlock()
			w.WriteHeader(http.StatusOK)
			if isModern {
				_, _ = w.Write([]byte(`{"resolutionUpdated":true}`))
			} else {
				_, _ = w.Write([]byte(`{}`))
			}
		case "/api/sessions/sess-live/stats":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"transportBackend":"tailcore","encoderImplementation":"VideoToolbox HEVC","fecOverheadPct":14,"fecPacketsSent":210}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	node := NewNode(NodeCallbacks{})
	rs := NewRelaySession(node, RelayCallbacks{})
	rs.mu.Lock()
	rs.hostBaseURL = srv.URL
	rs.sessionID = "sess-live"
	rs.autoResolution = true
	rs.userFPS = 60
	rs.userMaxWidth = 3840
	rs.userMaxHeight = 2160
	rs.appliedBitrateMbps = 0
	rs.appliedFPS = 60
	rs.appliedMaxWidth = 3840
	rs.appliedMaxHeight = 2160
	rs.httpClientOverride = srv.Client()
	rs.mu.Unlock()

	// 1) Modern host: sustained overseas DERP downgrades resolution live to 1280x720@30fps without reconnect.
	resDown, err := rs.applyRelayThrottleWithOptions("sustained-relay", 240.0, true)
	if err != nil || !resDown {
		t.Fatalf("expected live relay resize on modern host, got resDown=%v err=%v", resDown, err)
	}
	mu.Lock()
	b0 := bodies[len(bodies)-1]
	mu.Unlock()
	if b0["maxWidth"] != float64(1280) || b0["maxHeight"] != float64(720) || b0["maxBitrateMbps"] != float64(2) {
		t.Fatalf("unexpected live relay downgrade payload: %#v", b0)
	}

	// 2) Modern host: upgrade back to LAN Direct P2P (4ms, en0) lifts resolution live back to 3840x2160@60fps.
	SetDefaultInterface("en0")
	capLAN, resUp, err := rs.restoreDirectStreamProfileWithOptions(4.0, "direct-live-upgrade", true)
	if err != nil || !resUp || capLAN != 0 {
		t.Fatalf("expected live direct resize to uncapped 4K, got cap=%d resUp=%v err=%v", capLAN, resUp, err)
	}
	mu.Lock()
	b1 := bodies[len(bodies)-1]
	mu.Unlock()
	if b1["maxWidth"] != float64(3840) || b1["maxHeight"] != float64(2160) || b1["maxBitrateMbps"] != nil {
		t.Fatalf("unexpected live direct upgrade payload: %#v", b1)
	}

	// 3) Legacy host returning `{}` must report resUpdated=false so iOS falls back to reconnect.
	mu.Lock()
	modernHost = false
	mu.Unlock()
	resLegacy, err := rs.applyRelayThrottleWithOptions("legacy-relay", 60.0, true)
	if err != nil || resLegacy {
		t.Fatalf("expected resUpdated=false on legacy host, got resLegacy=%v err=%v", resLegacy, err)
	}

	// 4) Host /stats polling populates transportBackend + FEC telemetry into RelayStats.
	rs.pollHostStats(t.Context(), srv.URL)
	st := rs.Stats()
	if st.HostTransportBackend != "tailcore" || st.HostEncoder != "VideoToolbox HEVC" || st.HostFecOverheadPct != 14 || st.HostFecPacketsSent != 210 {
		t.Fatalf("unexpected host telemetry in RelayStats: %+v", st)
	}
}
