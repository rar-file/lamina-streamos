package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"testing"
)

func TestHostUpdateManifest(t *testing.T) {
	if _, err := hostUpdatePub(); err != nil {
		t.Fatalf("compiled-in public key: %v", err)
	}
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	body := []byte(`{"format":1,"channel":"host-stable","version":"0.2.1","file":"lamina-host-0.2.1.zip","size":1234,` +
		`"sha256":"` + "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" + `","min_installer":"0.2.0"}`)
	sig := ed25519.Sign(priv, body)
	m, err := verifyHostManifest(pub, body, sig, "host-stable")
	if err != nil || m.Version != "0.2.1" || m.Size != 1234 {
		t.Fatalf("good manifest refused: %v %+v", err, m)
	}
	bad := append([]byte{}, body...)
	bad[len(bad)-3] = '9'
	if _, err := verifyHostManifest(pub, bad, sig, "host-stable"); err == nil {
		t.Fatal("a changed manifest was accepted")
	}
	if _, err := verifyHostManifest(pub, body, sig, "host-beta"); err == nil {
		t.Fatal("another channel's manifest was accepted")
	}
	for _, c := range []struct {
		a, b string
		n    bool
	}{{"0.2.1", "0.2.0", true}, {"0.2.0", "0.2.0", false}, {"0.10.0", "0.9.9", true}, {"0.2", "0.2.1", false}, {"1.0", "0.9.9.9", true}} {
		if versionNewer(c.a, c.b) != c.n {
			t.Errorf("versionNewer(%s, %s) != %v", c.a, c.b, c.n)
		}
	}
}
