package bridge

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"math/rand/v2"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/net/netmon"
	"tailscale.com/net/netns"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

const DefaultTailRemotePort = 7443

type NodeConfig struct {
	StateDir   string `json:"stateDir"`
	Hostname   string `json:"hostname"`
	AuthKey    string `json:"authKey,omitempty"`
	ControlURL string `json:"controlURL,omitempty"`
	Ephemeral  bool   `json:"ephemeral,omitempty"`
}

type NodeStatus struct {
	State        string   `json:"state"` // stopped, starting, needs_login, needs_machine_auth, running, error
	TailscaleIPs []string `json:"tailscaleIPs"`
	SelfDNSName  string   `json:"selfDNSName"`
	SelfName     string   `json:"selfName"`
	TailnetName  string   `json:"tailnetName"`
	LoginName    string   `json:"loginName"`
	AuthURL      string   `json:"authURL,omitempty"`
	Error        string   `json:"error,omitempty"`
}

type DisplayInfo struct {
	ID          string  `json:"id"`
	Name        string  `json:"name"`
	Width       int     `json:"width"`
	Height      int     `json:"height"`
	PixelWidth  int     `json:"pixelWidth"`
	PixelHeight int     `json:"pixelHeight"`
	RefreshRate float64 `json:"refreshRate"`
	Primary     bool    `json:"primary"`
	IsVirtual   bool    `json:"isVirtual"`
}

type WakeablePeer struct {
	Name      string `json:"name"`
	MAC       string `json:"mac"`
	Broadcast string `json:"broadcast,omitempty"`
	RelayHost string `json:"relayHost,omitempty"`
}

type HostStatus struct {
	Name            string         `json:"name"`
	Platform        string         `json:"platform"`
	URL             string         `json:"url"`
	Connections     int            `json:"connections"`
	Displays        []DisplayInfo  `json:"displays"`
	Codecs          []string       `json:"codecs"`
	ScreenRecording bool           `json:"screenRecording"`
	Accessibility   bool           `json:"accessibility"`
	WakeablePeers   []WakeablePeer `json:"wakeablePeers,omitempty"`
	LastError       string         `json:"lastSessionError,omitempty"`
}

type DiscoveredHost struct {
	ID                  string        `json:"id"`
	Name                string        `json:"name"`
	HostName            string        `json:"hostName"`
	DNSName             string        `json:"dnsName"`
	OS                  string        `json:"os"`
	TailscaleIP         string        `json:"tailscaleIP"`
	Online              bool          `json:"online"`
	NetworkPath         string        `json:"networkPath"` // "direct", "relay:xxx", or ""
	URL                 string        `json:"url"`
	TailRemoteAvailable bool          `json:"tailRemoteAvailable"`
	ProbeLatencyMs      int64         `json:"probeLatencyMs"`
	ProbeError          string        `json:"probeError,omitempty"`
	Platform            string        `json:"platform,omitempty"`
	Displays            []DisplayInfo `json:"displays,omitempty"`
	Codecs              []string      `json:"codecs,omitempty"`
	Connections         int           `json:"connections"`
}

type NodeCallbacks struct {
	OnNodeStatus func(status NodeStatus)
	OnAuthURL    func(authURL string)
	OnLog        func(line string)
}

type Node struct {
	mu                 sync.Mutex
	srv                *tsnet.Server
	lc                 *local.Client
	cfg                NodeConfig
	status             NodeStatus
	callbacks          NodeCallbacks
	onInterfaceChanged func(ifName string)
	watchCancel        context.CancelFunc
	httpClient         *http.Client
	directClient       *http.Client
	rebindGen          atomic.Uint64
}

// SetOnPhysicalInterfaceChanged registers a listener invoked whenever the active physical
// network interface switches (e.g. Wi-Fi en0 <-> Cellular pdp_ip0).
func (n *Node) SetOnPhysicalInterfaceChanged(fn func(ifName string)) {
	n.mu.Lock()
	n.onInterfaceChanged = fn
	n.mu.Unlock()
}

func NewNode(cb NodeCallbacks) *Node {
	return &Node{
		callbacks: cb,
		status: NodeStatus{
			State:        "stopped",
			TailscaleIPs: []string{},
		},
		directClient: &http.Client{
			Timeout: 6 * time.Second,
			Transport: &http.Transport{
				TLSClientConfig: &tls.Config{InsecureSkipVerify: true},
			},
		},
	}
}

func (n *Node) logf(format string, args ...any) {
	if n.callbacks.OnLog != nil {
		n.callbacks.OnLog(fmt.Sprintf(format, args...))
	}
}

func sanitizeHostname(raw string) string {
	raw = strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	for _, r := range raw {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' {
			b.WriteRune(r)
		} else if r == ' ' || r == '_' || r == '.' {
			b.WriteRune('-')
		}
	}
	res := strings.Trim(b.String(), "-")
	if res == "" {
		return "tailremote-ios"
	}
	if len(res) > 48 {
		res = strings.TrimRight(res[:48], "-")
	}
	return res
}

// pickDualStackUDPPort finds an available non-zero UDP port in 41741..59999 (avoiding
// official Tailscale's 41641) that can be bound by BOTH udp4 and udp6 so magicsock keeps
// IPv4 and IPv6 WireGuard/Disco sockets aligned on the exact same port across rebinds.
func pickDualStackUDPPort() uint16 {
	for range 24 {
		port := uint16(41741 + rand.IntN(18000))
		addr := fmt.Sprintf(":%d", port)
		c4, err4 := net.ListenPacket("udp4", addr)
		if err4 != nil {
			continue
		}
		c6, err6 := net.ListenPacket("udp6", addr)
		_ = c4.Close()
		if err6 == nil {
			_ = c6.Close()
			return port
		}
	}
	return 0
}

