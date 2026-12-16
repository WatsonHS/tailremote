package main

/*
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include "tailbridge_types.h"

static inline void tb_call_json(tb_json_cb cb, void *ctx, const char *s) {
    if (cb != NULL) {
        cb(ctx, s);
    }
}

static inline void tb_call_string(tb_string_cb cb, void *ctx, const char *s) {
    if (cb != NULL) {
        cb(ctx, s);
    }
}
*/
import "C"

import (
	"context"
	"encoding/json"
	"sync"
	"time"
	"unsafe"

	"tailremote-ios/core/internal/bridge"
)

var (
	globalMu    sync.Mutex
	globalCbs   C.tb_callbacks_t
	globalNode  *bridge.Node
	globalRelay *bridge.RelaySession
)

func emitJSON(cb C.tb_json_cb, ctx unsafe.Pointer, v any) {
	if cb == nil {
		return
	}
	raw, err := json.Marshal(v)
	if err != nil {
		return
	}
	cs := C.CString(string(raw))
	C.tb_call_json(cb, ctx, cs)
	C.free(unsafe.Pointer(cs))
}

func emitString(cb C.tb_string_cb, ctx unsafe.Pointer, s string) {
	if cb == nil {
		return
	}
	cs := C.CString(s)
	C.tb_call_string(cb, ctx, cs)
	C.free(unsafe.Pointer(cs))
}

func jsonEnvelope(v any, err error) *C.char {
	if err != nil {
		payload := map[string]any{"ok": false, "error": err.Error()}
		if v != nil {
			payload["data"] = v
		}
		b, _ := json.Marshal(payload)
		return C.CString(string(b))
	}
	b, _ := json.Marshal(map[string]any{"ok": true, "data": v})
	return C.CString(string(b))
}

//export tb_init
func tb_init(cbs C.tb_callbacks_t) {
	globalMu.Lock()
	defer globalMu.Unlock()

	globalCbs = cbs
	if globalRelay != nil {
		globalRelay.Close()
	}
	if globalNode != nil {
		globalNode.Stop()
	}

	globalNode = bridge.NewNode(bridge.NodeCallbacks{
		OnNodeStatus: func(st bridge.NodeStatus) {
			globalMu.Lock()
			cb := globalCbs.on_node_status
			ctx := globalCbs.ctx
			globalMu.Unlock()
			emitJSON(cb, ctx, st)
		},
		OnAuthURL: func(authURL string) {
			globalMu.Lock()
			cb := globalCbs.on_auth_url
			ctx := globalCbs.ctx
			globalMu.Unlock()
			emitString(cb, ctx, authURL)
		},
		OnLog: func(line string) {
			globalMu.Lock()
			cb := globalCbs.on_log
			ctx := globalCbs.ctx
			globalMu.Unlock()
			emitString(cb, ctx, line)
		},
	})

	globalRelay = bridge.NewRelaySession(globalNode, bridge.RelayCallbacks{
		OnControl: func(rawJSON string) {
			globalMu.Lock()
			cb := globalCbs.on_control_event
			ctx := globalCbs.ctx
			globalMu.Unlock()
			if cb != nil {
				cs := C.CString(rawJSON)
				C.tb_call_json(cb, ctx, cs)
				C.free(unsafe.Pointer(cs))
			}
		},
		OnLog: func(line string) {
			globalMu.Lock()
			cb := globalCbs.on_log
			ctx := globalCbs.ctx
			globalMu.Unlock()
			emitString(cb, ctx, line)
		},
	})

	relayRef := globalRelay
	globalNode.SetOnPhysicalInterfaceChanged(func(ifName string) {
		relayRef.OnPhysicalInterfaceSwitched(ifName)
	})
}

func getNode() *bridge.Node {
	globalMu.Lock()
	defer globalMu.Unlock()
	return globalNode
}

func getRelay() *bridge.RelaySession {
	globalMu.Lock()
	defer globalMu.Unlock()
	return globalRelay
}

//export tb_set_default_interface
func tb_set_default_interface(ifName *C.char) {
	if ifName == nil {
		return
	}
	name := C.GoString(ifName)
	if node := getNode(); node != nil {
		node.NotifyPhysicalInterfaceChange(name)
	} else {
		bridge.SetDefaultInterface(name)
	}
}

//export tb_set_udp_direct_bypass
func tb_set_udp_direct_bypass(enabled C.int) {
	on := enabled != 0
	if node := getNode(); node != nil {
		node.SetUDPDirectBypass(on)
	} else {
		bridge.SetUDPDirectBypass(on)
	}
}

