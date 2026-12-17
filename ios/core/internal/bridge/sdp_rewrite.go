package bridge

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strconv"
	"strings"
)

var (
	tailscaleCGNATPrefix = netip.MustParsePrefix("100.64.0.0/10")
	tailscaleULAPrefix   = netip.MustParsePrefix("fd7a:115c:a1e0::/48")
	fakeIPv4Prefix       = netip.MustParsePrefix("198.18.0.0/15")
	linkLocalV4Prefix    = netip.MustParsePrefix("169.254.0.0/16")
)

func isTailscaleAddr(ip netip.Addr) bool {
	ip = ip.Unmap()
	if ip.Is4() {
		return tailscaleCGNATPrefix.Contains(ip)
	}
	return tailscaleULAPrefix.Contains(ip)
}

func isFakeIPv4(ip netip.Addr) bool {
	ip = ip.Unmap()
	return ip.Is4() && fakeIPv4Prefix.Contains(ip)
}

func isLinkLocalV4(ip netip.Addr) bool {
	ip = ip.Unmap()
	return ip.Is4() && linkLocalV4Prefix.Contains(ip)
}

// SDPCandidate describes a single UDP ICE candidate to inject during SDP rewriting.
type SDPCandidate struct {
	IP       netip.Addr
	Port     int
	Priority uint32
	Type     string     // "host" (default) or "srflx"
	RelIP    netip.Addr // required by RFC 5245 for "srflx" (falls back to 0.0.0.0)
	RelPort  int
}

// parsedCandidate represents a parsed SDP a=candidate line (RFC 5245 / 8839).
type parsedCandidate struct {
	component int
	transport string
	ip        netip.Addr
	port      int
	candType  string
}

func parseCandidateLine(line string) (parsedCandidate, bool) {
	if !strings.HasPrefix(line, "a=candidate:") {
		return parsedCandidate{}, false
	}
	fields := strings.Fields(strings.TrimPrefix(line, "a=candidate:"))
	if len(fields) < 8 {
		return parsedCandidate{}, false
	}
	comp, err := strconv.Atoi(fields[1])
	if err != nil || comp != 1 {
		return parsedCandidate{}, false
	}
	proto := strings.ToLower(fields[2])
	if proto != "udp" {
		return parsedCandidate{}, false
	}
	ip, err := netip.ParseAddr(fields[4])
	if err != nil {
		return parsedCandidate{}, false
	}
	port, err := strconv.Atoi(fields[5])
	if err != nil || port <= 0 || port > 65535 {
		return parsedCandidate{}, false
	}
	candType := ""
	if strings.EqualFold(fields[6], "typ") {
		candType = strings.ToLower(fields[7])
	}
	return parsedCandidate{
		component: comp,
		transport: proto,
		ip:        ip.Unmap(),
		port:      port,
		candType:  candType,
	}, true
}

func splitSDPLines(sdp string) []string {
	normalized := strings.ReplaceAll(sdp, "\r\n", "\n")
	normalized = strings.ReplaceAll(normalized, "\r", "\n")
	raw := strings.Split(normalized, "\n")
	lines := make([]string, 0, len(raw))
	for _, l := range raw {
		l = strings.TrimSpace(l)
		if l != "" {
			lines = append(lines, l)
		}
	}
	return lines
}

// ExtractLoopbackCandidate finds libwebrtc's gathered loopback UDP candidate (127.0.0.1:<port>)
// from the local Offer SDP so UDPRelay can pre-seed localPeer before the first packet arrives.
func ExtractLoopbackCandidate(offerSDP string) (*net.UDPAddr, error) {
	var fallback *net.UDPAddr
	for _, line := range splitSDPLines(offerSDP) {
		cand, ok := parseCandidateLine(line)
		if !ok || !cand.ip.IsLoopback() {
			continue
		}
		addr := &net.UDPAddr{IP: net.IP(cand.ip.AsSlice()), Port: cand.port}
		if cand.ip.Is4() {
			return addr, nil
		}
		if fallback == nil {
			fallback = addr
		}
	}
	if fallback != nil {
		return fallback, nil
	}
	return nil, errors.New("sdp_rewrite: no loopback UDP candidate found in local offer")
}