// Start brings up the in-process tsnet.Server without requesting any OS VPN permission.
func (n *Node) Start(cfg NodeConfig) error {
	if strings.TrimSpace(cfg.StateDir) == "" {
		return errors.New("stateDir is required")
	}
	if err := os.MkdirAll(cfg.StateDir, 0o700); err != nil {
		return fmt.Errorf("create stateDir: %w", err)
	}
	cfg.Hostname = sanitizeHostname(cfg.Hostname)

	// Respect the user's UDP direct-bypass preference before bringing up tsnet.
	netns.SetDisableBindConnToInterface(n.logf, !udpDirectBypassEnabled.Load())

	// Cleanly stop any previous server first.
	n.Stop()

	n.mu.Lock()
	n.cfg = cfg
	n.status = NodeStatus{
		State:        "starting",
		TailscaleIPs: []string{},
	}
	n.mu.Unlock()
	n.emitStatus()

	listenPort := pickDualStackUDPPort()
	n.logf("[netns] selected shared dual-stack magicsock UDP port=%d", listenPort)

	srv := &tsnet.Server{
		Dir:        cfg.StateDir,
		Hostname:   cfg.Hostname,
		Port:       listenPort,
		AuthKey:    strings.TrimSpace(cfg.AuthKey),
		ControlURL: strings.TrimSpace(cfg.ControlURL),
		Ephemeral:  cfg.Ephemeral,
		UserLogf: func(format string, args ...any) {
			n.logf("[tsnet] "+format, args...)
		},
		Logf: func(format string, args ...any) {
			msg := fmt.Sprintf(format, args...)
			low := strings.ToLower(msg)
			if strings.Contains(low, "derphttp: connected") ||
				strings.Contains(low, "derphttp: candidate") ||
				strings.Contains(low, "no-derp-connection") ||
				strings.Contains(low, "derp.recv(") ||
				strings.Contains(low, "derp.send(") ||
				strings.Contains(low, "netns_udp_direct:") ||
				strings.Contains(low, "rebind;") ||
				strings.Contains(low, "magicsock: rebind") ||
				strings.Contains(low, "magicsock: endpoints changed") ||
				strings.Contains(low, "magicsock: closing connection to derp") ||
				strings.Contains(low, "magicsock: disco:") ||
				strings.Contains(low, "netcheck:") ||
				strings.Contains(low, "defaultroute_darwin:") {
				n.logf("[tsnet] %s", msg)
			}
		},
	}

	if err := srv.Start(); err != nil {
		n.setError(fmt.Errorf("tsnet start failed: %w", err))
		return err
	}

	lc, err := srv.LocalClient()
	if err != nil {
		_ = srv.Close()
		n.setError(fmt.Errorf("tsnet LocalClient failed: %w", err))
		return err
	}

	// Build an HTTP client that dials exclusively over tsnet userspace TCP,
	// resolving known Tailnet peer hostnames directly to their IPv4 100.x.x.x to avoid
	// DNS or IPv6 stalls while preserving full TLS SNI hostname verification.
	baseTransport := srv.HTTPClient().Transport.(*http.Transport).Clone()
	baseTransport.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		dialAddr := n.resolvePeerIPv4Addr(ctx, addr)
		return srv.Dial(ctx, network, dialAddr)
	}
	httpClient := &http.Client{
		Transport: baseTransport,
		Timeout:   10 * time.Second,
	}

	watchCtx, watchCancel := context.WithCancel(context.Background())

	n.mu.Lock()
	n.srv = srv
	n.lc = lc
	n.httpClient = httpClient
	n.watchCancel = watchCancel
	n.mu.Unlock()

	go n.watchLoop(watchCtx, srv, lc)
	return nil
}

func (n *Node) watchLoop(ctx context.Context, srv *tsnet.Server, lc *local.Client) {
	watcher, err := lc.WatchIPNBus(ctx, ipn.NotifyInitialState)
	if err != nil {
		if ctx.Err() == nil {
			n.setError(fmt.Errorf("watch IPN bus: %w", err))
		}
		return
	}
	defer watcher.Close()

	var lastAuthURL string
	for {
		notify, err := watcher.Next()
		if err != nil {
			if ctx.Err() == nil {
				n.logf("[tsnet] IPN watcher ended: %v", err)
			}
			return
		}

		if notify.ErrMessage != nil && *notify.ErrMessage != "" {
			n.mu.Lock()
			n.status.Error = *notify.ErrMessage
			n.mu.Unlock()
		}

		if notify.BrowseToURL != nil && *notify.BrowseToURL != "" {
			authURL := *notify.BrowseToURL
			n.mu.Lock()
			n.status.AuthURL = authURL
			if n.status.State != "running" {
				n.status.State = "needs_login"
			}
			n.mu.Unlock()
			n.emitStatus()
			if authURL != lastAuthURL {
				lastAuthURL = authURL
				if n.callbacks.OnAuthURL != nil {
					n.callbacks.OnAuthURL(authURL)
				}
			}
		}

		if notify.State != nil {
			state := *notify.State
			n.refreshFromLocalClient(ctx, srv, lc, state)
		}
	}
}

