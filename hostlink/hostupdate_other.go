//go:build !windows

package main

import (
	"net/http"
	"time"
)

// Lamina Host's self-update is for the Windows service; a Linux PC (the cloud PC) is updated with
// its image
type hostUpdater struct {
	feed    func() (string, *http.Client)
	channel string
	install string
	data    string
	every   time.Duration
	idle    func() bool
}

func (u *hostUpdater) run()            {}
func hostGuard(args []string)          {}
func (u *hostUpdater) current() string { return "" }