// ExtractRemoteCandidates extracts all remote UDP candidates from a TailRemote host's SDP Answer,
// sorted by preference: Tailscale IPv4 > Tailscale IPv6 > other IPv4 > other IPv6.
func ExtractRemoteCandidates(answerSDP string) []*net.UDPAddr {
	lines := splitSDPLines(answerSDP)
	var tsV4, tsV6, otherV4, otherV6 []*net.UDPAddr
	seen := make(map[string]struct{})

	add := func(ip netip.Addr, port int) {
		ip = ip.Unmap()
		if !ip.IsValid() || port <= 0 || port > 65535 || ip.IsLoopback() || ip.IsUnspecified() {
			return
		}
		key := fmt.Sprintf("%s:%d", ip.String(), port)
		if _, exists := seen[key]; exists {
			return
		}
		seen[key] = struct{}{}
		u := &net.UDPAddr{IP: net.IP(ip.AsSlice()), Port: port}
		switch {
		case isTailscaleAddr(ip) && ip.Is4():
			tsV4 = append(tsV4, u)
		case isTailscaleAddr(ip) && ip.Is6():
			tsV6 = append(tsV6, u)
		case ip.Is4():
			otherV4 = append(otherV4, u)
		default:
			otherV6 = append(otherV6, u)
		}
	}

	for _, line := range lines {
		if cand, ok := parseCandidateLine(line); ok {
			add(cand.ip, cand.port)
		}
	}

	// Fallback: parse c=IN IP4/IP6 + m=video <port> if host omitted a=candidate lines.
	if len(tsV4) == 0 && len(tsV6) == 0 && len(otherV4) == 0 && len(otherV6) == 0 {
		var connIP netip.Addr
		var mediaPort int
		for _, line := range lines {
			if strings.HasPrefix(line, "c=IN ") {
				fields := strings.Fields(line)
				if len(fields) >= 3 {
					ipStr := strings.Split(fields[2], "/")[0]
					if parsed, err := netip.ParseAddr(ipStr); err == nil {
						connIP = parsed.Unmap()
					}
				}
			} else if strings.HasPrefix(line, "m=") && mediaPort == 0 {
				fields := strings.Fields(line)
				if len(fields) >= 2 {
					if p, err := strconv.Atoi(fields[1]); err == nil && p > 0 && p != 9 {
						mediaPort = p
					}
				}
			}
		}
		if connIP.IsValid() && mediaPort > 0 {
			add(connIP, mediaPort)
		}
	}

	out := make([]*net.UDPAddr, 0, len(tsV4)+len(tsV6)+len(otherV4)+len(otherV6))
	out = append(out, tsV4...)
	out = append(out, tsV6...)
	out = append(out, otherV4...)
	out = append(out, otherV6...)
	return out
}

// SelectRemoteCandidate chooses the best remote candidate matching the relay's local tsnet IP family.
func SelectRemoteCandidate(candidates []*net.UDPAddr, preferV4 bool) *net.UDPAddr {
	if len(candidates) == 0 {
		return nil
	}
	for _, c := range candidates {
		isV4 := c.IP.To4() != nil
		if isV4 == preferV4 {
			return c
		}
	}
	return candidates[0]
}

// ClassifyDirectRemoteCandidates extracts the first reachable non-Tailscale IPv4 UDP
// candidate of each physical transport tier (USB 169.254.x.x, private LAN, public WAN).
func ClassifyDirectRemoteCandidates(answerSDP string) (usb, lan, wan *net.UDPAddr) {
	var wanIsSrflx bool
	for _, line := range splitSDPLines(answerSDP) {
		cand, ok := parseCandidateLine(line)
		if !ok || !cand.ip.Is4() || cand.ip.IsLoopback() || cand.ip.IsUnspecified() ||
			cand.ip.IsMulticast() || isTailscaleAddr(cand.ip) || isFakeIPv4(cand.ip) {
			continue
		}
		addr := &net.UDPAddr{IP: net.IP(cand.ip.AsSlice()), Port: cand.port}
		switch {
		case isLinkLocalV4(cand.ip):
			if usb == nil {
				usb = addr
			}
		case cand.ip.IsPrivate():
			if lan == nil {
				lan = addr
			}
		default:
			isSrflx := cand.candType == "srflx"
			if wan == nil || (isSrflx && !wanIsSrflx) {
				wan = addr
				wanIsSrflx = isSrflx
			}
		}
	}
	return usb, lan, wan
}

