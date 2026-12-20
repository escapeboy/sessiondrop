//go:build sessiondrope2e

package watch

import (
	"github.com/escapeboy/sessiondrop/helper/internal/proto"
	"github.com/escapeboy/sessiondrop/helper/internal/store"
)

// Test-only build (-tags sessiondrope2e): see store/fake_e2e.go.
func init() {
	discover = func() ([]proto.Session, error) { return store.FakeSessions(), nil }
}
