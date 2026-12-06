// lamina-hostlink: the PC's side of Lamina Link.
//
// It joins Lamina Link (our own Headscale) as its own node, using tsnet: an embedded,
// userspace Tailscale node (no driver, no TUN, no admin, no inbound firewall rule; it only makes
// outbound connections). On that node it listens on Sunshine's ports and forwards each one to
// 127.0.0.1, so a Lamina anywhere (any Wi-Fi, 4G) reaches this PC's Sunshine through the tunnel.
// The PC's normal Tailscale client is not touched.
//
//	lamina-hostlink -dir D:/lamina_tools/streamos/link/state -authkey-file <file with LAMINA_LINK_HOST_KEY=...>
//
// Every 30 s it logs, for each Lamina peer: direct or relayed (DERP), and a disco ping time.
package main

import (
	"bufio"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

// Sunshine's ports (base 47989): HTTPS 47984, HTTP 47989, RTSP 48010 (TCP);
// video 47998, control 47999, audio 48000, mic 48002 (UDP). 48010/udp is harmless if unused.
var tcpPorts = []int{47984, 47989, 48010}
var udpPorts = []int{47998, 47999, 48000, 48002, 48010, 47910} // + 47910: the Lamina's mic and camera (lamina-calls -> lamina-cam.exe)

func main() {
	if len(os.Args) > 1 && os.Args[1] == "-lock-now" {
		lockNowChild() // lock on leave, started by the service in the user's session
		return
	}
	if len(os.Args) > 1 && os.Args[1] == "-fontsmooth" {
		fontSmoothChild(os.Args[2:]) // the user's font smoothing, started by the service in the user's session
		return
	}
	if len(os.Args) > 1 && os.Args[1] == "-dpi" {
		dpiChild(os.Args[2:]) // the virtual display's zoom, started by the service in the user's session
		return
	}
	if len(os.Args) > 1 && os.Args[1] == "-host-guard" {
		hostGuard(os.Args[2:]) // a host update's guard (the previous program), see hostupdate_windows.go
		return
	}
	if len(os.Args) > 1 && os.Args[1] == "-pair-window" {
		pairWindowChild(os.Args[2:]) // the pairing window, started by the service in the user's session
		return
	}
	host, _ := os.Hostname()
	dir := flag.String("dir", "D:/lamina_tools/streamos/link/state", "state directory (node key etc.)")
	name := flag.String("hostname", "lamina-host-"+strings.ToLower(host), "node name on Lamina Link")
	server := flag.String("login-server", "https://lamina-link.rar.md", "Lamina Link control server")
	keyFile := flag.String("authkey-file", "", "file holding LAMINA_LINK_HOST_KEY=<pre-auth key> (only needed to join the first time)")
	target := flag.String("target", "127.0.0.1", "where Sunshine listens")
	portOffset := flag.Int("port-offset", 0, "Sunshine's ports are the standard ones plus this (a second Sunshine with a different base port)")
	udpPort := flag.Int("link-port", 0, "the UDP port Lamina Link (WireGuard) uses on this machine; 0 = any. A fixed one can be forwarded by the router, so Laminas reach this PC directly instead of through a relay")
	alsoOffset := flag.Int("also-offset", 0, "also forward a second Sunshine on the standard ports plus this (e.g. 100: the PC's second screen for a Lamina's monitor)")
	logFile := flag.String("log", "", "log file (default: <dir>/../hostlink.log)")
	verbose := flag.String("verbose", "", "also write tsnet's own log to this file")
	stats := flag.String("stats", "100.73.177.8:47901", "where the stats receiver listens (Lamina's 5-second reports, tcp 47901); empty = off")
	sunCreds := flag.String("sunshine-creds", "", "file with SUNSHINE_USER= / SUNSHINE_PASS= lines: lets Lamina Host accept pairings (copy the pattern); empty = off")
	sunCA := flag.String("sunshine-ca", "", "Sunshine's config/credentials/cacert.pem, to pin its web API's TLS")
	lockOn := flag.Bool("lock-on-leave", true, "lock this PC when its Lamina's lid closes, or when a Lamina that was streaming is gone for -lock-after")
	lockAfter := flag.Duration("lock-after", 20*time.Second, "how long a streaming Lamina may be silent before this PC locks")
	modeCmd := flag.String("mode-cmd", "", "(not Windows) set this PC's screen to a Lamina's mode: this command is run with W H FPS added (exit 0 = done, 3 = not possible)")
	vddSettings := flag.String("vdd-settings", "", "(Windows) the virtual display's vdd_settings.xml, to add a Lamina's exact mode")
	zoomCmd := flag.String("zoom-cmd", "", "how this PC zooms its screen for a Lamina's panel: \"prog args\" + get|set N (default on Windows: the virtual display's own DPI scale; elsewhere -mode-cmd's program + \"zoom\")")
	portMap := flag.Bool("portmap", false, "let Lamina Link map a port on the router (UPnP/NAT-PMP/PCP; off since Lamina Host 0.2.4)")
	clearTypeKeep := flag.Bool("cleartype-keep", false, "(Windows) leave the user's ClearType on while a Lamina streams")
	zoomOff := flag.Bool("zoom-off", false, "never change this PC's zoom for a Lamina's panel")
	hostFeed := flag.String("host-update", "link", "Lamina Host's own updates: \"link\" (the update feed on Lamina Link), an http:// URL of a channel folder (tests), or \"off\"")
	hostChannel := flag.String("host-channel", "host-stable", "the channel of Lamina Host updates")
	hostEvery := flag.Duration("host-update-every", 4*time.Hour, "how often to look for a Lamina Host update")
	sunLog := flag.String("sunshine-log", "", "Sunshine's sunshine.log: tells a Lamina what this PC really captures (GET /v1/capture)")
	vddInstance := flag.String("vdd-instance", "", "(Windows) the virtual display's PnP instance id, restarted after a new mode")
	lockCmd := flag.String("lock-cmd", "", "lock with this command instead (no shell), e.g. \"loginctl lock-sessions\" on a Linux PC")
	tryWindow := flag.Bool("try-window", false, "show the pairing window once with the demo pattern 101011100 (top row: left and right; middle: centre and right; bottom: left), print the result, exit")
	flag.Parse()
	if *tryWindow {
		demo := commitment("00000000000000000000000000000000", "101011100", strings.Repeat("0", 64))
		tries := 0
		res := askPattern("lamina-demo", func(p string) (bool, int) {
			if commitment("00000000000000000000000000000000", p, strings.Repeat("0", 64)) == demo {
				return true, pairTries
			}
			tries++
			return false, pairTries - tries
		}, pairAskTime)
		fmt.Println("window result:", res)
		return
	}
	// As a Windows service (Lamina Host installed), the same work runs under the service manager.
	run := func() {
		// Lamina Link sits behind Cloudflare, which only passes WebSocket upgrades: speak the
		// control protocol over a WebSocket (our patched tailscale.com, see link/patches).
		if os.Getenv("TS_CONTROL_WEBSOCKET") == "" {
			os.Setenv("TS_CONTROL_WEBSOCKET", "1")
		}
		// Never upload logs to Tailscale Inc: built without the log uploader (build_link.sh
		// checks that), and switched off here as well, in case a build ever has one.
		os.Setenv("TS_NO_LOGS_NO_SUPPORT", "true")
		// Lamina Host 0.2.4: no router port mapping (UPnP/NAT-PMP/PCP) for this PC. With it, the PC
		// had two direct addresses (the mapped port and the NAT's own), and the Lamina's path flipped
		// between them every few minutes, each flip a short stall (ThinkPad X13, 6 Dec: 516, 707,
		// 807, 847 s). Direct paths still come from NAT traversal. -portmap: back on.
		if !*portMap && os.Getenv("TS_DISABLE_PORTMAPPER") == "" {
			os.Setenv("TS_DISABLE_PORTMAPPER", "1")
		}

		if err := os.MkdirAll(*dir, 0o700); err != nil {
			log.Fatal(err)
		}
		lf := *logFile
		if lf == "" {
			lf = filepath.Join(filepath.Dir(*dir), "hostlink.log")
		}
		f, err := os.OpenFile(lf, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
		if err == nil {
			log.SetOutput(io.MultiWriter(f, os.Stderr)) // the file first: a service has no stderr, and MultiWriter stops at the first error
		}
		log.SetFlags(log.LstdFlags)

		s := &tsnet.Server{
			Dir:        *dir,
			Hostname:   *name,
			ControlURL: *server,
			AuthKey:    readKey(*keyFile),
			Port:       uint16(*udpPort),
			Logf:       func(string, ...any) {}, // tsnet's own chatter stays out of our log (see -verbose)
			UserLogf:   log.Printf,
		}
		defer s.Close()
		if *verbose != "" {
			if vf, err := os.OpenFile(*verbose, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600); err == nil {
				vl := log.New(vf, "", log.LstdFlags)
				s.Logf = vl.Printf
			}
		}

		ctx := context.Background()
		st, err := s.Up(ctx)
		if err != nil {
			log.Fatalf("could not join Lamina Link: %v", err)
		}
		var ip4 netip.Addr
		for _, a := range st.TailscaleIPs {
			if a.Is4() {
				ip4 = a
			}
		}
		log.Printf("on Lamina Link as %s (%s)", *name, ip4)

		lc, err := s.LocalClient()
		if err != nil {
			log.Fatal(err)
		}
		// lock on leave: this PC locks when its Lamina's lid closes or the Lamina vanishes
		pres := newPresence(*lockOn, *lockAfter, lockScreen(*lockCmd))
		pres.nameOf = func(ip string) string {
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			if who, err := lc.WhoIs(ctx, ip); err == nil && who.Node != nil {
				return who.Node.Hostinfo.Hostname()
			}
			return ""
		}
		// the zoom follows the Lamina's panel while it streams (zoom.go)
		var zoom *zoomer
		if !*zoomOff {
			if run := zoomRunner(*zoomCmd, *modeCmd); run != nil {
				zoom = newZoomer(run)
			}
		}
		// ClearType off while a Lamina streams (fontsmooth.go; Windows); -cleartype-keep: never
		var font *fontSmoother
		if !*clearTypeKeep {
			font = newFontSmoother(fontSmoothRunner(), filepath.Join(*dir, "cleartype-saved"))
		}
		pres.onStart = func(ip string) { zoom.started(ip); font.started(ip) }
		pres.onGone = func(ip string) { zoom.gone(ip); font.gone(ip) }
		go pres.run()
		go watchPeers(lc)
		// the logs readable without an administrator (publiclogs.go; the service only)
		if inService {
			go publicLogs(filepath.Join(filepath.Dir(filepath.Dir(*dir)), "logs-public"),
				map[string]string{"sunshine.log": *sunLog, "hostlink.log": lf})
		}
		// Lamina Host updates itself (the Windows service only; signed; only while no Lamina streams)
		if *hostFeed != "off" && inService {
			exe, _ := os.Executable()
			install := filepath.Dir(filepath.Dir(exe)) // ...\Lamina Host\link\lamina-hostlink.exe
			data := filepath.Dir(filepath.Dir(*dir))   // ...\Lamina Host (ProgramData)\link\state
			if _, err := os.Stat(filepath.Join(install, "VERSION")); err == nil {
				hc := s.HTTPClient()
				u := &hostUpdater{channel: *hostChannel, install: install, data: data, every: *hostEvery, idle: func() bool { return !pres.anyStreaming() }}
				u.feed = func() (string, *http.Client) {
					if strings.HasPrefix(*hostFeed, "http://") || strings.HasPrefix(*hostFeed, "https://") {
						return strings.TrimRight(*hostFeed, "/"), http.DefaultClient
					}
					ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
					defer cancel()
					st, err := lc.Status(ctx)
					if err != nil {
						return "", nil
					}
					for _, p := range st.Peer {
						if p.HostName == "update-feed" && p.Online && len(p.TailscaleIPs) > 0 {
							for _, a := range p.TailscaleIPs {
								if a.Is4() {
									return "http://" + a.String() + "/" + *hostChannel, hc
								}
							}
						}
					}
					return "", nil
				}
				go u.run()
				log.Printf("host update: v%s, channel %s, looking every %s", u.current(), *hostChannel, *hostEvery)
			}
		}
		log.Printf("lock: %s", pres.mode())

		// With a port offset (a second Sunshine), listen on the standard ports (the first request
		// always goes to 47989) AND on that Sunshine's own ports, which it hands out itself (HTTPS
		// in serverinfo, RTSP in the launch reply, the stream ports in the RTSP replies).
		type fwd struct{ listen, to int } // listen on port+listen, forward to port+to
		offsets := []fwd{{0, *portOffset}}
		if *portOffset != 0 {
			offsets = append(offsets, fwd{*portOffset, *portOffset})
		}
		if *alsoOffset != 0 { // the second screen's Sunshine (docs/second-screen.md)
			offsets = append(offsets, fwd{*alsoOffset, *alsoOffset})
		}
		for _, o := range offsets {
			off := o.listen
			for _, p := range tcpPorts {
				ln, err := s.Listen("tcp", fmt.Sprintf(":%d", p+off))
				if err != nil {
					log.Fatalf("tcp %d: %v", p+off, err)
				}
				go serveTCP(ln, net.JoinHostPort(*target, fmt.Sprint(p+o.to)), idleFor(p))
			}
			for _, p := range udpPorts {
				pc, err := s.ListenPacket("udp", net.JoinHostPort(ip4.String(), fmt.Sprint(p+off)))
				if err != nil {
					log.Fatalf("udp %d: %v", p+off, err)
				}
				go serveUDP(pc, &net.UDPAddr{IP: net.ParseIP(*target), Port: p + o.to}, pres.packet)
			}
		}
		if *stats != "" {
			ln, err := s.Listen("tcp", ":47901")
			if err != nil {
				log.Fatalf("tcp 47901: %v", err)
			}
			go serveTCP(ln, *stats, idleFor(47901))
		}
		log.Printf("forwarding tcp %v and udp %v to %s; stats reports (tcp 47901) to %s", tcpPorts, udpPorts, *target, *stats)

		// Lamina Host on tcp 47903 (Lamina Link only): /v1/lock (lid closed), /v1/pair (copy the pattern)
		mux := http.NewServeMux()
		mux.Handle("/v1/lock", &lockHandler{pres: pres, caller: func(ctx context.Context, remote string) (string, bool) {
			return laminaCaller(ctx, lc, remote)
		}})
		isLamina := func(ctx context.Context, remote string) (string, bool) { return laminaCaller(ctx, lc, remote) }
		mux.Handle("/v1/line/", &lineHandler{caller: isLamina})                                // line check: throughput
		mh := newModeHandler(isLamina, *modeCmd, *vddSettings, *vddInstance)
		mh.zoom = zoom
		mux.Handle("/v1/mode", mh) // the Lamina's exact screen mode (and the zoom for its panel)
		mux.Handle("/v1/stats", &statsHandler{caller: isLamina}) // this PC's numbers for the lag meter's system page
		mux.Handle("/v1/capture", &captureHandler{caller: isLamina, log: *sunLog})             // what this PC really captures
		if epc, err := s.ListenPacket("udp", net.JoinHostPort(ip4.String(), fmt.Sprint(linePort))); err != nil {
			log.Printf("line check: udp %d: %v", linePort, err)
		} else { // line check: round trips
			go serveEcho(epc, func(ip string) bool {
				ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
				defer cancel()
				_, ok := isLamina(ctx, ip)
				return ok
			})
		}
		if *sunCreds != "" {
			sun, err := newSunshine(*sunCreds, *sunCA)
			if err != nil {
				log.Printf("pairing off: %v", err)
			} else {
				mux.Handle("/v1/pair", &pairer{lc: lc, sun: sun})
				log.Printf("pairing: Lamina Host answers on tcp %d (Lamina Link only; copy the pattern)", pairPort)
			}
		}
		hln, err := s.Listen("tcp", fmt.Sprintf(":%d", pairPort))
		if err != nil {
			log.Fatalf("tcp %d: %v", pairPort, err)
		}
		go http.Serve(hln, mux)
		for {
			report(ctx, lc)
			time.Sleep(30 * time.Second)
		}
	}
	if !runAsService(run) {
		run()
	}
}

func readKey(path string) string {
	if path == "" {
		return os.Getenv("LAMINA_LINK_HOST_KEY")
	}
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		if k, v, ok := strings.Cut(strings.TrimSpace(sc.Text()), "="); ok && k == "LAMINA_LINK_HOST_KEY" {
			return v
		}
	}
	return ""
}

func serveTCP(ln net.Listener, to string, idle time.Duration) {
	for {
		c, err := ln.Accept()
		if err != nil {
			log.Printf("accept: %v", err)
			time.Sleep(time.Second)
			continue
		}
		go func() {
			defer c.Close()
			d, err := net.DialTimeout("tcp", to, 5*time.Second)
			if err != nil {
				log.Printf("tcp %s: %v", to, err)
				return
			}
			defer d.Close()
			ip := remoteIP(c) // closed at once if this Lamina leaves Lamina Link (conntrack.go)
			tracked.add(ip, c, d)
			defer tracked.remove(ip, c, d)
			done := make(chan error, 2)
			go func() { err := pipe(d, c, idle); closeWrite(d); done <- err }()
			go func() { err := pipe(c, d, idle); closeWrite(c); done <- err }()
			if err := <-done; err != nil && !errors.Is(err, io.EOF) {
				c.Close() // a stuck or idle side: end both, so nobody waits on it for ever
				d.Close()
			}
			<-done
		}()
	}
}

// idleFor: how long a relayed connection may carry no data. 6 min in general (a pairing request on
// the HTTP port waits up to 5 min for its PIN); 30 s on Sunshine's HTTPS port, whose requests are
// all short. Sunshine's HTTPS server has been seen waiting on one silent client connection (CI and
// the cloud PC, 4 Dec 2026: 2 to 6 minutes in which no Lamina could connect, pair or resume); the
// stall ended exactly when that connection was closed.
func idleFor(basePort int) time.Duration {
	if basePort == 47984 {
		return 30 * time.Second
	}
	return 6 * time.Minute
}

// pipe copies src to dst. A write that cannot finish within 15 s (the Lamina vanished, so nothing
// drains the connection) or idle without any data ends the connection. Without this, the
// Sunshine thread writing a reply to a vanished Lamina blocks for ever: seen overnight 4 Dec, when
// Sunshine's HTTPS server stopped answering everyone until it was restarted.
func pipe(dst, src net.Conn, idle time.Duration) error {
	buf := make([]byte, 32<<10)
	for {
		src.SetReadDeadline(time.Now().Add(idle))
		n, err := src.Read(buf)
		if n > 0 {
			dst.SetWriteDeadline(time.Now().Add(15 * time.Second))
			if _, werr := dst.Write(buf[:n]); werr != nil {
				return werr
			}
		}
		if err != nil {
			return err
		}
	}
}

func closeWrite(c net.Conn) {
	if cw, ok := c.(interface{ CloseWrite() error }); ok {
		cw.CloseWrite()
	}
}

// One local UDP socket per remote (Lamina) address, so Sunshine sees a stable peer per client
// and its replies find their way back.
func serveUDP(pc net.PacketConn, to *net.UDPAddr, seen func(ip string)) {
	type sess struct {
		local          *net.UDPConn
		last           time.Time
		lastSeen       time.Time     // last time the presence tracker heard of it
		pkts, bytes    atomic.Uint64 // PC -> Lamina, since the last report
		werr           atomic.Uint64 // sends into Lamina Link that failed
		peakPkts, peak atomic.Uint64 // the busiest 100 ms in the report window
		winPkts        atomic.Uint64
	}
	var mu sync.Mutex
	sessions := map[string]*sess{}
	go func() {
		for range time.Tick(30 * time.Second) {
			mu.Lock()
			for k, s := range sessions {
				if time.Since(s.last) > 2*time.Minute {
					s.local.Close()
					delete(sessions, k)
				}
			}
			mu.Unlock()
		}
	}()
	// What the PC sends to each Lamina, every 10 s while it sends (numbers only): shows whether
	// Sunshine keeps to the bitrate asked for and how bursty it is.
	go func() {
		peakTick := time.NewTicker(100 * time.Millisecond)
		report := time.NewTicker(10 * time.Second)
		for {
			select {
			case <-peakTick.C:
				mu.Lock()
				for _, s := range sessions {
					if n := s.winPkts.Swap(0); n > s.peakPkts.Load() {
						s.peakPkts.Store(n)
					}
				}
				mu.Unlock()
			case <-report.C:
				mu.Lock()
				for k, s := range sessions {
					p, b, e, pk := s.pkts.Swap(0), s.bytes.Swap(0), s.werr.Swap(0), s.peakPkts.Swap(0)
					if p > 0 {
						log.Printf("udp :%d -> %s: %d pkt/s, %.2f Mbit/s, busiest 100 ms %d pkts (%.1f Mbit/s), send errors %d",
							to.Port, k, p/10, float64(b)*8/10/1e6, pk, float64(pk)*1100*8/0.1/1e6, e)
					}
				}
				mu.Unlock()
			}
		}
	}()
	buf := make([]byte, 65535)
	for {
		n, raddr, err := pc.ReadFrom(buf)
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		key := raddr.String()
		mu.Lock()
		s := sessions[key]
		if s == nil {
			local, err := net.DialUDP("udp", nil, to)
			if err != nil {
				mu.Unlock()
				continue
			}
			// Big socket buffers: Sunshine sends each video frame as one burst (a key frame can
			// be 100+ packets at once), more than a default-sized socket buffer holds.
			local.SetReadBuffer(8 << 20)
			local.SetWriteBuffer(8 << 20)
			s = &sess{local: local}
			sessions[key] = s
			go func(s *sess, raddr net.Addr) {
				b := make([]byte, 65535)
				for {
					m, err := s.local.Read(b)
					if err != nil {
						return
					}
					s.pkts.Add(1)
					s.winPkts.Add(1)
					s.bytes.Add(uint64(m))
					if _, err := pc.WriteTo(b[:m], raddr); err != nil {
						s.werr.Add(1)
					}
				}
			}(s, raddr)
		}
		s.last = time.Now()
		tell := s.last.Sub(s.lastSeen) > 500*time.Millisecond
		if tell {
			s.lastSeen = s.last
		}
		mu.Unlock()
		if tell && seen != nil { // a Lamina is streaming (lock on leave)
			if ua, ok := raddr.(*net.UDPAddr); ok {
				seen(ua.IP.String())
			}
		}
		s.local.Write(buf[:n])
	}
}

// Who is connected, and how: direct (peer address) or relayed (DERP region), plus a disco ping.
func report(ctx context.Context, lc *local.Client) {
	st, err := lc.Status(ctx)
	if err != nil {
		log.Printf("status: %v", err)
		return
	}
	for _, p := range st.Peer {
		if !p.Online || len(p.TailscaleIPs) == 0 {
			continue
		}
		path := "relayed via DERP " + p.Relay
		if p.CurAddr != "" {
			path = "direct " + p.CurAddr
		}
		pctx, cancel := context.WithTimeout(ctx, 3*time.Second)
		pr, err := lc.Ping(pctx, p.TailscaleIPs[0], tailcfg.PingDisco)
		cancel()
		ping := "no answer"
		if err == nil && pr.Err == "" {
			via := pr.Endpoint
			if via == "" {
				via = "DERP " + pr.DERPRegionCode
			}
			ping = fmt.Sprintf("%.1f ms via %s", pr.LatencySeconds*1000, via)
		}
		log.Printf("peer %s %s: %s, ping %s", p.HostName, p.TailscaleIPs[0], path, ping)
	}
}