// RewriteOfferSDP replaces all local ICE candidates in libwebrtc's Offer SDP with a single
// host candidate pointing to the in-process tsnet UDP relay socket (<tsIP>:<tsPort>), while
// preserving all DTLS fingerprints, ICE credentials, codecs, FEC/RTX attributes, and SCTP config.
func RewriteOfferSDP(offerSDP string, tsIP netip.Addr, tsPort int) (string, error) {
	tsIP = tsIP.Unmap()
	if !tsIP.IsValid() || tsPort <= 0 || tsPort > 65535 {
		return "", errors.New("sdp_rewrite: invalid tsnet IP or port")
	}
	return rewriteSDPCandidatesMulti(offerSDP, []SDPCandidate{
		{IP: tsIP, Port: tsPort, Priority: 2122260223, Type: "host"},
	}, false)
}

// RewriteOfferSDPMulti replaces all local ICE candidates in an Offer SDP with one or more
// candidates (e.g. Tailscale + USB + LAN + srflx WAN). The first candidate sets the c= line.
func RewriteOfferSDPMulti(offerSDP string, cands []SDPCandidate) (string, error) {
	return rewriteSDPCandidatesMulti(offerSDP, cands, false)
}

// RewriteAnswerSDP replaces all remote Tailscale ICE candidates in the host's Answer SDP with
// a single loopback candidate pointing to Go's local UDP relay socket (127.0.0.1:<localPort>)
// so libwebrtc routes all STUN/DTLS/SRTP/SCTP traffic locally without an iOS system VPN.
func RewriteAnswerSDP(answerSDP string, localIP string, localPort int) (string, error) {
	parsed, err := netip.ParseAddr(localIP)
	if err != nil {
		return "", fmt.Errorf("sdp_rewrite: invalid local IP %q: %w", localIP, err)
	}
	if localPort <= 0 || localPort > 65535 {
		return "", errors.New("sdp_rewrite: invalid local port")
	}
	return rewriteSDPCandidatesMulti(answerSDP, []SDPCandidate{
		{IP: parsed.Unmap(), Port: localPort, Priority: 2122260223, Type: "host"},
	}, true)
}

// RewriteAnswerSDPMulti replaces all remote ICE candidates in an Answer SDP with multiple
// loopback relay candidates (distinct foundations and descending priorities) so libwebrtc
// probes every physical path and the Tailscale fallback concurrently via standard ICE.
func RewriteAnswerSDPMulti(answerSDP string, cands []SDPCandidate) (string, error) {
	return rewriteSDPCandidatesMulti(answerSDP, cands, true)
}

func formatCandidateLine(foundation int, c SDPCandidate) string {
	typ := strings.ToLower(strings.TrimSpace(c.Type))
	if typ == "" {
		typ = "host"
	}
	prio := c.Priority
	if prio == 0 {
		prio = 2122260223
	}
	if typ == "srflx" {
		relIP := "0.0.0.0"
		relPort := 0
		if c.RelIP.IsValid() {
			relIP = c.RelIP.Unmap().String()
			if c.RelPort > 0 && c.RelPort <= 65535 {
				relPort = c.RelPort
			}
		} else if c.IP.Is6() {
			relIP = "::"
		}
		return fmt.Sprintf("a=candidate:%d 1 udp %d %s %d typ srflx raddr %s rport %d",
			foundation, prio, c.IP.String(), c.Port, relIP, relPort)
	}
	return fmt.Sprintf("a=candidate:%d 1 udp %d %s %d typ %s",
		foundation, prio, c.IP.String(), c.Port, typ)
}

