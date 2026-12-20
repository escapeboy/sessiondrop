//go:build sessiondrope2e

package store

import (
	"encoding/json"
	"os"

	"github.com/escapeboy/sessiondrop/helper/internal/cc"
	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

// Test-only build (-tags sessiondrope2e): sessions come from the JSON file $SESSIONDROP_FAKE_SESSIONS
// ([{"key","name","cwd"}]) and the caller is $SESSIONDROP_FAKE_IDENTIFY. Never part of a release build.

func init() {
	lookup = func(key string) (*cc.Target, error) {
		for _, s := range FakeSessions() {
			if s.Key == key {
				return &cc.Target{Session: s}, nil
			}
		}
		return nil, cc.ErrNoSession
	}
	identify = func() (*proto.Session, error) {
		k := os.Getenv("SESSIONDROP_FAKE_IDENTIFY")
		for _, s := range FakeSessions() {
			if s.Key == k {
				return &s, nil
			}
		}
		return nil, cc.ErrNoSession
	}
}

func FakeSessions() []proto.Session {
	b, err := os.ReadFile(os.Getenv("SESSIONDROP_FAKE_SESSIONS"))
	if err != nil {
		return nil
	}
	var out []proto.Session
	_ = json.Unmarshal(b, &out)
	return out
}
