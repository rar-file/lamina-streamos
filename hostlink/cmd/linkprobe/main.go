// linkprobe: join Lamina Link briefly (ephemeral key), fetch the PC's Sunshine /serverinfo
// through the host node, ping it, and leave. A quick end-to-end check of lamina-hostlink.
//
//	linkprobe -authkey-file secrets.txt -key-name LAMINA_LINK_CI_KEY -host 100.64.0.1
package main

import (
	"bufio"
	"context"
	"flag"
	"fmt"
	"io"
	"log"
	"net/netip"
	"os"
	"strings"
	"time"

	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

func main() {
	keyFile := flag.String("authkey-file", "D:/lamina_tools/streamos/secrets.txt", "file with NAME=key lines")
	keyName := flag.String("key-name", "LAMINA_LINK_CI_KEY", "which key to use (an ephemeral one)")
	host := flag.String("host", "100.64.0.1", "the PC's Lamina Link address")
	dir := flag.String("dir", os.TempDir()+"/linkprobe", "state dir (thrown away)")
	get := flag.String("get", "", "instead: fetch this http:// URL through the link (e.g. the update feed) and print its size")
	flag.Parse()
	os.Setenv("TS_CONTROL_WEBSOCKET", "1")
	os.RemoveAll(*dir)
	s := &tsnet.Server{Dir: *dir, Hostname: "lamina-probe", ControlURL: "https://lamina-link.rar.md",
		AuthKey: readKey(*keyFile, *keyName), Ephemeral: true, Logf: func(string, ...any) {}}
	defer func() { s.Close(); os.RemoveAll(*dir) }()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	st, err := s.Up(ctx)
	if err != nil {
		log.Fatalf("join: %v", err)
	}
	fmt.Println("probe joined as", st.TailscaleIPs)
	c := s.HTTPClient()
	c.Timeout = 15 * time.Second
	if *get != "" {
		t0 := time.Now()
		r, err := c.Get(*get)
		if err != nil {
			log.Fatalf("get: %v", err)
		}
		b, _ := io.ReadAll(r.Body)
		r.Body.Close()
		fmt.Printf("GET %s: HTTP %d, %d bytes, %d ms\n", *get, r.StatusCode, len(b), time.Since(t0).Milliseconds())
		if len(b) < 2048 {
			fmt.Println(string(b))
		}
		return
	}
	t0 := time.Now()
	r, err := c.Get("http://" + *host + ":47989/serverinfo")
	if err != nil {
		log.Fatalf("serverinfo through the link: %v", err)
	}
	b, _ := io.ReadAll(r.Body)
	r.Body.Close()
	name := between(string(b), "<hostname>", "</hostname>")
	state := between(string(b), "<state>", "</state>")
	fmt.Printf("Sunshine via Lamina Link: HTTP %d, hostname %q, state %s, %d ms\n", r.StatusCode, name, state, time.Since(t0).Milliseconds())
	lc, _ := s.LocalClient()
	for i := 0; i < 5; i++ {
		pr, err := lc.Ping(ctx, netip.MustParseAddr(*host), tailcfg.PingDisco)
		if err == nil && pr.Err == "" {
			via := pr.Endpoint
			if via == "" {
				via = "DERP " + pr.DERPRegionCode
			}
			fmt.Printf("ping %.1f ms via %s\n", pr.LatencySeconds*1000, via)
		}
		time.Sleep(500 * time.Millisecond)
	}
}

func between(s, a, b string) string {
	i := strings.Index(s, a)
	j := strings.Index(s, b)
	if i < 0 || j < i {
		return ""
	}
	return s[i+len(a) : j]
}

func readKey(path, name string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		if k, v, ok := strings.Cut(strings.TrimSpace(sc.Text()), "="); ok && k == name {
			return v
		}
	}
	return ""
}
