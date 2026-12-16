package bridge

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestNodeStatusJSONNeverNullSlices(t *testing.T) {
	node := NewNode(NodeCallbacks{})
	raw, err := json.Marshal(node.Status())
	if err != nil {
		t.Fatalf("marshal status: %v", err)
	}
	if strings.Contains(string(raw), `"tailscaleIPs":null`) {
		t.Fatalf("expected non-null tailscaleIPs array, got %s", string(raw))
	}
}
