// update-feed: Lamina's update feed, as its own node ("update-feed") on Lamina Link.
//
// It serves one folder of files (channel/manifest.json, manifest.json.sig, layer-<v>.tar.xz,
// optionally link.key) over plain HTTP, but ONLY on its Lamina Link address: only enrolled
// laptops can reach it, and WireGuard already encrypts the way there. What a laptop installs is
// decided by the ed25519 signature on manifest.json (checked on the laptop), not by this server.
//
// No directory listings, no dot-files, GET/HEAD only. Every request is logged with the asking
// node's name and the version it says it runs (X-Lamina-Version).
//
// One exception (v0.7.6): POST /diag, a Lamina's diagnostics for this boot (see diag.go), kept
// under -diag (default <state>/diag), named by the node Lamina Link says it is.
//
//	update-feed -dir /opt/lamina-feed/www -state /var/lib/lamina-feed -control http://127.0.0.1:8085
//
// The first start needs a pre-auth key in TS_AUTHKEY (single use is enough; the node then stays
// enrolled, and Lamina Link nodes don't expire).
package main

import (
	"context"
	"flag"
	"log"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"strings"
	"time"

	"tailscale.com/tsnet"
)

func main() {
	dir := flag.String("dir", "/opt/lamina-feed/www", "folder to serve (read-only)")
	state := flag.String("state", "/var/lib/lamina-feed", "tsnet state folder (the node's identity)")
	name := flag.String("hostname", "update-feed", "node name on Lamina Link")
	control := flag.String("control", "https://lamina-link.rar.md", "Lamina Link control server")
	diagDir := flag.String("diag", "", "where Laminas' diagnostics are kept (default <state>/diag; \"off\": not taken)")
	flag.Parse()
	if *diagDir == "" {
		*diagDir = filepath.Join(*state, "diag")
	}
	var diags *diagStore
	if *diagDir != "off" {
		diags = newDiagStore(*diagDir)
	}
	if strings.HasPrefix(*control, "https://lamina-link.") {
		os.Setenv("TS_CONTROL_WEBSOCKET", "1") // behind Cloudflare: control over a WebSocket
	}
	s := &tsnet.Server{
		Dir:        *state,
		Hostname:   *name,
		ControlURL: *control,
		AuthKey:    os.Getenv("TS_AUTHKEY"),
		Logf:       func(string, ...any) {},
		UserLogf:   log.Printf,
	}
	defer s.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	st, err := s.Up(ctx)
	cancel()
	if err != nil {
		log.Fatalf("join Lamina Link: %v", err)
	}
	log.Printf("on Lamina Link as %s %v, serving %s", *name, st.TailscaleIPs, *dir)
	lc, err := s.LocalClient()
	if err != nil {
		log.Fatal(err)
	}
	ln, err := s.Listen("tcp", ":80")
	if err != nil {
		log.Fatal(err)
	}
	root, err := filepath.Abs(*dir)
	if err != nil {
		log.Fatal(err)
	}
	h := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		who := r.RemoteAddr
		if wi, err := lc.WhoIs(r.Context(), r.RemoteAddr); err == nil && wi.Node != nil {
			who = wi.Node.ComputedName
		}
		ver := r.Header.Get("X-Lamina-Version")
		if len(ver) > 20 {
			ver = ver[:20]
		}
		clean := path.Clean("/" + r.URL.Path)
		if r.Method == http.MethodPost && clean == "/diag" && diags != nil {
			node := ""
			if wi, err := lc.WhoIs(r.Context(), r.RemoteAddr); err == nil && wi.Node != nil {
				node = strings.SplitN(wi.Node.ComputedName, ".", 2)[0]
			}
			boot := r.Header.Get("X-Lamina-Boot")
			code, msg := diags.put(node, boot, r.Body)
			b8 := boot
			if len(b8) > 8 {
				b8 = b8[:8]
			}
			log.Printf("%s (v%s) POST /diag boot %s -> %d %s", who, ver, b8, code, msg)
			if code >= 300 {
				http.Error(w, msg, code)
			} else {
				w.WriteHeader(code)
			}
			return
		}
		bad := r.Method != http.MethodGet && r.Method != http.MethodHead
		for _, part := range strings.Split(clean, "/") {
			if strings.HasPrefix(part, ".") {
				bad = true
			}
		}
		f := filepath.Join(root, filepath.FromSlash(clean))
		fi, err := os.Stat(f)
		if bad || err != nil || fi.IsDir() || !strings.HasPrefix(f, root+string(os.PathSeparator)) {
			log.Printf("%s (v%s) %s %s -> 404", who, ver, r.Method, clean)
			http.NotFound(w, r)
			return
		}
		log.Printf("%s (v%s) %s %s -> %d bytes", who, ver, r.Method, clean, fi.Size())
		w.Header().Set("Cache-Control", "no-store")
		http.ServeFile(w, r, f)
	})
	srv := &http.Server{Handler: h, ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 60 * time.Second}
	log.Fatal(srv.Serve(ln))
}