func (n *Node) refreshFromLocalClient(ctx context.Context, srv *tsnet.Server, lc *local.Client, ipnState ipn.State) {
	mapped := mapIPNState(ipnState)

	ips := make([]string, 0, 2)
	var selfDNS, selfName, tailnetName, loginName string

	if v4, v6 := srv.TailscaleIPs(); v4.IsValid() || v6.IsValid() {
		if v4.IsValid() {
			ips = append(ips, v4.String())
		}
		if v6.IsValid() {
			ips = append(ips, v6.String())
		}
	}

	stCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	st, err := lc.StatusWithoutPeers(stCtx)
	cancel()
	if err == nil && st != nil {
		if st.Self != nil {
			selfDNS = strings.TrimSuffix(st.Self.DNSName, ".")
			selfName = st.Self.HostName
			if len(ips) == 0 {
				for _, ip := range st.Self.TailscaleIPs {
					ips = append(ips, ip.String())
				}
			}
			if u, ok := st.User[st.Self.UserID]; ok {
				loginName = u.LoginName
			}
		}
		if st.CurrentTailnet != nil {
			tailnetName = st.CurrentTailnet.Name
		}
	}

	n.mu.Lock()
	n.status.State = mapped
	n.status.TailscaleIPs = ips
	n.status.SelfDNSName = selfDNS
	n.status.SelfName = selfName
	n.status.TailnetName = tailnetName
	n.status.LoginName = loginName
	if mapped == "running" {
		n.status.AuthURL = ""
		n.status.Error = ""
	}
	n.mu.Unlock()
	n.emitStatus()
}

func mapIPNState(s ipn.State) string {
	switch s {
	case ipn.Running:
		return "running"
	case ipn.NeedsLogin:
		return "needs_login"
	case ipn.NeedsMachineAuth:
		return "needs_machine_auth"
	case ipn.Starting:
		return "starting"
	case ipn.Stopped, ipn.NoState:
		return "stopped"
	default:
		return strings.ToLower(s.String())
	}
}

func (n *Node) setError(err error) {
	n.mu.Lock()
	n.status.State = "error"
	n.status.Error = err.Error()
	n.mu.Unlock()
	n.emitStatus()
}

func (n *Node) emitStatus() {
	if n.callbacks.OnNodeStatus == nil {
		return
	}
	n.callbacks.OnNodeStatus(n.Status())
}

func (n *Node) Status() NodeStatus {
	n.mu.Lock()
	defer n.mu.Unlock()
	cp := n.status
	if len(n.status.TailscaleIPs) > 0 {
		cp.TailscaleIPs = append([]string(nil), n.status.TailscaleIPs...)
	} else {
		cp.TailscaleIPs = []string{}
	}
	return cp
}

func (n *Node) Server() *tsnet.Server {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.srv
}

func (n *Node) HTTPClient(useDirect bool) (*http.Client, error) {
	if useDirect {
		return n.directClient, nil
	}
	n.mu.Lock()
	c := n.httpClient
	n.mu.Unlock()
	if c == nil {
		return nil, errors.New("tailscale node is not running")
	}
	return c, nil
}

// StartLoginInteractive requests a fresh Tailscale OAuth login URL delivered via OnAuthURL.
func (n *Node) StartLoginInteractive() error {
	n.mu.Lock()
	lc := n.lc
	n.mu.Unlock()
	if lc == nil {
		return errors.New("tailscale node not started")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	return lc.StartLoginInteractive(ctx)
}

// Logout logs out the current tsnet node and clears local state so a different account can log in.
func (n *Node) Logout() error {
	n.mu.Lock()
	lc := n.lc
	stateDir := n.cfg.StateDir
	n.mu.Unlock()

	if lc != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		_ = lc.Logout(ctx)
		cancel()
	}
	n.Stop()
	if stateDir != "" {
		_ = os.RemoveAll(stateDir)
		_ = os.MkdirAll(stateDir, 0o700)
	}
	return nil
}

func (n *Node) Stop() {
	n.mu.Lock()
	cancel := n.watchCancel
	srv := n.srv
	n.watchCancel = nil
	n.srv = nil
	n.lc = nil
	n.httpClient = nil
	n.status = NodeStatus{
		State:        "stopped",
		TailscaleIPs: []string{},
	}
	n.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if srv != nil {
		_ = srv.Close()
	}
	n.emitStatus()
}

// resolvePeerIPv4Addr maps a known tailnet peer DNS name ("host.tailxxx.ts.net:7443")
// directly to its IPv4 100.x.x.x:7443 from LocalClient status so HTTP dialing never stalls
// on external DNS / Fake-IP resolvers or IPv6-only peer addresses.
func (n *Node) resolvePeerIPv4Addr(ctx context.Context, addr string) string {
	host, port, err := net.SplitHostPort(addr)
	if err != nil || host == "" {
		return addr
	}
	if _, err := netip.ParseAddr(host); err == nil {
		return addr
	}
	n.mu.Lock()
	lc := n.lc
	n.mu.Unlock()
	if lc == nil {
		return addr
	}
	stCtx, cancel := context.WithTimeout(ctx, 1*time.Second)
	st, err := lc.Status(stCtx)
	cancel()
	if err != nil || st == nil {
		return addr
	}
	target := strings.ToLower(strings.TrimSuffix(host, "."))
	for _, p := range st.Peer {
		if p == nil {
			continue
		}
		dns := strings.ToLower(strings.TrimSuffix(p.DNSName, "."))
		hn := strings.ToLower(strings.TrimSpace(p.HostName))
		if dns == target || hn == target || (dns != "" && strings.HasPrefix(dns, target+".")) {
			for _, ip := range p.TailscaleIPs {
				if ip.Is4() {
					return net.JoinHostPort(ip.String(), port)
				}
			}
		}
	}
	return addr
}