func rewriteSDPCandidatesMulti(rawSDP string, rawCands []SDPCandidate, rewriteMPorts bool) (string, error) {
	lines := splitSDPLines(rawSDP)
	if len(lines) == 0 {
		return "", errors.New("sdp_rewrite: empty SDP")
	}
	cands := make([]SDPCandidate, 0, len(rawCands))
	for _, c := range rawCands {
		ip := c.IP.Unmap()
		if !ip.IsValid() || c.Port <= 0 || c.Port > 65535 {
			continue
		}
		c.IP = ip
		cands = append(cands, c)
	}
	if len(cands) == 0 {
		return "", errors.New("sdp_rewrite: no valid candidates provided")
	}

	primary := cands[0]
	targetIP := primary.IP
	targetPort := primary.Port
	addrFamily := "IP4"
	if targetIP.Is6() {
		addrFamily = "IP6"
	}
	candLines := make([]string, 0, len(cands))
	for i, c := range cands {
		candLines = append(candLines, formatCandidateLine(i+1, c))
	}
	connLine := fmt.Sprintf("c=IN %s %s", addrFamily, targetIP.String())

	// Split into session header + per-m-section slices so we inject candidates cleanly
	// at the end of each active m-section.
	type section struct {
		isMedia  bool
		active   bool
		lines    []string
	}

	var sections []section
	cur := section{isMedia: false, active: false}

	for _, line := range lines {
		if strings.HasPrefix(line, "m=") {
			sections = append(sections, cur)
			fields := strings.Fields(line)
			port := 0
			if len(fields) >= 2 {
				port, _ = strconv.Atoi(fields[1])
			}
			active := port > 0
			mLine := line
			if rewriteMPorts && active && len(fields) >= 4 {
				fields[1] = strconv.Itoa(targetPort)
				mLine = strings.Join(fields, " ")
			}
			cur = section{
				isMedia: true,
				active:  active,
				lines:   []string{mLine},
			}
			continue
		}

		// Drop all original candidates and end-of-candidates markers.
		if strings.HasPrefix(line, "a=candidate:") || line == "a=end-of-candidates" {
			continue
		}
		// Track bundle-only m-sections (port=0 + a=bundle-only is active in RFC 8843).
		if cur.isMedia && line == "a=bundle-only" {
			cur.active = true
		}
		// Rewrite connection line inside active m-sections (and non-zero session-level c= lines).
		if strings.HasPrefix(line, "c=IN ") {
			if cur.isMedia && cur.active {
				cur.lines = append(cur.lines, connLine)
				continue
			}
			if !cur.isMedia && !strings.HasSuffix(line, " 0.0.0.0") && !strings.HasSuffix(line, " ::") {
				cur.lines = append(cur.lines, connLine)
				continue
			}
		}
		// Keep a=rtcp:<port> consistent when rewriting Answer m-lines.
		if rewriteMPorts && cur.isMedia && cur.active && strings.HasPrefix(line, "a=rtcp:") {
			cur.lines = append(cur.lines, fmt.Sprintf("a=rtcp:%d IN %s %s", targetPort, addrFamily, targetIP.String()))
			continue
		}
		cur.lines = append(cur.lines, line)
	}
	sections = append(sections, cur)

	var out []string
	injectedAny := false
	for _, sec := range sections {
		out = append(out, sec.lines...)
		if sec.isMedia && sec.active {
			out = append(out, candLines...)
			out = append(out, "a=end-of-candidates")
			injectedAny = true
		}
	}
	if !injectedAny {
		return "", errors.New("sdp_rewrite: no active media sections found in SDP")
	}
	return strings.Join(out, "\r\n") + "\r\n", nil
}

// DetectAnswerVideoCodec parses the m=video section of an Answer SDP and returns "H265" or "H264".
func DetectAnswerVideoCodec(answerSDP string) string {
	inVideo := false
	for _, line := range splitSDPLines(answerSDP) {
		if strings.HasPrefix(line, "m=") {
			inVideo = strings.HasPrefix(line, "m=video ")
			continue
		}
		if !inVideo {
			continue
		}
		if strings.HasPrefix(line, "a=rtpmap:") {
			upper := strings.ToUpper(line)
			if strings.Contains(upper, " H265/") || strings.Contains(upper, " HEVC/") {
				return "H265"
			}
			if strings.Contains(upper, " H264/") {
				return "H264"
			}
		}
	}
	return ""
}
