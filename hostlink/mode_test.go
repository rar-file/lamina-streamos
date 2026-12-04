package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestVddModeAdd(t *testing.T) {
	p := filepath.Join(t.TempDir(), "vdd_settings.xml")
	base := "<vdd_settings>\r\n    <resolutions>\r\n        <resolution>\r\n            <width>1920</width>\r\n" +
		"            <height>1080</height>\r\n            <refresh_rate>60</refresh_rate>\r\n        </resolution>\r\n    </resolutions>\r\n</vdd_settings>\r\n"
	if err := os.WriteFile(p, []byte(base), 0o644); err != nil {
		t.Fatal(err)
	}
	for i, m := range []modeRequest{{1366, 768, 60}, {2560, 1600, 120}, {2880, 1800, 60}, {1280, 800, 75}, {3024, 1964, 120}} {
		if err := addVddMode(p, m); err != nil {
			t.Fatal(i, err)
		}
	}
	b, _ := os.ReadFile(p)
	s := string(b)
	if n := strings.Count(s, "lamina: asked by a Lamina"); n != 4 {
		t.Fatalf("%d asked modes kept, want the newest 4:\n%s", n, s)
	}
	if strings.Contains(s, "<width>1366</width>") {
		t.Fatalf("the oldest asked mode was kept:\n%s", s)
	}
	first := strings.Index(s, "<width>")
	if !strings.HasPrefix(s[first:], "<width>3024</width>") {
		t.Fatalf("the newest asked mode is not first:\n%s", s)
	}
	if !strings.Contains(s, "<width>1920</width>") {
		t.Fatal("the shipped mode was lost")
	}
	if (modeRequest{2560, 1600, 60}).valid() != true || (modeRequest{100, 100, 60}).valid() || (modeRequest{1920, 1080, 500}).valid() {
		t.Fatal("mode limits")
	}
}

func TestVddSettingsHave(t *testing.T) {
	x := "<global><g_refresh_rate>60</g_refresh_rate><g_refresh_rate>120</g_refresh_rate></global><resolutions>" +
		"<resolution><width>1920</width><height>1200</height><refresh_rate>60</refresh_rate></resolution>" +
		"<resolution><width>1366</width><height>768</height><refresh_rate>75</refresh_rate></resolution></resolutions>"
	for _, c := range []struct {
		m    modeRequest
		want bool
	}{{modeRequest{1920, 1200, 60}, true}, {modeRequest{1920, 1200, 120}, true}, {modeRequest{1920, 1200, 75}, false},
		{modeRequest{1366, 768, 75}, true}, {modeRequest{1366, 768, 120}, true}, {modeRequest{2560, 1600, 60}, false}} {
		if got := vddSettingsHave(x, c.m); got != c.want {
			t.Errorf("%v: %v, want %v", c.m, got, c.want)
		}
	}
}

func TestLastCapture(t *testing.T) {
	log := "[x]: Info: Desktop resolution [1280x800]\n[x]: Info: Display refresh rate [60Hz]\n" +
		"[x]: Info: Desktop resolution [2560x1600]\n[x]: Info: Desktop format [B8G8R8A8]\n[x]: Info: Display refresh rate [75Hz]\n"
	w, h, hz, ok := lastCapture(log)
	if !ok || w != 2560 || h != 1600 || hz != 75 {
		t.Fatalf("got %dx%d@%d %v", w, h, hz, ok)
	}
	if _, _, _, ok := lastCapture("nothing here"); ok {
		t.Fatal("found a capture in nothing")
	}
}