// NormalizeHostURL converts a bare hostname / ts.net name / URL into a full TailRemote base URL.
func (n *Node) NormalizeHostURL(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", errors.New("empty host address")
	}
	s = strings.TrimRight(s, "/")

	if !strings.Contains(s, "://") {
		if !strings.Contains(s, ".") {
			// Append current tailnet MagicDNS suffix if known.
			st := n.Status()
			if parts := strings.SplitN(st.SelfDNSName, ".", 2); len(parts) == 2 && parts[1] != "" {
				s = s + "." + parts[1]
			}
		}
		if !strings.Contains(s, ":") {
			s = fmt.Sprintf("https://%s:%d", s, DefaultTailRemotePort)
		} else {
			s = "https://" + s
		}
	}

	u, err := url.Parse(s)
	if err != nil || u.Host == "" {
		return "", fmt.Errorf("invalid host URL: %q", raw)
	}
	if u.Port() == "" && u.Scheme == "https" && strings.HasSuffix(strings.ToLower(u.Hostname()), ".ts.net") {
		u.Host = fmt.Sprintf("%s:%d", u.Hostname(), DefaultTailRemotePort)
	}
	return strings.TrimRight(u.String(), "/"), nil
}

type deviceProbeResponse struct {
	Service    string `json:"service"`
	Name       string `json:"name"`
	DeviceType string `json:"deviceType"`
	Viewing    bool   `json:"viewing"`
}

func fetchDeviceProbeWithClient(ctx context.Context, client *http.Client, baseURL string) (*deviceProbeResponse, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, baseURL+"/api/device", nil)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	var dev deviceProbeResponse
	if err := json.Unmarshal(body, &dev); err != nil {
		return nil, fmt.Errorf("decode /api/device: %w", err)
	}
	if dev.Service != "tailremote" {
		return nil, fmt.Errorf("not tailremote (service=%q)", dev.Service)
	}
	return &dev, nil
}

// DiscoverHosts lists all Tailnet peers and concurrently probes desktop peers on :7443/api/device
// (matching TailRemote's PeerDiscovery.swift), then enriches confirmed hosts via /api/status.
func (n *Node) DiscoverHosts(ctx context.Context) ([]DiscoveredHost, error) {
	n.mu.Lock()
	lc := n.lc
	httpClient := n.httpClient
	n.mu.Unlock()
	if lc == nil || httpClient == nil {
		return nil, errors.New("tailscale node is not connected")
	}

	st, err := lc.Status(ctx)
	if err != nil {
		return nil, fmt.Errorf("tailscale status: %w", err)
	}

	hosts := make([]DiscoveredHost, 0, len(st.Peer))
	for _, peer := range st.Peer {
		if peer == nil {
			continue
		}
		dnsName := strings.TrimSuffix(peer.DNSName, ".")
		var tsIP string
		for _, ip := range peer.TailscaleIPs {
			if ip.Is4() {
				tsIP = ip.String()
				break
			}
		}
		if tsIP == "" && len(peer.TailscaleIPs) > 0 {
			tsIP = peer.TailscaleIPs[0].String()
		}

		netPath := ""
		if strings.TrimSpace(peer.CurAddr) != "" {
			netPath = "direct"
		} else if strings.TrimSpace(peer.Relay) != "" {
			netPath = "relay:" + strings.TrimSpace(peer.Relay)
		}

		targetURL := ""
		if dnsName != "" {
			targetURL = fmt.Sprintf("https://%s:%d", dnsName, DefaultTailRemotePort)
		}

		displayName := peer.HostName
		if displayName == "" && dnsName != "" {
			displayName = strings.Split(dnsName, ".")[0]
		}

		hosts = append(hosts, DiscoveredHost{
			ID:          string(peer.ID),
			Name:        displayName,
			HostName:    peer.HostName,
			DNSName:     dnsName,
			OS:          peer.OS,
			TailscaleIP: tsIP,
			Online:      peer.Online,
			NetworkPath: netPath,
			URL:         targetURL,
		})
	}

	n.logf("[discover] tailnet peers=%d", len(hosts))

	// Use a dedicated HTTP transport with generous timeout for cold WireGuard + TLS handshakes.
	probeClient := &http.Client{
		Transport: httpClient.Transport,
		Timeout:   8 * time.Second,
	}

	var wg sync.WaitGroup
	sem := make(chan struct{}, 8)
	for i := range hosts {
		h := &hosts[i]
		if h.URL == "" {
			continue
		}
		osLower := strings.ToLower(h.OS)
		if osLower == "ios" || osLower == "android" {
			continue
		}
		// Only skip peers explicitly offline if we also have online peers;
		// actually probing online peers first is fast and avoids wasting time on powered-off machines.
		if !h.Online {
			continue
		}
		wg.Add(1)
		sem <- struct{}{}
		go func(target *DiscoveredHost) {
			defer wg.Done()
			defer func() { <-sem }()

			start := time.Now()
			pCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
			dev, err := fetchDeviceProbeWithClient(pCtx, probeClient, target.URL)
			cancel()
			if err != nil {
				target.ProbeError = err.Error()
				n.logf("[discover] %s (%s): %v", target.Name, target.URL, err)
				return
			}

			target.TailRemoteAvailable = true
			if dev.Name != "" {
				target.Name = dev.Name
			}
			probeElapsedMs := time.Since(start).Milliseconds()

			// Enrich with /api/status (displays, codecs, connections); non-fatal if slow.
			sCtx, sCancel := context.WithTimeout(ctx, 5*time.Second)
			hs, hsErr := fetchHostStatusWithClient(sCtx, probeClient, target.URL)
			sCancel()
			if hsErr == nil && hs != nil {
				if hs.Name != "" {
					target.Name = hs.Name
				}
				target.Platform = hs.Platform
				target.Displays = hs.Displays
				target.Codecs = hs.Codecs
				target.Connections = hs.Connections
			} else if hsErr != nil {
				n.logf("[discover] %s /api/status enrich warning: %v", target.Name, hsErr)
			}

			// Measure real steady-state Disco RTT & allow in-flight NAT hole-punching to settle
			// rather than displaying the cold-start HTTPS handshake duration as "latency".
			if netPath, rttMs, ok := measurePeerDiscoPath(ctx, lc, target.TailscaleIP); ok {
				if netPath != "" {
					target.NetworkPath = netPath
				}
				target.ProbeLatencyMs = rttMs
				n.logf("[discover] %s: TailRemote ready (cold=%dms, live=%s %dms)", target.Name, probeElapsedMs, target.NetworkPath, rttMs)
			} else {
				target.ProbeLatencyMs = 0
				n.logf("[discover] %s: TailRemote detected in %dms (disco ping unavailable)", target.Name, probeElapsedMs)
			}
		}(h)
	}
	wg.Wait()

	// Refresh live P2P/Relay path status for peers that haven't already reported direct.
	refreshCtx, refreshCancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	if stAfter, err := lc.Status(refreshCtx); err == nil && stAfter != nil {
		byID := make(map[string]string, len(stAfter.Peer))
		for _, peer := range stAfter.Peer {
			if peer == nil {
				continue
			}
			if strings.TrimSpace(peer.CurAddr) != "" {
				byID[string(peer.ID)] = "direct"
			} else if strings.TrimSpace(peer.Relay) != "" {
				byID[string(peer.ID)] = "relay:" + strings.TrimSpace(peer.Relay)
			}
		}
		for i := range hosts {
			if p, ok := byID[hosts[i].ID]; ok {
				if hosts[i].NetworkPath == "" || p == "direct" {
					hosts[i].NetworkPath = p
				}
			}
		}
	}
	refreshCancel()

	sort.Slice(hosts, func(i, j int) bool {
		if hosts[i].TailRemoteAvailable != hosts[j].TailRemoteAvailable {
			return hosts[i].TailRemoteAvailable
		}
		if hosts[i].Online != hosts[j].Online {
			return hosts[i].Online
		}
		return strings.ToLower(hosts[i].Name) < strings.ToLower(hosts[j].Name)
	})

	return hosts, nil
}

