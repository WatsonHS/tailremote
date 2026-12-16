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

static inline void tb_call_video(tb_video_frame_cb cb, void *ctx, int codec, const uint8_t *data, int len, int64_t pts_us, int is_keyframe) {
    if (cb != NULL) {
        cb(ctx, codec, data, len, pts_us, is_keyframe);
    }
}

static inline void tb_call_audio(tb_audio_frame_cb cb, void *ctx, const uint8_t *data, int len, int64_t pts_us) {
    if (cb != NULL) {
        cb(ctx, data, len, pts_us);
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

type cScratchBuf struct {
	ptr unsafe.Pointer
	cap int
}

func (b *cScratchBuf) copyFrom(data []byte) (*C.uint8_t, C.int) {
	n := len(data)
	if n == 0 {
		return nil, 0
	}
	if n > b.cap {
		newCap := n
		if newCap < 65536 {
			newCap = 65536
		}
		if b.ptr != nil {
			C.free(b.ptr)
		}
		b.ptr = C.malloc(C.size_t(newCap))
		b.cap = newCap
	}
	C.memcpy(b.ptr, unsafe.Pointer(&data[0]), C.size_t(n))
	return (*C.uint8_t)(b.ptr), C.int(n)
}

var (
	globalMu      sync.Mutex
	globalCbs     C.tb_callbacks_t
	globalNode    *bridge.Node
	globalSession *bridge.Session
	videoCbMu     sync.Mutex
	audioCbMu     sync.Mutex
	videoScratch  cScratchBuf
	audioScratch  cScratchBuf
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
		b, _ := json.Marshal(map[string]any{"ok": false, "error": err.Error()})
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
	if globalNode != nil {
		if globalSession != nil {
			globalSession.Disconnect()
		}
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

	globalSession = bridge.NewSession(globalNode, bridge.SessionCallbacks{
		OnState: func(ev bridge.SessionStateEvent) {
			globalMu.Lock()
			cb := globalCbs.on_session_state
			ctx := globalCbs.ctx
			globalMu.Unlock()
			emitJSON(cb, ctx, ev)
		},
		OnStats: func(stats bridge.SessionStats) {
			globalMu.Lock()
			cb := globalCbs.on_session_stats
			ctx := globalCbs.ctx
			globalMu.Unlock()
			emitJSON(cb, ctx, stats)
		},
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
		OnVideoFrame: func(codec int, data []byte, ptsMicros int64, isKeyframe bool) {
			globalMu.Lock()
			cb := globalCbs.on_video_frame
			ctx := globalCbs.ctx
			globalMu.Unlock()
			if cb == nil || len(data) == 0 {
				return
			}
			videoCbMu.Lock()
			ptr, n := videoScratch.copyFrom(data)
			kf := C.int(0)
			if isKeyframe {
				kf = 1
			}
			C.tb_call_video(cb, ctx, C.int(codec), ptr, n, C.int64_t(ptsMicros), kf)
			videoCbMu.Unlock()
		},
		OnAudioFrame: func(opusPayload []byte, ptsMicros int64) {
			globalMu.Lock()
			cb := globalCbs.on_audio_frame
			ctx := globalCbs.ctx
			globalMu.Unlock()
			if cb == nil || len(opusPayload) == 0 {
				return
			}
			audioCbMu.Lock()
			ptr, n := audioScratch.copyFrom(opusPayload)
			C.tb_call_audio(cb, ctx, ptr, n, C.int64_t(ptsMicros))
			audioCbMu.Unlock()
		},
		OnLog: func(line string) {
			globalMu.Lock()
			cb := globalCbs.on_log
			ctx := globalCbs.ctx
			globalMu.Unlock()
			emitString(cb, ctx, line)
		},
	})
}

func getNode() *bridge.Node {
	globalMu.Lock()
	defer globalMu.Unlock()
	return globalNode
}

func getSession() *bridge.Session {
	globalMu.Lock()
	defer globalMu.Unlock()
	return globalSession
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
	if sess := getSession(); sess != nil {
		sess.Disconnect()
	}
	node := getNode()
	if node == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	return jsonEnvelope(true, node.Logout())
}

//export tb_node_stop
func tb_node_stop() {
	if sess := getSession(); sess != nil {
		sess.Disconnect()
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

//export tb_session_connect
func tb_session_connect(configJSON *C.char) *C.char {
	sess := getSession()
	if sess == nil {
		return jsonEnvelope(nil, context.Canceled)
	}
	var cfg bridge.SessionConfig
	if err := json.Unmarshal([]byte(C.GoString(configJSON)), &cfg); err != nil {
		return jsonEnvelope(nil, err)
	}
	err := sess.Connect(cfg)
	return jsonEnvelope(true, err)
}

//export tb_session_disconnect
func tb_session_disconnect() {
	if sess := getSession(); sess != nil {
		sess.Disconnect()
	}
}

//export tb_session_request_keyframe
func tb_session_request_keyframe() {
	if sess := getSession(); sess != nil {
		sess.RequestKeyframe()
	}
}

//export tb_session_send_mouse_move
func tb_session_send_mouse_move(x C.double, y C.double, modifiers C.uint8_t, dragging C.int) {
	if sess := getSession(); sess != nil {
		sess.SendMouseMove(float64(x), float64(y), uint8(modifiers), dragging != 0)
	}
}

//export tb_session_send_mouse_button
func tb_session_send_mouse_button(down C.int, button C.uint8_t, x C.double, y C.double, modifiers C.uint8_t) {
	if sess := getSession(); sess != nil {
		sess.SendMouseButton(down != 0, uint8(button), float64(x), float64(y), uint8(modifiers))
	}
}

//export tb_session_send_wheel
func tb_session_send_wheel(x C.double, y C.double, dx C.float, dy C.float, isPixel C.int, hasCoords C.int, modifiers C.uint8_t) {
	if sess := getSession(); sess != nil {
		sess.SendWheel(float64(x), float64(y), float32(dx), float32(dy), isPixel != 0, hasCoords != 0, uint8(modifiers))
	}
}

//export tb_session_send_key
func tb_session_send_key(down C.int, code *C.char, modifiers C.uint8_t, isRepeat C.int) {
	if sess := getSession(); sess != nil {
		sess.SendKey(down != 0, C.GoString(code), uint8(modifiers), isRepeat != 0)
	}
}

//export tb_session_send_text
func tb_session_send_text(text *C.char) {
	if sess := getSession(); sess != nil {
		sess.SendText(C.GoString(text))
	}
}

//export tb_session_send_magnify
func tb_session_send_magnify(phase *C.char, x C.double, y C.double, amount C.double) {
	if sess := getSession(); sess != nil {
		sess.SendMagnify(C.GoString(phase), float64(x), float64(y), float64(amount))
	}
}

func main() {}
