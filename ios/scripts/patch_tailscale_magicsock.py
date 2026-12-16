#!/usr/bin/env python3
"""Prepare a patched APFS copy of tailscale.com module for TailRemote iOS:
1. net/netns/netns_darwin.go:
   UDP-only physical interface binding (bypasses proxy utun for STUN/P2P while keeping
   TCP controlplane/DERP Fake-IP proxy compatible).
2. derp/derphttp/derphttp_client.go:
   Region-wide 3-pass staggered Happy-Eyeballs TCP+TLS dialing:
     Pass 1: tcp4 HostName across all nodes in region (Fake-IP proxy compatible)
     Pass 2: tcp4 raw IPv4 across all nodes in region (broken-DNS fallback)
     Pass 3: tcp6 raw IPv6/HostName across all nodes in region (IPv6-only fallback)
   Prevents 5G native IPv6 + IPv4-only proxy TUN from trapping derphttp in an endless
   PreferIPv6() -> TLS EOF loop, and prevents a single blackholed DERP node (e.g. derp17d)
   from exhausting the 10s connect budget before trying sibling nodes (derp17b/derp17c).
"""
import os
import shutil
import sys


def replace_exact(content: str, old: str, new: str, label: str) -> str:
    count = content.count(old)
    if count != 1:
        raise RuntimeError(
            f"derphttp_client.go patch [{label}] expected 1 match, found {count}"
        )
    return content.replace(old, new, 1)


