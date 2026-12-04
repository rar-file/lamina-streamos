// hostupdate.go: Lamina Host updates itself (the PC side; Windows: hostupdate_windows.go).
//
// A signed "host" channel on the same update feed as the Laminas' layers: manifest.json + its
// ed25519 signature (manifest.json.sig, PureEdDSA over the file's bytes) + the package (a zip of
// the Lamina Host tree, the same files the installer copies). The public key is compiled in
// (host-update.pub.pem); its private half is kept offline (separate from the layer key).
// Nothing unsigned is ever run or installed.
package main

import (
	"crypto/ed25519"
	"crypto/x509"
	_ "embed"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

//go:embed host-update.pub.pem
var hostUpdatePubPEM []byte

type hostManifest struct {
	Format       int    `json:"format"`
	Channel      string `json:"channel"`
	Version      string `json:"version"`
	File         string `json:"file"`
	Size         int64  `json:"size"`
	Sha256       string `json:"sha256"`
	MinInstaller string `json:"min_installer"`
	Built        string `json:"built"`
}

var (
	hostVersionRe = regexp.MustCompile(`^[0-9]+(\.[0-9]+){1,3}$`)
	hostFileRe    = regexp.MustCompile(`^[A-Za-z0-9._-]{1,80}\.zip$`)
	hostShaRe     = regexp.MustCompile(`^[0-9a-f]{64}$`)
	hostChanRe    = regexp.MustCompile(`^[a-z0-9-]{1,32}$`)
)

func hostUpdatePub() (ed25519.PublicKey, error) {
	b, _ := pem.Decode(hostUpdatePubPEM)
	if b == nil {
		return nil, errors.New("no public key")
	}
	k, err := x509.ParsePKIXPublicKey(b.Bytes)
	if err != nil {
		return nil, err
	}
	pk, ok := k.(ed25519.PublicKey)
	if !ok {
		return nil, errors.New("not an ed25519 key")
	}
	return pk, nil
}

// verifyHostManifest: the signature first, then every field's shape
func verifyHostManifest(pub ed25519.PublicKey, body, sig []byte, channel string) (*hostManifest, error) {
	if len(sig) != ed25519.SignatureSize || !ed25519.Verify(pub, body, sig) {
		return nil, errors.New("manifest signature bad")
	}
	var m hostManifest
	if err := json.Unmarshal(body, &m); err != nil {
		return nil, fmt.Errorf("manifest unreadable: %v", err)
	}
	switch {
	case !hostChanRe.MatchString(m.Channel) || m.Channel != channel:
		return nil, fmt.Errorf("manifest is for channel %q, not %q", m.Channel, channel)
	case !hostVersionRe.MatchString(m.Version):
		return nil, errors.New("bad version")
	case !hostFileRe.MatchString(m.File):
		return nil, errors.New("bad file name")
	case !hostShaRe.MatchString(m.Sha256):
		return nil, errors.New("bad sha256")
	case m.Size <= 0 || m.Size > 1<<30:
		return nil, errors.New("bad size")
	case m.MinInstaller != "" && !hostVersionRe.MatchString(m.MinInstaller):
		return nil, errors.New("bad min_installer")
	}
	return &m, nil
}

// versionNewer: is a > b (dotted numbers)?
func versionNewer(a, b string) bool {
	pa, pb := strings.Split(a, "."), strings.Split(b, ".")
	for i := 0; i < len(pa) || i < len(pb); i++ {
		var x, y int
		if i < len(pa) {
			x, _ = strconv.Atoi(pa[i])
		}
		if i < len(pb) {
			y, _ = strconv.Atoi(pb[i])
		}
		if x != y {
			return x > y
		}
	}
	return false
}