// measurePeerDiscoPath sends up to 2 lightweight Tailscale Disco pings to measure true RTT
// and give an in-flight NAT hole-punch a brief chance to upgrade from DERP relay to Direct P2P.
func measurePeerDiscoPath(ctx context.Context, lc *local.Client, ipStr string) (networkPath string, rttMs int64, ok bool) {
	ip, err := netip.ParseAddr(strings.TrimSpace(ipStr))
	if err != nil || !ip.IsValid() || lc == nil {
		return "", 0, false
	}

	var bestPath string
	var bestRTT int64
	var gotAny bool

	for attempt := 0; attempt < 2; attempt++ {
		if ctx.Err() != nil {
			break
		}
		if attempt > 0 {
			timer := time.NewTimer(650 * time.Millisecond)
			select {
			case <-timer.C:
			case <-ctx.Done():
				timer.Stop()
				return bestPath, bestRTT, gotAny
			}
		}
		pCtx, cancel := context.WithTimeout(ctx, 1800*time.Millisecond)
		pr, err := lc.Ping(pCtx, ip, tailcfg.PingDisco)
		cancel()
		if err != nil || pr == nil || pr.Err != "" {
			continue
		}
		ms := int64(math.Round(pr.LatencySeconds * 1000.0))
		if ms < 1 {
			ms = 1
		}
		if pr.Endpoint != "" {
			return "direct", ms, true
		}
		gotAny = true
		bestRTT = ms
		if pr.DERPRegionCode != "" {
			bestPath = "relay:" + pr.DERPRegionCode
		}
	}
	return bestPath, bestRTT, gotAny
}

func (n *Node) GetHostStatus(ctx context.Context, rawHostURL string) (*HostStatus, error) {
	baseURL, err := n.NormalizeHostURL(rawHostURL)
	if err != nil {
		return nil, err
	}
	client, err := n.HTTPClient(false)
	if err != nil {
		return nil, err
	}
	return fetchHostStatusWithClient(ctx, client, baseURL)
}

func fetchHostStatusWithClient(ctx context.Context, client *http.Client, baseURL string) (*HostStatus, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, baseURL+"/api/status", nil)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	var hs HostStatus
	if err := json.Unmarshal(body, &hs); err != nil {
		// Fall back to decoding core fields individually in case an optional field schema varies across host versions.
		var partial struct {
			Name            string        `json:"name"`
			Platform        string        `json:"platform"`
			URL             string        `json:"url"`
			Connections     int           `json:"connections"`
			Displays        []DisplayInfo `json:"displays"`
			Codecs          []string      `json:"codecs"`
			ScreenRecording bool          `json:"screenRecording"`
			Accessibility   bool          `json:"accessibility"`
		}
		if err2 := json.Unmarshal(body, &partial); err2 != nil {
			return nil, fmt.Errorf("decode /api/status: %w", err)
		}
		hs = HostStatus{
			Name:            partial.Name,
			Platform:        partial.Platform,
			URL:             partial.URL,
			Connections:     partial.Connections,
			Displays:        partial.Displays,
			Codecs:          partial.Codecs,
			ScreenRecording: partial.ScreenRecording,
			Accessibility:   partial.Accessibility,
		}
	}
	if hs.URL == "" {
		hs.URL = baseURL
	}
	if hs.Displays == nil {
		hs.Displays = []DisplayInfo{}
	}
	if hs.Codecs == nil {
		hs.Codecs = []string{}
	}
	return &hs, nil
}