def patch_derphttp_client(ts_dir: str) -> None:
    path = os.path.join(ts_dir, "derp", "derphttp", "derphttp_client.go")
    os.chmod(os.path.dirname(path), 0o755)
    os.chmod(path, 0o644)
    with open(path, "r", encoding="utf-8") as f:
        src = f.read()

    # 1. Track pre-handshaked TLS conn from dialRegionTLS inside connectLocked.
    src = replace_exact(
        src,
        """\tvar node *tailcfg.DERPNode // nil when using c.url to dial
\tvar idealNodeInRegion bool
\tswitch {""",
        """\tvar node *tailcfg.DERPNode // nil when using c.url to dial
\tvar preHandshakedTLS *tls.Conn
\tvar idealNodeInRegion bool
\tswitch {""",
        "connectLocked-preTLS-var",
    )

    src = replace_exact(
        src,
        """\tdefault:
\t\tc.logf("%s: connecting to derp-%d (%v)", caller, reg.RegionID, reg.RegionCode)
\t\ttcpConn, node, err = c.dialRegion(ctx, reg)
\t\tidealNodeInRegion = err == nil && reg.Nodes[0] == node
\t}""",
        """\tdefault:
\t\tc.logf("%s: connecting to derp-%d (%v)", caller, reg.RegionID, reg.RegionCode)
\t\tif c.useHTTPS() {
\t\t\ttcpConn, preHandshakedTLS, node, err = c.dialRegionTLS(ctx, reg)
\t\t} else {
\t\t\ttcpConn, node, err = c.dialRegion(ctx, reg)
\t\t}
\t\tidealNodeInRegion = err == nil && reg.Nodes[0] == node
\t}""",
        "connectLocked-dialRegionTLS",
    )

    src = replace_exact(
        src,
        """\tif c.useHTTPS() {
\t\ttlsConn := c.tlsClient(tcpConn, node)
\t\thttpConn = tlsConn

\t\t// Force a handshake now (instead of waiting for it to
\t\t// be done implicitly on read/write) so we can check
\t\t// the ConnectionState.
\t\tif err := tlsConn.Handshake(); err != nil {
\t\t\treturn nil, 0, err
\t\t}""",
        """\tif c.useHTTPS() {
\t\tvar tlsConn *tls.Conn
\t\tif preHandshakedTLS != nil {
\t\t\ttlsConn = preHandshakedTLS
\t\t\thttpConn = tlsConn
\t\t} else {
\t\t\ttlsConn = c.tlsClient(tcpConn, node)
\t\t\thttpConn = tlsConn

\t\t\t// Force a handshake now (instead of waiting for it to
\t\t\t// be done implicitly on read/write) so we can check
\t\t\t// the ConnectionState.
\t\t\tif err := tlsConn.Handshake(); err != nil {
\t\t\t\treturn nil, 0, err
\t\t\t}
\t\t}""",
        "connectLocked-reuse-preTLS",
    )

    # 2. Replace DialRegionTLS and dialNode with region-wide 3-pass staggered Happy-Eyeballs.
    src = replace_exact(
        src,
        """func (c *Client) DialRegionTLS(ctx context.Context, reg *tailcfg.DERPRegion) (tlsConn *tls.Conn, connClose io.Closer, node *tailcfg.DERPNode, err error) {
\ttcpConn, node, err := c.dialRegion(ctx, reg)
\tif err != nil {
\t\treturn nil, nil, nil, fmt.Errorf("dialRegion(%d): %w", reg.RegionID, err)
\t}
\tdone := make(chan bool) // unbuffered
\tdefer close(done)

\ttlsConn = c.tlsClient(tcpConn, node)
\tgo func() {
\t\tselect {
\t\tcase <-done:
\t\tcase <-ctx.Done():
\t\t\ttcpConn.Close()
\t\t}
\t}()
\terr = tlsConn.Handshake()
\tif err != nil {
\t\treturn nil, nil, nil, err
\t}
\tselect {
\tcase done <- true:
\t\treturn tlsConn, tcpConn, node, nil
\tcase <-ctx.Done():
\t\treturn nil, nil, nil, ctx.Err()
\t}
}""",
        """func (c *Client) DialRegionTLS(ctx context.Context, reg *tailcfg.DERPRegion) (tlsConn *tls.Conn, connClose io.Closer, node *tailcfg.DERPNode, err error) {
\ttcpConn, tlsConn, node, err := c.dialRegionTLS(ctx, reg)
\tif err != nil {
\t\treturn nil, nil, nil, fmt.Errorf("dialRegion(%d): %w", reg.RegionID, err)
\t}
\treturn tlsConn, tcpConn, node, nil
}

type derpDialCandidate struct {
\tnode  *tailcfg.DERPNode
\tproto string
\tdst   string
}

func (c *Client) nodePort(n *tailcfg.DERPNode) string {
\tport := "443"
\tif !c.useHTTPS() {
\t\tport = "3340"
\t}
\tif n.DERPPort != 0 {
\t\tport = fmt.Sprint(n.DERPPort)
\t}
\treturn port
}

func isValidCandidateFamily(proto, dst string) bool {
\tif dst == "" {
\t\treturn false
\t}
\tif ip, err := netip.ParseAddr(dst); err == nil {
\t\tif (proto == "tcp4" && ip.Is6()) || (proto == "tcp6" && ip.Is4()) {
\t\t\treturn false
\t\t}
\t}
\treturn true
}

func (c *Client) dialOneCandidateTLS(ctx context.Context, cand derpDialCandidate, attemptTimeout time.Duration) (net.Conn, *tls.Conn, error) {
\tport := c.nodePort(cand.node)
\tattemptCtx, cancel := context.WithTimeout(ctx, attemptTimeout)
\tdefer cancel()

\tdialCtx, dialCancel := context.WithTimeout(attemptCtx, dialNodeTimeout)
\tconn, err := c.dialContext(dialCtx, cand.proto, net.JoinHostPort(cand.dst, port))
\tdialCancel()
\tif err != nil {
\t\tc.logf("derphttp: candidate %s %s:%s dial failed: %v", cand.proto, cand.dst, port, err)
\t\treturn nil, nil, err
\t}

\ttlsConn := c.tlsClient(conn, cand.node)
\terr = tlsConn.HandshakeContext(attemptCtx)
\tif err != nil {
\t\tconn.Close()
\t\tc.logf("derphttp: candidate %s %s:%s tls failed: %v", cand.proto, cand.dst, port, err)
\t\treturn nil, nil, err
\t}

\tc.logf("derphttp: connected via %s %s:%s", cand.proto, cand.dst, port)
\treturn conn, tlsConn, nil
}

// raceCandidatesTLS dials candidates with staggered Happy-Eyeballs concurrency:
// candidate i+1 starts after stagger or immediately when candidate i fails,
// whichever happens first. The first candidate to complete TLS wins and cancels the rest.
func (c *Client) raceCandidatesTLS(ctx context.Context, cands []derpDialCandidate, stagger, attemptTimeout time.Duration) (net.Conn, *tls.Conn, *tailcfg.DERPNode, error) {
\tif len(cands) == 0 {
\t\treturn nil, nil, nil, nil
\t}
\traceCtx, raceCancel := context.WithCancel(ctx)
\tdefer raceCancel()

\ttype winRes struct {
\t\ttcpConn net.Conn
\t\ttlsConn *tls.Conn
\t\tnode    *tailcfg.DERPNode
\t}
\ttype failRes struct {
\t\tidx int
\t\terr error
\t}

\tvar winMu sync.Mutex
\twon := false
\twinCh := make(chan winRes, 1)
\tfailCh := make(chan failRes, len(cands))

\tlaunch := func(idx int) {
\t\tcand := cands[idx]
\t\tgo func() {
\t\t\ttcpConn, tlsConn, err := c.dialOneCandidateTLS(raceCtx, cand, attemptTimeout)
\t\t\tif err != nil {
\t\t\t\tfailCh <- failRes{idx: idx, err: err}
\t\t\t\treturn
\t\t\t}
\t\t\twinMu.Lock()
\t\t\tif won || raceCtx.Err() != nil {
\t\t\t\twinMu.Unlock()
\t\t\t\ttcpConn.Close()
\t\t\t\treturn
\t\t\t}
\t\t\twon = true
\t\t\twinMu.Unlock()
\t\t\traceCancel()
\t\t\twinCh <- winRes{tcpConn: tcpConn, tlsConn: tlsConn, node: cand.node}
\t\t}()
\t}

\tvar firstErr error
\tfailed := 0
\tlaunched := 0

\tfor launched < len(cands) {
\t\tcurIdx := launched
\t\tlaunch(curIdx)
\t\tlaunched++
\t\tif launched == len(cands) {
\t\t\tbreak
\t\t}
\t\ttimer := time.NewTimer(stagger)
\t\tadvanced := false
\t\tfor !advanced {
\t\t\tselect {
\t\t\tcase w := <-winCh:
\t\t\t\ttimer.Stop()
\t\t\t\treturn w.tcpConn, w.tlsConn, w.node, nil
\t\t\tcase f := <-failCh:
\t\t\t\tfailed++
\t\t\t\tif firstErr == nil {
\t\t\t\t\tfirstErr = f.err
\t\t\t\t}
\t\t\t\tif f.idx == curIdx {
\t\t\t\t\ttimer.Stop()
\t\t\t\t\tadvanced = true
\t\t\t\t}
\t\t\tcase <-timer.C:
\t\t\t\tadvanced = true
\t\t\tcase <-ctx.Done():
\t\t\t\ttimer.Stop()
\t\t\t\treturn nil, nil, nil, ctx.Err()
\t\t\t}
\t\t}
\t}

\tfor failed < launched {
\t\tselect {
\t\tcase w := <-winCh:
\t\t\treturn w.tcpConn, w.tlsConn, w.node, nil
\t\tcase f := <-failCh:
\t\t\tfailed++
\t\t\tif firstErr == nil {
\t\t\t\tfirstErr = f.err
\t\t\t}
\t\tcase <-ctx.Done():
\t\t\treturn nil, nil, nil, ctx.Err()
\t\t}
\t}

\treturn nil, nil, nil, firstErr
}

func (c *Client) dialRegionTLS(ctx context.Context, reg *tailcfg.DERPRegion) (net.Conn, *tls.Conn, *tailcfg.DERPNode, error) {
\tif len(reg.Nodes) == 0 {
\t\treturn nil, nil, nil, fmt.Errorf("no nodes for %s", c.targetString(reg))
\t}

\tvar nodes []*tailcfg.DERPNode
\tfor _, n := range reg.Nodes {
\t\tif !n.STUNOnly {
\t\t\tnodes = append(nodes, n)
\t\t}
\t}
\tif len(nodes) == 0 {
\t\treturn nil, nil, nil, fmt.Errorf("no non-STUNOnly nodes for %s", c.targetString(reg))
\t}

\t// Honor explicit HTTP proxy environment if configured.
\tif buildfeatures.HasUseProxy {
\t\tif proxyFromEnv, ok := feature.HookProxyFromEnvironment.GetOk(); ok {
\t\t\tvar proxyErr error
\t\t\tusedProxy := false
\t\t\tfor _, n := range nodes {
\t\t\t\tproxyReq := &http.Request{
\t\t\t\t\tMethod: "GET",
\t\t\t\t\tURL: &url.URL{
\t\t\t\t\t\tScheme: "https",
\t\t\t\t\t\tHost:   c.tlsServerName(n),
\t\t\t\t\t\tPath:   "/",
\t\t\t\t\t},
\t\t\t\t}
\t\t\t\tproxyURL, err := proxyFromEnv(proxyReq)
\t\t\t\tif err != nil || proxyURL == nil {
\t\t\t\t\tcontinue
\t\t\t\t}
\t\t\t\tusedProxy = true
\t\t\t\tconn, err := c.dialNodeUsingProxy(ctx, n, proxyURL)
\t\t\t\tif err != nil {
\t\t\t\t\tif proxyErr == nil {
\t\t\t\t\t\tproxyErr = err
\t\t\t\t\t}
\t\t\t\t\tcontinue
\t\t\t\t}
\t\t\t\thsCtx, hsCancel := context.WithTimeout(ctx, 4*time.Second)
\t\t\t\ttlsConn := c.tlsClient(conn, n)
\t\t\t\terr = tlsConn.HandshakeContext(hsCtx)
\t\t\t\thsCancel()
\t\t\t\tif err == nil {
\t\t\t\t\treturn conn, tlsConn, n, nil
\t\t\t\t}
\t\t\t\tconn.Close()
\t\t\t\tif proxyErr == nil {
\t\t\t\t\tproxyErr = err
\t\t\t\t}
\t\t\t}
\t\t\tif usedProxy {
\t\t\t\treturn nil, nil, nil, proxyErr
\t\t\t}
\t\t}
\t}

\tctx = sockstats.WithSockStats(ctx, sockstats.LabelDERPHTTPClient, c.logf)

\t// Pass 1: tcp4 HostName across all nodes in region (Fake-IP proxy + normal DNS).
\tvar pass1 []derpDialCandidate
\tfor _, n := range nodes {
\t\tif shouldDialProto(n.IPv4, netip.Addr.Is4) && isValidCandidateFamily("tcp4", n.HostName) {
\t\t\tpass1 = append(pass1, derpDialCandidate{node: n, proto: "tcp4", dst: n.HostName})
\t\t}
\t}
\t// Pass 2: tcp4 raw IPv4 across all nodes (fallback if DNS/Fake-IP fails).
\tvar pass2 []derpDialCandidate
\tfor _, n := range nodes {
\t\tif shouldDialProto(n.IPv4, netip.Addr.Is4) && n.IPv4 != "" && n.IPv4 != n.HostName && isValidCandidateFamily("tcp4", n.IPv4) {
\t\t\tpass2 = append(pass2, derpDialCandidate{node: n, proto: "tcp4", dst: n.IPv4})
\t\t}
\t}
\t// Pass 3: tcp6 across all nodes (fallback for IPv6-only networks).
\tvar pass3 []derpDialCandidate
\tfor _, n := range nodes {
\t\tif shouldDialProto(n.IPv6, netip.Addr.Is6) {
\t\t\tdst := cmp.Or(n.IPv6, n.HostName)
\t\t\tif isValidCandidateFamily("tcp6", dst) {
\t\t\t\tpass3 = append(pass3, derpDialCandidate{node: n, proto: "tcp6", dst: dst})
\t\t\t}
\t\t}
\t}

\tif len(pass1) == 0 && len(pass2) == 0 && len(pass3) == 0 {
\t\treturn nil, nil, nil, errors.New("both IPv4 and IPv6 are explicitly disabled for node")
\t}

\tvar firstErr error
\tpasses := []struct {
\t\tcands   []derpDialCandidate
\t\tstagger time.Duration
\t\ttimeout time.Duration
\t}{
\t\t{pass1, 900 * time.Millisecond, 3200 * time.Millisecond},
\t\t{pass2, 500 * time.Millisecond, 2200 * time.Millisecond},
\t\t{pass3, 500 * time.Millisecond, 2200 * time.Millisecond},
\t}
\tfor _, p := range passes {
\t\tif len(p.cands) == 0 || ctx.Err() != nil {
\t\t\tcontinue
\t\t}
\t\ttcpConn, tlsConn, node, err := c.raceCandidatesTLS(ctx, p.cands, p.stagger, p.timeout)
\t\tif err == nil && tcpConn != nil {
\t\t\treturn tcpConn, tlsConn, node, nil
\t\t}
\t\tif firstErr == nil && err != nil {
\t\t\tfirstErr = err
\t\t}
\t}
\tif firstErr != nil {
\t\treturn nil, nil, nil, firstErr
\t}
\treturn nil, nil, nil, ctx.Err()
}""",
        "DialRegionTLS-and-candidates",
    )

    src = replace_exact(
        src,
        """\ttype res struct {
\t\tc   net.Conn
\t\terr error
\t}
\tresc := make(chan res) // must be unbuffered
\tctx, cancel := context.WithTimeout(ctx, dialNodeTimeout)
\tdefer cancel()

\tctx = sockstats.WithSockStats(ctx, sockstats.LabelDERPHTTPClient, c.logf)

\tnwait := 0
\tstartDial := func(dstPrimary, proto string) {
\t\tdst := cmp.Or(dstPrimary, n.HostName)

\t\t// If dialing an IP address directly, check its address family
\t\t// and bail out before incrementing nwait.
\t\tif ip, err := netip.ParseAddr(dst); err == nil {
\t\t\tif proto == "tcp4" && ip.Is6() ||
\t\t\t\tproto == "tcp6" && ip.Is4() {
\t\t\t\treturn
\t\t\t}
\t\t}

\t\tnwait++
\t\tgo func() {
\t\t\tif proto == "tcp4" && c.preferIPv6() {
\t\t\t\tt, tChannel := c.clock.NewTimer(200 * time.Millisecond)
\t\t\t\tselect {
\t\t\t\tcase <-ctx.Done():
\t\t\t\t\t// Either user canceled original context,
\t\t\t\t\t// it timed out, or the v6 dial succeeded.
\t\t\t\t\tt.Stop()
\t\t\t\t\treturn
\t\t\t\tcase <-tChannel:
\t\t\t\t\t// Start v4 dial
\t\t\t\t}
\t\t\t}
\t\t\tport := "443"
\t\t\tif !c.useHTTPS() {
\t\t\t\tport = "3340"
\t\t\t}
\t\t\tif n.DERPPort != 0 {
\t\t\t\tport = fmt.Sprint(n.DERPPort)
\t\t\t}
\t\t\tc, err := c.dialContext(ctx, proto, net.JoinHostPort(dst, port))
\t\t\tselect {
\t\t\tcase resc <- res{c, err}:
\t\t\tcase <-ctx.Done():
\t\t\t\tif c != nil {
\t\t\t\t\tc.Close()
\t\t\t\t}
\t\t\t}
\t\t}()
\t}
\tif shouldDialProto(n.IPv4, netip.Addr.Is4) {
\t\tstartDial(n.IPv4, "tcp4")
\t}
\tif shouldDialProto(n.IPv6, netip.Addr.Is6) {
\t\tstartDial(n.IPv6, "tcp6")
\t}
\tif nwait == 0 {
\t\treturn nil, errors.New("both IPv4 and IPv6 are explicitly disabled for node")
\t}

\tvar firstErr error
\tfor {
\t\tselect {
\t\tcase res := <-resc:
\t\t\tnwait--
\t\t\tif res.err == nil {
\t\t\t\treturn res.c, nil
\t\t\t}
\t\t\tif firstErr == nil {
\t\t\t\tfirstErr = res.err
\t\t\t}
\t\t\tif nwait == 0 {
\t\t\t\treturn nil, firstErr
\t\t\t}
\t\tcase <-ctx.Done():
\t\t\treturn nil, ctx.Err()
\t\t}
\t}""",
        """\tvar cands []derpDialCandidate
\tif shouldDialProto(n.IPv4, netip.Addr.Is4) {
\t\tif isValidCandidateFamily("tcp4", n.HostName) {
\t\t\tcands = append(cands, derpDialCandidate{node: n, proto: "tcp4", dst: n.HostName})
\t\t}
\t\tif n.IPv4 != "" && n.IPv4 != n.HostName && isValidCandidateFamily("tcp4", n.IPv4) {
\t\t\tcands = append(cands, derpDialCandidate{node: n, proto: "tcp4", dst: n.IPv4})
\t\t}
\t}
\tif shouldDialProto(n.IPv6, netip.Addr.Is6) {
\t\tdst := cmp.Or(n.IPv6, n.HostName)
\t\tif isValidCandidateFamily("tcp6", dst) {
\t\t\tcands = append(cands, derpDialCandidate{node: n, proto: "tcp6", dst: dst})
\t\t}
\t}
\tif len(cands) == 0 {
\t\treturn nil, errors.New("both IPv4 and IPv6 are explicitly disabled for node")
\t}

\tport := c.nodePort(n)
\tctx = sockstats.WithSockStats(ctx, sockstats.LabelDERPHTTPClient, c.logf)

\tvar firstErr error
\tfor _, cand := range cands {
\t\tif ctx.Err() != nil {
\t\t\tbreak
\t\t}
\t\tdialCtx, cancel := context.WithTimeout(ctx, dialNodeTimeout)
\t\tconn, err := c.dialContext(dialCtx, cand.proto, net.JoinHostPort(cand.dst, port))
\t\tcancel()
\t\tif err == nil {
\t\t\treturn conn, nil
\t\t}
\t\tif firstErr == nil {
\t\t\tfirstErr = err
\t\t}
\t}
\tif firstErr != nil {
\t\treturn nil, firstErr
\t}
\treturn nil, ctx.Err()""",
        "dialNode-candidate-order",
    )

    with open(path, "w", encoding="utf-8") as f:
        f.write(src)
    print(f"Patched tailscale.com derphttp_client.go cleanly at {ts_dir}")


