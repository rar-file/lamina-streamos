//go:build windows

package main

import "testing"

// the lock functions exist on this Windows (never called here: that would lock the PC)
func TestLockProcsResolve(t *testing.T) {
	for _, p := range []interface{ Find() error }{pLockWorkStation, pWTSDisconnectSession, pWTSGetActiveConsoleSessionId} {
		if err := p.Find(); err != nil {
			t.Fatal(err)
		}
	}
}