// WakePeer triggers POST /api/wake on an online TailRemote relay host to send a WoL packet.
func (n *Node) WakePeer(ctx context.Context, relayHostURL, mac, broadcast string) error {
	baseURL, err := n.NormalizeHostURL(relayHostURL)
	if err != nil {
		return err
	}
	client, err := n.HTTPClient(false)
	if err != nil {
		return err
	}
	payload := map[string]any{"mac": mac}
	if strings.TrimSpace(broadcast) != "" {
		payload["broadcast"] = broadcast
	}
	raw, _ := json.Marshal(payload)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, baseURL+"/api/wake", bytes.NewReader(raw))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", baseURL)
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return fmt.Errorf("wake failed (HTTP %d): %s", resp.StatusCode, strings.TrimSpace(string(b)))
	}
	return nil
}

var (
	defaultIfMu            sync.Mutex
	lastDefaultIf          string
	udpDirectBypassEnabled atomic.Bool
)

func init() {
	udpDirectBypassEnabled.Store(true)
}

// SetUDPDirectBypass toggles whether UDP sockets (magicsock WireGuard + STUN) bind
// to the active physical interface (en0 / pdp_ip0) to bypass third-party proxy utun.
// TCP controlplane & DERP sockets always remain unbound (Fake-IP proxy compatible).
func SetUDPDirectBypass(enabled bool) {
	udpDirectBypassEnabled.Store(enabled)
	netns.SetDisableBindConnToInterface(func(string, ...any) {}, !enabled)
}

func interfaceHasGlobalOrPrivateIP(ifName string) bool {
	if ifName == "" {
		return false
	}
	ifc, err := net.InterfaceByName(ifName)
	if err != nil || ifc == nil || ifc.Flags&net.FlagUp == 0 {
		return false
	}
	addrs, err := ifc.Addrs()
	if err != nil {
		return false
	}
	for _, a := range addrs {
		if ipn, ok := a.(*net.IPNet); ok && ipn.IP != nil {
			if !ipn.IP.IsLoopback() && !ipn.IP.IsLinkLocalUnicast() {
				return true
			}
		}
	}
	return false
}

// ActivePhysicalInterface returns the latest physical interface name reported by Swift
// (e.g. "en0" for Wi-Fi, "pdp_ip0" for Cellular).
func (n *Node) ActivePhysicalInterface() string {
	defaultIfMu.Lock()
	defer defaultIfMu.Unlock()
	return lastDefaultIf
}

// IsOnCellular reports whether the current physical UDP interface is an iOS cellular PDP link.
func (n *Node) IsOnCellular() bool {
	return strings.HasPrefix(n.ActivePhysicalInterface(), "pdp_ip")
}

