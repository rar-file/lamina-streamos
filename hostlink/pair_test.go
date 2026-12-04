package main

import (
	"strings"
	"testing"
)

// The same vector as the Lamina (C, lm_pair.c) and the CI's fake Lamina Host (Python) compute:
// SHA-256("lamina-pair-v1|" + 32 zeros + "|101011100|" + 64 zeros).
func TestCommitmentVector(t *testing.T) {
	got := commitment(strings.Repeat("0", 32), "101011100", strings.Repeat("0", 64))
	want := "7070c540a7785e4247ec92eb151e1833e18afd4cdd92ea8414778f4b4dda487d"
	if got != want {
		t.Fatalf("commitment = %s, want %s", got, want)
	}
}

func TestPatternRules(t *testing.T) {
	for p, ok := range map[string]bool{
		"101011100": true, "111000000": true, "111111000": true,
		"000000000": false, "111111111": false, "110000000": false, "111111100": false,
		"10101110": false, "10101110x": false,
	} {
		if patternOK(p) != ok {
			t.Errorf("patternOK(%q) = %v", p, !ok)
		}
	}
	n := 0
	for v := 0; v < 512; v++ {
		b := []byte("000000000")
		for i := 0; i < 9; i++ {
			if v>>(8-i)&1 == 1 {
				b[i] = '1'
			}
		}
		if patternOK(string(b)) {
			n++
		}
	}
	if n != 420 {
		t.Fatalf("%d patterns allowed, want 420", n)
	}
}

func TestRequestValidation(t *testing.T) {
	good := pairRequest{Name: "Lamina", Fingerprint: strings.Repeat("a", 64), Nonce: strings.Repeat("b", 32),
		Commitment: strings.Repeat("c", 64), Pin: "1234"}
	if !good.valid() {
		t.Fatal("a good request was refused")
	}
	for _, f := range []func(r *pairRequest){
		func(r *pairRequest) { r.Pin = "12345" },
		func(r *pairRequest) { r.Pin = "12a4" },
		func(r *pairRequest) { r.Nonce = "zz" },
		func(r *pairRequest) { r.Fingerprint = strings.Repeat("A", 64) },
		func(r *pairRequest) { r.Commitment = "" },
		func(r *pairRequest) { r.Name = "<script>" },
	} {
		r := good
		f(&r)
		if r.valid() {
			t.Errorf("a bad request was accepted: %+v", r)
		}
	}
}