//export tb_rebind_and_restun
func tb_rebind_and_restun() {
	if node := getNode(); node != nil {
		node.RebindAndReSTUN()
	}
}

//export tb_free_string
func tb_free_string(s *C.char) {
	if s != nil {
		C.free(unsafe.Pointer(s))
	}
}

//export tb_node_start
func tb_node_start(configJSON *C.char) *C.char {
	node := getNode()
	if node == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	var cfg bridge.NodeConfig
	if err := json.Unmarshal([]byte(C.GoString(configJSON)), &cfg); err != nil {
		return jsonEnvelope(nil, err)
	}
	if err := node.Start(cfg); err != nil {
		return jsonEnvelope(nil, err)
	}
	return jsonEnvelope(node.Status(), nil)
}

//export tb_node_login_interactive
func tb_node_login_interactive() *C.char {
	node := getNode()
	if node == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	return jsonEnvelope(true, node.StartLoginInteractive())
}

//export tb_node_logout
func tb_node_logout() *C.char {
	if relay := getRelay(); relay != nil {
		relay.Close()
	}
	node := getNode()
	if node == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	return jsonEnvelope(true, node.Logout())
}

//export tb_node_stop
func tb_node_stop() {
	if relay := getRelay(); relay != nil {
		relay.Close()
	}
	if node := getNode(); node != nil {
		node.Stop()
	}
}

//export tb_node_status_json
func tb_node_status_json() *C.char {
	node := getNode()
	if node == nil {
		return jsonEnvelope(bridge.NodeStatus{State: "stopped"}, nil)
	}
	return jsonEnvelope(node.Status(), nil)
}

//export tb_discover_hosts_json
func tb_discover_hosts_json() *C.char {
	node := getNode()
	if node == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	hosts, err := node.DiscoverHosts(ctx)
	return jsonEnvelope(hosts, err)
}

//export tb_host_status_json
func tb_host_status_json(hostURL *C.char) *C.char {
	node := getNode()
	if node == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	hs, err := node.GetHostStatus(ctx, C.GoString(hostURL))
	return jsonEnvelope(hs, err)
}

//export tb_probe_peer_path_json
func tb_probe_peer_path_json(hostURL *C.char) *C.char {
	node := getNode()
	if node == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	info, err := node.ProbePeerPath(ctx, C.GoString(hostURL))
	return jsonEnvelope(info, err)
}

//export tb_wake_peer_json
func tb_wake_peer_json(relayHostURL *C.char, mac *C.char, broadcast *C.char) *C.char {
	node := getNode()
	if node == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	err := node.WakePeer(ctx, C.GoString(relayHostURL), C.GoString(mac), C.GoString(broadcast))
	return jsonEnvelope(true, err)
}

//export tb_get_clipboard_json
func tb_get_clipboard_json(hostURL *C.char) *C.char {
	node := getNode()
	if node == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	text, err := node.GetClipboard(ctx, C.GoString(hostURL))
	return jsonEnvelope(text, err)
}

//export tb_set_clipboard_json
func tb_set_clipboard_json(hostURL *C.char, text *C.char) *C.char {
	node := getNode()
	if node == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	err := node.SetClipboard(ctx, C.GoString(hostURL), C.GoString(text))
	return jsonEnvelope(true, err)
}

//export tb_relay_negotiate_offer_json
func tb_relay_negotiate_offer_json(reqJSON *C.char) *C.char {
	relay := getRelay()
	if relay == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	var req bridge.NegotiateRequest
	if err := json.Unmarshal([]byte(C.GoString(reqJSON)), &req); err != nil {
		return jsonEnvelope(nil, err)
	}
	resp, err := relay.NegotiateOffer(req)
	return jsonEnvelope(resp, err)
}

//export tb_relay_renegotiate_offer_json
func tb_relay_renegotiate_offer_json(offerSDP *C.char) *C.char {
	relay := getRelay()
	if relay == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	answerSDP, err := relay.RenegotiateOffer(C.GoString(offerSDP))
	return jsonEnvelope(answerSDP, err)
}

//export tb_relay_close_session
func tb_relay_close_session() {
	if relay := getRelay(); relay != nil {
		relay.Close()
	}
}

//export tb_relay_stats_json
func tb_relay_stats_json() *C.char {
	relay := getRelay()
	if relay == nil {
		return jsonEnvelope(bridge.RelayStats{Active: false}, nil)
	}
	return jsonEnvelope(relay.Stats(), nil)
}

func main() {}