func (n *Node) triggerRebindAndReSTUN(reason, targetIf, prevIf string) {
	srv := n.Server()
	if srv == nil {
		return
	}
	sys := srv.Sys()
	if sys == nil {
		return
	}
	nm := sys.NetMon.Get()
	ms := sys.MagicSock.Get()
	prevMonIf := ""
	if nm != nil {
		if st := nm.InterfaceState(); st != nil {
			prevMonIf = st.DefaultRouteInterface
		}
		nm.InjectEvent()
	}
	if ms == nil {
		return
	}

	gen := n.rebindGen.Add(1)
	go func() {
		// Wait briefly for OSDefaultRoute() and netmon's debounced InterfaceState() to
		// reflect targetIf before Rebind() so bindSocket binds the NEW interface index
		// and maybeCloseDERPsOnRebind sees the NEW local IPs instead of stale Wi-Fi IPs.
		if targetIf != "" {
			deadline := time.Now().Add(700 * time.Millisecond)
			for time.Now().Before(deadline) {
				if n.rebindGen.Load() != gen {
					return
				}
				osIf, osErr := netmon.OSDefaultRoute()
				osReady := osErr == nil && osIf.InterfaceName == targetIf && osIf.InterfaceIndex > 0
				monReady := nm == nil
				if nm != nil {
					if st := nm.InterfaceState(); st != nil && st.DefaultRouteInterface == targetIf && len(st.InterfaceIPs[targetIf]) > 0 {
						monReady = true
					}
				}
				if osReady && monReady {
					break
				}
				if nm != nil {
					nm.InjectEvent()
				}
				time.Sleep(80 * time.Millisecond)
			}
		}
		if n.rebindGen.Load() != gen {
			return
		}

		// Check whether Tailscale's own netmon link-change already transitioned InterfaceState
		// to targetIf while we waited; if so, it already ran ms.Rebind() and closed stale DERPs.
		monAlreadySwitched := false
		if targetIf != "" && nm != nil {
			if st := nm.InterfaceState(); st != nil && st.DefaultRouteInterface == targetIf && len(st.InterfaceIPs[targetIf]) > 0 {
				monAlreadySwitched = true
			}
		}

		// Ensure our UDP bypass preference hasn't been clobbered by netmap capability updates.
		netns.SetDisableBindConnToInterface(n.logf, !udpDirectBypassEnabled.Load())

		osIf, osErr := netmon.OSDefaultRoute()
		boundTargetOnFirstPass := targetIf == "" || (osErr == nil && osIf.InterfaceName == targetIf && osIf.InterfaceIndex > 0)
		if osErr == nil {
			n.logf("[netns] rebind(%s) OSDefaultRoute=%s(%d) monSwitched=%v bypass=%v", reason, osIf.InterfaceName, osIf.InterfaceIndex, monAlreadySwitched, udpDirectBypassEnabled.Load())
		} else {
			n.logf("[netns] rebind(%s) OSDefaultRoute err=%v (target=%s) bypass=%v", reason, osErr, targetIf, udpDirectBypassEnabled.Load())
		}

		skipDuplicateRebind := monAlreadySwitched &&
			reason != "manual-rebind" &&
			reason != "udp-bypass-toggle" &&
			(prevMonIf != targetIf || prevIf == "")
		if skipDuplicateRebind {
			n.logf("[netns] skipping duplicate ms.Rebind() (%s): netmon already bound %s (prevMon=%s)", reason, targetIf, prevMonIf)
		} else {
			ms.Rebind()
		}
		// Only force-break DERP conns if Tailscale's own netmon hadn't already handled the
		// route transition (otherwise we'd cancel the brand-new DERP dial mid-handshake!).
		if !monAlreadySwitched && prevIf != "" && prevIf != targetIf && !interfaceHasGlobalOrPrivateIP(prevIf) {
			n.logf("[netns] previous interface %s is down; breaking stale DERP conns", prevIf)
			_ = ms.DebugBreakDERPConns()
		}
		ms.ReSTUN(reason)

		// Settle pass: only call ms.Rebind() a second time if the first pass could NOT yet
		// bind targetIf (e.g. cellular PDP IPv4/IPv6 routes hadn't finished assigning).
		// When targetIf was already bound cleanly, ONLY run ReSTUN so we never tear down
		// active DERP connections or churn NAT mappings during Disco hole-punching.
		time.Sleep(1800 * time.Millisecond)
		if n.rebindGen.Load() != gen {
			return
		}
		netns.SetDisableBindConnToInterface(n.logf, !udpDirectBypassEnabled.Load())
		if !boundTargetOnFirstPass {
			if nm != nil {
				nm.InjectEvent()
				time.Sleep(150 * time.Millisecond)
			}
			if n.rebindGen.Load() != gen {
				return
			}
			n.logf("[netns] settle rebind(%s) because %s was not ready on first pass", reason, targetIf)
			ms.Rebind()
		}
		ms.ReSTUN(reason + "-settle")

		// Confirm pass: guarantee fresh public STUN endpoints propagate after carrier NAT settles.
		time.Sleep(3000 * time.Millisecond)
		if n.rebindGen.Load() != gen {
			return
		}
		ms.ReSTUN(reason + "-confirm")
	}()
}

// RebindAndReSTUN forces magicsock to rebind UDP sockets on the current physical
// interface and run a fresh STUN discovery immediately.
func (n *Node) RebindAndReSTUN() {
	defaultIfMu.Lock()
	curIf := lastDefaultIf
	defaultIfMu.Unlock()
	n.logf("[netns] manual rebind + restun requested (curIf=%s)", curIf)
	n.triggerRebindAndReSTUN("manual-rebind", curIf, "")
}

// SetUDPDirectBypass updates the runtime UDP direct-bypass policy and immediately
// rebinds magicsock's UDP sockets if tsnet is already running (no app restart needed).
func (n *Node) SetUDPDirectBypass(enabled bool) {
	prev := udpDirectBypassEnabled.Swap(enabled)
	netns.SetDisableBindConnToInterface(n.logf, !enabled)
	n.logf("[netns] udp direct bypass=%v (changed=%v)", enabled, prev != enabled)
	if prev == enabled {
		return
	}
	defaultIfMu.Lock()
	curIf := lastDefaultIf
	defaultIfMu.Unlock()
	n.triggerRebindAndReSTUN("udp-bypass-toggle", curIf, "")
}

// SetDefaultInterface notifies Tailscale's darwin/iOS netmon of the active physical network
// interface (en0 when on Wi-Fi, pdp_ip0 when on Cellular). Combined with the UDP-only netns
// overlay (core/overlays/netns_darwin.go), ONLY UDP sockets (magicsock WireGuard + STUN) bind
// to this physical interface via IP_BOUND_IF, bypassing proxy utun for Direct P2P while keeping
// TCP controlplane & DERP on normal iOS routing (Fake-IP proxy compatible).
func SetDefaultInterface(ifName string) {
	ifName = strings.TrimSpace(ifName)
	if ifName == "" || strings.HasPrefix(ifName, "utun") {
		return
	}
	defaultIfMu.Lock()
	lastDefaultIf = ifName
	defaultIfMu.Unlock()
	netmon.UpdateLastKnownDefaultRouteInterface(ifName)
}

