package main

import (
	"context"
	"fmt"
	"os/exec"
	"strings"
	"time"
)

// runLockCmd: lock by running a command (split on spaces, no shell), at most 10 s
func runLockCmd(cmd string) func(string) error {
	args := strings.Fields(cmd)
	return func(string) error {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if out, err := exec.CommandContext(ctx, args[0], args[1:]...).CombinedOutput(); err != nil {
			return fmt.Errorf("%s: %v %s", args[0], err, strings.TrimSpace(string(out)))
		}
		return nil
	}
}