def patch_sockopts_buffer_stepdown(ts_dir: str) -> None:
    """Step down SO_RCVBUF/SO_SNDBUF on Darwin/iOS instead of failing with ENOBUFS at 7 MiB
    and leaving the kernel UDP receive buffer stuck at iOS's tiny default (~196 KiB)."""
    path = os.path.join(ts_dir, "net", "sockopts", "sockopts.go")
    os.chmod(os.path.dirname(path), 0o755)
    os.chmod(path, 0o644)
    with open(path, "r", encoding="utf-8") as f:
        src = f.read()

    src = replace_exact(
        src,
        """\t"errors"
\t"fmt"
\t"net\"""",
        """\t"errors"
\t"fmt"
\t"log"
\t"net\"""",
        "sockopts-import-log",
    )

    src = replace_exact(
        src,
        """func portableSetBufferSize(pconn nettype.PacketConn, direction BufferDirection, size int) error {
\tif runtime.GOOS == "plan9" {
\t\t// Not supported. Don't try. Avoid logspam.
\t\treturn nil
\t}
\tvar err error
\tif c, ok := pconn.(*net.UDPConn); ok {
\t\tif direction == WriteDirection {
\t\t\terr = c.SetWriteBuffer(size)
\t\t} else {
\t\t\terr = c.SetReadBuffer(size)
\t\t}
\t}
\treturn err
}""",
        """func portableSetBufferSize(pconn nettype.PacketConn, direction BufferDirection, size int) error {
\tif runtime.GOOS == "plan9" {
\t\t// Not supported. Don't try. Avoid logspam.
\t\treturn nil
\t}
\tc, ok := pconn.(*net.UDPConn)
\tif !ok {
\t\treturn nil
\t}
\tcandidates := []int{size, 4 << 20, 3 << 20, 2 << 20, 1 << 20, 512 << 10}
\tvar lastErr error
\tfor _, cand := range candidates {
\t\tif cand > size || cand <= 0 {
\t\t\tcontinue
\t\t}
\t\tif direction == WriteDirection {
\t\t\tlastErr = c.SetWriteBuffer(cand)
\t\t} else {
\t\t\tlastErr = c.SetReadBuffer(cand)
\t\t}
\t\tif lastErr == nil {
\t\t\tlog.Printf("sockopts: set UDP %s buffer to %d bytes (requested %d)", direction, cand, size)
\t\t\treturn nil
\t\t}
\t}
\treturn lastErr
}""",
        "sockopts-stepdown",
    )

    with open(path, "w", encoding="utf-8") as f:
        f.write(src)
    print(f"Patched tailscale.com sockopts.go buffer step-down cleanly at {ts_dir}")