// NotifyPhysicalInterfaceChange updates the active physical interface and, if it changed while
// tsnet is already running, nudges netmon + magicsock to rebind its UDP sockets immediately
// (e.g. Wi-Fi en0 <-> Cellular pdp_ip0 transitions).
func (n *Node) NotifyPhysicalInterfaceChange(ifName string) {
	ifName = strings.TrimSpace(ifName)
	if ifName == "" || strings.HasPrefix(ifName, "utun") {
		return
	}

	defaultIfMu.Lock()
	prevIf := lastDefaultIf
	changed := prevIf != ifName
	lastDefaultIf = ifName
	defaultIfMu.Unlock()

	netmon.UpdateLastKnownDefaultRouteInterface(ifName)
	if !changed {
		return
	}

	n.logf("[netns] physical interface switched %s -> %s; rebinding + ReSTUN", prevIf, ifName)
	n.triggerRebindAndReSTUN("interface-change", ifName, prevIf)

	n.mu.Lock()
	cb := n.onInterfaceChanged
	n.mu.Unlock()
	if cb != nil {
		go cb(ifName)
	}
}

type PeerPathInfo struct {
	PeerIP      string  `json:"peerIP"`
	Direct      bool    `json:"direct"`
	NetworkPath string  `json:"networkPath"` // "direct", "relay:sfo", or ""
	Endpoint    string  `json:"endpoint,omitempty"`
	Relay       string  `json:"relay,omitempty"`
	RTTMs       float64 `json:"rttMs"`
}

// ProbePeerPath queries Tailscale for the target host's live P2P vs DERP relay path and RTT
// via a Disco ping (which also nudges Tailscale magicsock to upgrade relay -> direct P2P).
func (n *Node) ProbePeerPath(ctx context.Context, rawHostURL string) (*PeerPathInfo, error) {
	n.mu.Lock()
	lc := n.lc
	n.mu.Unlock()
	if lc == nil {
		return nil, errors.New("tailscale node not connected")
	}

	targetHost := strings.TrimSpace(rawHostURL)
	if u, err := url.Parse(targetHost); err == nil && u.Hostname() != "" {
		targetHost = u.Hostname()
	}
	targetHost = strings.ToLower(strings.TrimSuffix(targetHost, "."))

	st, err := lc.Status(ctx)
	if err != nil {
		return nil, err
	}

	var matchedIP netip.Addr
	var curAddr, relay string
	if ip, err := netip.ParseAddr(targetHost); err == nil {
		matchedIP = ip
	}
	for _, p := range st.Peer {
		if p == nil {
			continue
		}
		dns := strings.ToLower(strings.TrimSuffix(p.DNSName, "."))
		hn := strings.ToLower(strings.TrimSpace(p.HostName))
		hit := (dns != "" && (dns == targetHost || strings.HasPrefix(dns, targetHost+"."))) ||
			(hn != "" && hn == targetHost)
		if !hit && matchedIP.IsValid() {
			for _, pip := range p.TailscaleIPs {
				if pip == matchedIP {
					hit = true
					break
				}
			}
		}
		if hit {
			for _, pip := range p.TailscaleIPs {
				if pip.Is4() {
					matchedIP = pip
					break
				}
			}
			if !matchedIP.IsValid() && len(p.TailscaleIPs) > 0 {
				matchedIP = p.TailscaleIPs[0]
			}
			curAddr = strings.TrimSpace(p.CurAddr)
			relay = strings.TrimSpace(p.Relay)
			break
		}
	}

	if !matchedIP.IsValid() {
		return nil, fmt.Errorf("peer IP not found for %q", rawHostURL)
	}

	info := &PeerPathInfo{
		PeerIP:   matchedIP.String(),
		Direct:   curAddr != "",
		Endpoint: curAddr,
		Relay:    relay,
	}
	if curAddr != "" {
		info.NetworkPath = "direct"
	} else if relay != "" {
		info.NetworkPath = "relay:" + relay
	}

	pingCtx, cancel := context.WithTimeout(ctx, 2500*time.Millisecond)
	defer cancel()
	if pr, err := lc.Ping(pingCtx, matchedIP, tailcfg.PingDisco); err == nil && pr != nil && pr.Err == "" {
		info.RTTMs = pr.LatencySeconds * 1000.0
		if pr.Endpoint != "" {
			info.Direct = true
			info.Endpoint = pr.Endpoint
			info.NetworkPath = "direct"
		} else if pr.DERPRegionCode != "" {
			info.Direct = false
			info.Relay = pr.DERPRegionCode
			info.NetworkPath = "relay:" + pr.DERPRegionCode
		}
	}

	return info, nil
}

// GetClipboard reads text from the remote host clipboard via GET /api/clipboard.
func (n *Node) GetClipboard(ctx context.Context, rawHostURL string) (string, error) {
	baseURL, err := n.NormalizeHostURL(rawHostURL)
	if err != nil {
		return "", err
	}
	client, err := n.HTTPClient(false)
	if err != nil {
		return "", err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, baseURL+"/api/clipboard", nil)
	if err != nil {
		return "", err
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 2*1024*1024))
	if err != nil {
		return "", err
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("clipboard GET HTTP %d", resp.StatusCode)
	}
	var res struct {
		Text string `json:"text"`
	}
	if err := json.Unmarshal(body, &res); err != nil {
		return string(body), nil
	}
	return res.Text, nil
}

// SetClipboard writes text to the remote host clipboard via POST /api/clipboard.
func (n *Node) SetClipboard(ctx context.Context, rawHostURL, text string) error {
	baseURL, err := n.NormalizeHostURL(rawHostURL)
	if err != nil {
		return err
	}
	client, err := n.HTTPClient(false)
	if err != nil {
		return err
	}
	raw, _ := json.Marshal(map[string]string{"text": text})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, baseURL+"/api/clipboard", bytes.NewReader(raw))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", baseURL)
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("clipboard POST HTTP %d", resp.StatusCode)
	}
	return nil
}
