package proto

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestSessionsEventAlwaysHasSessions(t *testing.T) {
	b, err := json.Marshal(Event{V: 1, Type: "sessions", Time: "t"})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), `"sessions":[]`) {
		t.Fatalf("empty sessions event lost the field: %s", b)
	}
	b, _ = json.Marshal(Event{V: 1, Type: "ping", Time: "t"})
	if strings.Contains(string(b), `"sessions"`) {
		t.Fatalf("ping event must not carry sessions: %s", b)
	}
}