def patch_pion_webrtc_rtx(pion_dir: str) -> None:
    """Enlarge Pion v4's TrackRemote repairStreamChannel from 50 -> 512 packets and
    return dropped buffers to rtxPool so 4K RTX bursts never silently overflow."""
    path = os.path.join(pion_dir, "rtpreceiver.go")
    os.chmod(os.path.dirname(path), 0o755)
    os.chmod(path, 0o644)
    with open(path, "r", encoding="utf-8") as f:
        src = f.read()

    src = replace_exact(
        src,
        "\ttrack.repairStreamChannel = make(chan rtxPacketWithAttributes, 50)",
        "\ttrack.repairStreamChannel = make(chan rtxPacketWithAttributes, 512)",
        "pion-rtx-channel-cap",
    )
    src = replace_exact(
        src,
        """\t\t\tcase repairStreamChannel <- rtxPacketWithAttributes{pkt: b[:i-2], attributes: attributes, pool: &r.rtxPool}:
\t\t\tdefault:
\t\t\t\t// skip the RTX packet if the repair stream channel is full, could be blocked in the application's read loop
\t\t\t}""",
        """\t\t\tcase repairStreamChannel <- rtxPacketWithAttributes{pkt: b[:i-2], attributes: attributes, pool: &r.rtxPool}:
\t\t\tdefault:
\t\t\t\t// skip the RTX packet if the repair stream channel is full and return buffer to pool
\t\t\t\tr.rtxPool.Put(b) // nolint:staticcheck
\t\t\t}""",
        "pion-rtx-channel-pool-return",
    )

    with open(path, "w", encoding="utf-8") as f:
        f.write(src)
    print(f"Patched pion/webrtc/v4 rtpreceiver.go RTX channel (50->512) cleanly at {pion_dir}")

    mux_path = os.path.join(pion_dir, "internal", "mux", "mux.go")
    os.chmod(os.path.dirname(mux_path), 0o755)
    os.chmod(mux_path, 0o644)
    with open(mux_path, "r", encoding="utf-8") as f:
        mux_src = f.read()
    mux_src = replace_exact(
        mux_src,
        "\tmaxBufferSize = 1000 * 1000 // 1MB",
        "\tmaxBufferSize = 4 * 1000 * 1000 // 4MB (enlarged for 4K HEVC bursts)",
        "pion-mux-buffer-4mb",
    )
    with open(mux_path, "w", encoding="utf-8") as f:
        f.write(mux_src)
    print(f"Patched pion/webrtc/v4 internal/mux/mux.go buffer (1MB->4MB) cleanly at {pion_dir}")


def main() -> None:
    if len(sys.argv) not in (3, 4):
        print(f"Usage: {sys.argv[0]} <core_dir> <ts_patch_dir> [pion_patch_dir]", file=sys.stderr)
        sys.exit(2)

    core_dir = sys.argv[1]
    ts_dir = sys.argv[2]
    pion_dir = sys.argv[3] if len(sys.argv) == 4 else None

    netns_dst = os.path.join(ts_dir, "net", "netns", "netns_darwin.go")
    os.chmod(os.path.dirname(netns_dst), 0o755)
    if os.path.exists(netns_dst):
        os.chmod(netns_dst, 0o644)
    shutil.copyfile(os.path.join(core_dir, "overlays", "netns_darwin.go.patch"), netns_dst)
    print(f"Patched tailscale.com netns_darwin.go cleanly at {ts_dir}")

    patch_derphttp_client(ts_dir)
    patch_sockopts_buffer_stepdown(ts_dir)
    if pion_dir:
        patch_pion_webrtc_rtx(pion_dir)


if __name__ == "__main__":
    main()
