# Lamina StreamOS v0.6

A tiny Debian 13 that boots straight into a full-screen stream of ONE PC (the PC runs Sunshine)
and is nothing else: no desktop, no menus, no shell, no way out.

On screen, ever: graphite `#2c2d30`, the pixel word "lamina", one grey status line
(`Connecting to your PC...`, `Reconnecting...`), the pairing pattern and the Wi-Fi screen (both
below), or the PC's desktop. The Wi-Fi screen (option A of `design/wifi_options.png`, 3 Dec 2026)
and pairing by copying a pattern (option A of `design/pairing_options.png`, 4 Dec 2026) have
approved designs; everything else stays deliberately plain.

## What runs

- **lamina-stream** (`engine/`): Moonlight Embedded 2.7.1 + our patches (GPL-3.0, see
  `engine/NOTICE`). ONE process owns the screen from boot: it drives the display itself through
  KMS (no compositor, no GL), draws our status screens, pairs, streams and reconnects forever.
- `guest/lamina-start` starts it on tty1. Only if a machine has no usable KMS display (or
  lamina-stream keeps crashing) does it fall back to the v0 path: `cage` + `lamina-session` +
  `lamina-splash.py`, with the same patched engine (no vsync queue there either).
- Sound: plain ALSA straight to the first sound card (no sound server adding latency).
- Network: NetworkManager (wired DHCP by itself; Wi-Fi through our Wi-Fi screen).
- **Lamina Link** (`guest/lamina-link`, see below): our own private network, so the laptop
  reaches its PC from any Wi-Fi or 4G without anyone's Tailscale account. In VMs too.
- Real laptops only (never in a VM): `guest/lamina-netd` (Wi-Fi without latency spikes, see below).
- Socket buffers: `net.core.rmem_max` is 8 MB, so the video socket gets the ~2 MB it asks for (a
  busy key frame arrives as one burst; the 208 KB default can drop the rest of it).

## Latency path (and what we cut)

PC: capture + encode (Sunshine) -> network -> laptop: reassemble -> decode -> colour convert
into a screen buffer -> (jitter buffer, if any) -> page flip -> scan-out.

- **Decode**: FFmpeg with `AV_CODEC_FLAG_LOW_DELAY`, **slice threads only** (frame threading
  would add threads-1 frames), the PC sends 4 slices per frame. Frames are decoded on the
  receive thread the moment they complete (no decode queue). Upstream also re-opened and leaked a
  second decoder; fixed.
- **No compositor**: the decoder writes straight into the buffer that is flipped onto the screen.
- **Never a broken frame**: a frame that fails to decode, or that FFmpeg marks corrupt, is not
  shown, and neither is anything after it until a clean IDR frame arrives. The last good frame
  stays on screen, the decoder is flushed, and the PC is asked for a fresh IDR frame. (Upstream
  displayed corrupt frames and frames with missing references: the one-frame purple grid after a
  lost packet.) A buffer that was on screen is not drawn into again until the flip after next.
- **Changed bands only**: a desktop is mostly still from one frame to the next, so each 16-row
  band of a new frame is compared with the previous one (in RAM) and only bands that changed
  since that screen buffer was last written are converted and written (`LAMINA_PARTIAL=0` turns
  it off).
- **Present / frame pacing** (`LAMINA_PACING`, Ctrl+Alt+Shift+S cycles, a plain label shows
  the new mode for a second, the choice is remembered on that install):
  - **Fast**: every frame goes on screen the moment it is ready (async "tearing" flips where the
    GPU has them, otherwise the next vblank); an older frame still waiting is dropped, never
    queued.
  - **Smooth**: a fixed one-frame jitter buffer, flips on vblank. Frames that arrive unevenly
    are shown evenly, for one more frame of delay.
  - **Auto** (default): no buffer while the network is steady. When NETWORK jitter (95th
    percentile of the transport round trip over ~2 s, above its minimum) exceeds half a frame it
    buffers one frame, above 1.5 frames two; after 3 s of calm it eases back to zero. Gaps
    between frames on a still desktop are the PC sending fewer frames, not jitter, and never make
    Auto buffer.
  How: every frame carries the PC's capture time (RTP timestamp). `ready - capture` is a fixed
  offset plus jitter; the smallest value over 2 s is "on time", and a frame is shown at
  `capture + on-time offset + buffer`.
- **FPS**: `LAMINA_FPS` 60 / 90 / 120. Above 60 only helps if the PC renders that fast too: a
  120 Hz monitor on the PC, or a virtual display set to 120 Hz. (Sunshine's `minimum_fps_target`
  keeps frames coming at the stream rate on a still desktop, which also keeps pacing steady.)
- **Bitrate: never clog the user's line.** 10 Mbps ceiling by default at 1080p (`LAMINA_BITRATE`),
  and adaptive below it (`LAMINA_ABR=on`). A 20 Mbps stream on a ~23/5 Mbps line with bad
  bufferbloat pushed the round trip from 9 ms to 300 ms within seconds. Neither Sunshine nor the
  GameStream protocol can change a running stream's bitrate, so a change is a quick
  re-negotiation (stop, `/resume` with the new bitrate, new RTSP handshake without OPTIONS and
  DESCRIBE, whose answer is reused; no serverinfo or app list) during which only the last frame
  is held on screen; the log line gives its duration. Measured over the internet (e2e, ~95-170 ms
  round trip): stop 0.3-0.5 s, `/resume` 0.4-0.6 s, RTSP 1.4-2.9 s (one TCP connection per
  request, ~15 round trips before the quick reconnect); on a ~12 ms line that is ~0.3-0.4 s.
  Baseline = the lowest round trip over the last 5 minutes. Down (x0.7, floor 3 Mbps,
  `LAMINA_ABR_FLOOR`): round trip above baseline + 100 ms for 0.3 s (a clogged line), or above
  baseline + 20 ms (or rttvar above 15 ms) for 2 s. Up (+15%, at least +1 Mbps): only while the
  picture has been still for 1 s (the held frame is then invisible; "still" = only frames under a
  quarter of the average size or 1500 bytes, since a still screen keeps arriving as re-encoded
  frames whose pixels change slightly), after 30 s near the
  baseline, at most once per 2 minutes; a level it had to back off from twice becomes a ceiling
  it no longer probes. When the picture never stops (a video), an up-step also happens after 5
  calm minutes (round trip near the baseline, nothing lost) with no key or mouse input for 3 s,
  at most once per 5 minutes. **Live bitrate**: with Lamina Host on the PC (a patched Sunshine,
  `host/sunshine-patches`, branch `lamina-host`) the bitrate changes on the running stream with
  no reconnect and no freeze, so ABR steps like a video call: x0.8 after 1 s of a higher round
  trip (0.3 s when clogged) or 2 s of loss, +10% after 10 s calm. The PC offers this in its
  DESCRIBE reply (feature flag 0x40000000, native NVENC only); otherwise the quick reconnect is
  used. Loss counts too: more than 5% of the video packets lost in each of 2
  seconds in a row also steps down (`down_loss`). And a longer route is not a clogged line: if
  ~6 s after a moderate step down the round trip has not come down and no video was lost, the
  route itself got slower (e.g. a different network, +80 ms), so the baseline moves there and the
  previous rate comes back at the next still moment (`up_route_longer`). The overnight
  end-to-end test (`e2e` branch) found both cases. The working rate and that ceiling are
  remembered per network (the default
  gateway's MAC address). The meter shows `rate` and `rtt ... base`; the stats report carries
  `bitrate_kbps`, `rtt_base_ms` and each step (`abr_reason`, `abr_from_kbps`, `abr_to_kbps`).

## Lag meter (hidden; Ctrl+Alt+Shift+L)

Off by default. Ctrl+Alt+Shift+L shows/hides a small panel in the top-left corner (the key
press never reaches the PC). Half-second averages:

| line | meaning | source |
|---|---|---|
| mode, buf | pacing mode and the current jitter buffer | pacer |
| fps, drop | frames on screen per second; drop = frames overtaken by a newer one | page flips |
| rtt | network round trip | ENet estimate (moonlight-common-c) |
| host | capture + encode on the PC | Sunshine, sent with every frame |
| network | first packet .. frame handed to the decoder (transfer + reassembly) | per-frame timestamps |
| jitter | NETWORK jitter: p95 and max of the transport round trip over ~2 s, above its minimum | ENet RTT samples |
| late, gaps | late = frames that missed their slot while a jitter buffer was in use; gaps = no new frame for more than 1.5 frame times (the PC had nothing new, e.g. a still desktop): not network | pacer |
| loss | video packet loss %, frames rebuilt by FEC, frames lost | moonlight-common-c counters |
| rate, rtt | the bitrate now (adaptive or fixed); round trip now and its baseline | adaptive bitrate |
| broken | frames withheld as broken, IDR requests, decode errors | decoder |
| decode | FFmpeg decode | measured |
| render | drawing into a screen buffer: waiting for a free one, colour conversion, the meter | measured |
| present | ready (or due) .. on screen, plus the time held by the jitter buffer | page-flip event time |
| total | **estimated click-to-photon** = rtt + host + network + decode + render + buffer + present + half a stream frame | |

"Half a stream frame" is the average wait for the PC's next capture. Not included: the PC's own
app/game frame time and the panel's pixel response.

Every 5 s one line goes to the journal (and to the test port in CI):
`stats stream mode=... buffer=... fps=... late=... jitter_p95=... rtt=... decode=... render=... (wait=... convert=... meter=...) total_est=...`.

**Stats report**: the same numbers are POSTed as JSON every 5 s while streaming to
`http://<PC>:47901/lamina-stats` (`LAMINA_STATS_PORT`), by default only when the PC is a
Tailscale address (`LAMINA_STATS_REPORT=auto`; `on`/`off`). Only numbers plus the pacing mode,
a random per-stream id and the machine type (`oracle` = VirtualBox, `none` = real laptop).
Also in the report (v0.5): `rx_kbps` (what really arrived on the video socket), `udp_drops`
(datagrams this machine dropped because a socket buffer was full), the path (`link`/`direct`)
and each bitrate step (`abr_reason`, `abr_from_kbps`, `abr_to_kbps`).

**Self-test**: `LAMINA_SELFTEST=<seconds>` plays a recorded 1080p60 H.264 stream (4 slices,
no B-frames, 20 Mbps, like the PC sends; the lower half busy, the upper half mostly still)
through the real decode/convert/present path at boot, a third of the time in each pacing mode,
with the meter on, then carries on as normal. Client-side numbers without a PC.

## Lamina Link (our own private network)

- Control server: a self-hosted Headscale at `LAMINA_LINK_SERVER` (`https://lamina-link.rar.md`).
  Data goes peer to peer over WireGuard (direct when NAT allows, otherwise Tailscale's public
  DERP relays), never through that server.
- **The PC**: `lamina-hostlink.exe` (`hostlink/`, a Go program built on tsnet, an embedded
  userspace Tailscale node: no driver, no admin, outbound connections only) joins as
  `lamina-host-<pc>` and forwards Sunshine's ports (tcp 47984/47989/48010, udp
  47998/47999/48000/48002/48010) to `127.0.0.1`, plus tcp 47901 to the stats receiver. The
  PC's own Tailscale client is not touched. It logs, every 30 s, each Lamina's path (direct or
  relay) and a ping time.
- **The laptop/VM**: `lamina-link` joins with a short-lived pre-auth key baked in at build time
  (the `LAMINA_LINK_AUTHKEY` Actions secret; never in the repo), as `lamina-<random>`, finds the
  `lamina-host-*` node and leaves its address for lamina-stream, which tries it first and falls
  back to `LAMINA_HOST`. Once joined, the node stays (keys don't expire); a key only matters for
  the first join, so an image must be first booted within the key's lifetime (72 h).
- **Why a patched Tailscale**: Lamina Link's control server sits behind Cloudflare, which only
  passes WebSocket upgrades and drops Tailscale's own `Upgrade: tailscale-control-protocol`.
  `link/patches/0001` lets our builds speak the same control protocol over a WebSocket (as
  Tailscale's browser client does) when `TS_CONTROL_WEBSOCKET=1`. `build/build_link.sh` builds
  `tailscaled`/`tailscale` for the image and `lamina-hostlink.exe` from the pinned source.
- Test boot 6 joins Lamina Link from GitHub with an ephemeral key and must reach the PC's
  Sunshine through it (information only: it needs the PC's `lamina-hostlink` running).

## Pairing: copy the pattern (no PIN)

The first time a Lamina reaches a PC it shows `Copy this pattern on your PC` and a 3x3 pattern.
On the PC a small **Lamina Host** window shows an empty grid: "Tap the squares you see on your
Lamina, then Connect." Nobody types a PIN.

- The pattern: 3 to 6 of the 9 squares lit (420 possibilities), new and random for every
  attempt, shown on the Lamina only and sent nowhere. The Lamina sends the PC a commitment,
  SHA-256(`lamina-pair-v1|` nonce `|` pattern `|` fingerprint of its client certificate), plus
  the PIN of the Sunshine pairing it will start.
- Lamina Host (`lamina-hostlink.exe`, tcp 47903 on Lamina Link) checks what was tapped against
  the commitment. Only on a match does it answer "allowed"; the Lamina then starts the ordinary
  Sunshine pairing and the Host accepts it in Sunshine (`/api/pin` with the pending `pairing_id`
  and the PIN). After a Deny, nothing is waiting in Sunshine.
- Layers: **only devices on the owner's Lamina Link can send a request at all** (the Host listens
  on Lamina Link only, and the caller must be a `lamina-*` node); one request at a time; 3 wrong
  patterns lock pairing for 10 minutes; the window only ever appears on the PC's own screen; the
  Host logs every attempt (never the pattern or the PIN).
- Fallback: Ctrl+Alt+Shift+P (hidden) shows the classic `Pairing with <PC>. PIN 1234` screen,
  and it is used by itself when no Lamina Host answers (e.g. the PC reached through
  `LAMINA_HOST` instead of Lamina Link, or an older PC side).
- Lamina Host needs Sunshine's web credentials to accept a pairing:
  `lamina-hostlink.exe -sunshine-creds <file with SUNSHINE_USER=/SUNSHINE_PASS=>
  -sunshine-ca <Sunshine>/config/credentials/cacert.pem`. `-try-window` shows the window once
  with a demo pattern.

## The Wi-Fi screen

Design A as approved: `lamina`, `Choose your Wi-Fi`, the nearby networks (strongest first, the
connected one on top) each with its signal as four pixel bars, a password field, and
`Enter to connect · arrows to choose`. Drawn by lamina-stream itself (KMS, the mock's layout
scaled to the screen); NetworkManager does the work (`nmcli`, never through a shell).

- **When**: by itself when there has been no network for 12 s (`LAMINA_WIFI_AUTO_SECONDS`) and
  the computer has Wi-Fi (first boot, or a new place); it goes away again by itself if the
  network comes back before anything was typed. **Ctrl+Alt+Shift+W** opens or closes it any time
  (a running stream ends while it is up); **Esc** closes it.
- **Keys**: arrows choose, type the password (UK keyboard by default, `LAMINA_KEYBOARD=us` for
  US), Backspace, Enter. Saved and open networks need no password (the field says `saved` /
  `none needed`; the connected one says `connected`).
- **Remembers**: a network that connected once is saved by NetworkManager and joins by itself at
  every boot. A wrong password says `Wrong password. Try again.` and nothing is saved; a saved
  network whose password stopped working is forgotten so it can be typed again.
- The kiosk user may only scan, join and save Wi-Fi (a polkit rule,
  `/etc/polkit-1/rules.d/50-lamina-wifi.rules`). Passwords are never logged; network names
  are logged only inside a VM (the CI test reads them).
- Work and university logins (802.1X) and hidden networks are not offered.
- Lamina Link keeps trying to join every 30 s until there is a network, so a laptop set up over
  Wi-Fi joins as soon as the Wi-Fi screen has done its job.

## Wi-Fi and QoS (real laptops)

- NetworkManager `wifi.powersave = 2` (off): a napping radio adds 50-200 ms spikes.
- No background scans during streaming: wpa_supplicant's background scan stalls the radio for
  100+ ms every 30-300 s. `lamina-netd` locks the Wi-Fi profile to the current access point once
  Wi-Fi is up and no stream is running (NetworkManager then disables background scans), with one
  short reconnect before any stream; the lock is lifted at the next boot or if that access point
  is gone for 20 s. (Not tested in CI: lamina-netd runs on real laptops only.)
- DSCP: moonlight-common-c already marks the input/control stream EF; v0.3 also marks the video
  and audio sockets (AF41/EF). Inside Tailscale those marks stay on the inner packets (WireGuard
  does not copy them out), so `lamina-netd` marks Tailscale's own outer UDP (port 41641) EF with
  nftables, so the laptop's Wi-Fi uplink sends input and acks in the voice queue.
  Host side: Sunshine has no DSCP setting; it tags video/audio only when the client asks
  (`x-nv-vqos`/`x-nv-aqos` in the stream setup), which moonlight-common-c does for LAN addresses
  only, and over Tailscale the marks would not survive the tunnel anyway. Marking the PC's
  downstream would need a Windows QoS policy on Tailscale's UDP port (admin).

## Settings (`/etc/lamina/stream.conf`, written from the workflow inputs)

`LAMINA_LINK` (on/off), `LAMINA_LINK_SERVER`, `LAMINA_HOST` (fallback; default
`100.73.177.8`), `LAMINA_PC_LABEL` (`your PC`), `LAMINA_RES` (VM stream
size; real laptops use the panel's own via `LAMINA_RES_ON_HARDWARE=auto`), `LAMINA_FPS`,
`LAMINA_BITRATE`, `LAMINA_PACING` (auto/fast/smooth), `LAMINA_PRESENT` (immediate/mailbox),
`LAMINA_LAGMETER`, `LAMINA_STATS_REPORT`/`LAMINA_STATS_PORT`, `LAMINA_SELFTEST`, `LAMINA_AUDIO`,
`LAMINA_DISPLAY` (direct/cage), `LAMINA_WIFI` (on/off: the Wi-Fi screen by itself),
`LAMINA_WIFI_AUTO_SECONDS`, `LAMINA_KEYBOARD` (gb/us). See `guest/stream.conf.in`.

**Pairing identity**: the client key + certificate are made on the first boot of each install in
`/var/lib/lamina/client` and kept across boots, so Sunshine remembers this laptop/VM. A fresh
import or a freshly written stick is a new client and asks for a PIN once. The image never
contains a key (the build fails if one is there).

## Build (GitHub Actions, `build.yml`)

Inputs: host, PC label, resolution, fps, bitrate. Steps: engine in a `debian:trixie` container ->
offline apt repo -> Debian 13 generic cloud image (4 GiB) + virt-customize (no network) ->
eight test boots under KVM -> `lamina_streamos_v0_6.img.xz` (artifact `usb`) and
`lamina-hostlink.exe` (artifact `link`).

Test boots (each one fails the run if any screenshot is not our screen, or if the lag meter or
the pacing label shows when it should not):
1. as shipped, BIOS: display + sound card come up, `Connecting to your PC...`;
2. fake PC: 15 s self-test video in Fast, Smooth and Auto (a stats line each, the changed-bands
   output verified against a full conversion), the stats report received by the fake PC, the
   PIN screen, then over QMP: Ctrl+Alt+Shift+L (meter appears, and goes on the second press)
   and Ctrl+Alt+Shift+S (the pacing label appears, and is gone two seconds later);
3. compositor fallback path (`LAMINA_DISPLAY=cage`) still reaches the PIN screen;
4. the USB image booted as a USB stick under UEFI;
5. (information only) the same with Secure Boot on;
6. (information only) over Lamina Link from GitHub to the PC's Sunshine (probe only, no pairing);
7. the Wi-Fi screen on a simulated Wi-Fi (`mac80211_hwsim`, two access points made by
   `build/wifi_test_root.sh`, a test-only script passed in through QEMU fw_cfg) in a VM with no
   wired network: the screen comes up by itself and lists `Lamina Test`; a wrong password is
   refused; the right one joins (`Connected to Lamina Test`, then the screen closes by itself);
   Ctrl+Alt+Shift+W brings it back with the network shown as connected; Esc closes it.

8. pairing by copying the pattern: a fake Lamina Host (`fakehost.py --pair`); the harness reads
   the pattern off the Lamina's screenshot like a person would, the fake Host checks it against
   the commitment (the same SHA-256 as lamina-hostlink, whose rules also have Go unit tests in
   the link build) and answers "allowed"; then Ctrl+Alt+Shift+P must bring the PIN screen.

Tests 1-5, 7 and 8 run with `LAMINA_LINK=off`, so they never join Lamina Link with the image's key.

Timing numbers from CI are information only; no test fails on them. In CI the self-test's
`render` comes out at ~40 ms per frame, while the same code takes 0.5 ms to convert a frame
straight into a screen buffer when timed on its own (`selftest bench`) and the owner measured
render 0.7-3 ms in VirtualBox (decode 1.4 ms, present 1.0 ms, estimated total 22-27 ms over
Tailscale with rtt 13 ms). So it is a property of the CI VM (GitHub runners are VMs themselves,
our test VM is nested); the `wait/convert/meter` split in the stats line shows where it goes.

The engine's ldd gate (every library present) and a parse check of our scripts run inside the
image build.

## The images

- **USB stick** (`lamina_streamos_v0_6.img.xz`): one disk for BIOS and UEFI PCs (GPT, BIOS boot
  partition + EFI system partition with the removable-media loader; shim + signed GRUB + signed
  kernel). It never writes boot entries into the laptop's firmware. Flash with Rufus or
  balenaEtcher (they take the `.img.xz` as is), boot from the stick.
  Network: Ethernet, USB-Ethernet or phone USB tethering (DHCP). Wi-Fi drivers + firmware and
  NetworkManager are in, but there is no screen to choose a network yet (that needs an approved
  UI design first).
- **VirtualBox** (`.ova`): made from the same disk with `VBoxManage` (host side): 2 vCPU, 2 GB,
  VMSVGA 128 MB, Intel HD Audio, USB tablet, NAT, BIOS.

## The features of 4 Dec 2026 (branch feat/*; see the commits for details)

- **Lock on leave** (`hostlink/presence.go`, Lamina Host): the PC locks itself when its Lamina's lid
  closes (the Lamina says so: `POST /v1/lock` on tcp 47903, Lamina Link only, Laminas only) or
  when a Lamina that was streaming sends nothing for 20 s. Never while another Lamina streams this
  PC; a PC nobody streamed is never locked. Windows: `LockWorkStation` in the user's session (as a
  service: the console session is disconnected, which also lands on the lock screen). Settings:
  `-lock-on-leave` (default on), `-lock-after 20s`, `-lock-cmd` (e.g. `loginctl lock-sessions` on a
  Linux PC). Go tests in `presence_test.go`.
- **Lid: sleep and instant resume** (`guest/lamina-power`, engine patch 0006): lid closed ->
  lamina-stream stops the stream cleanly and shows only the wordmark, the PC is told to lock,
  and lamina-power suspends the laptop itself (logind's lid handling is off, so NetworkManager
  never takes the network down around the sleep). Lid opened -> lamina-stream goes straight back
  into the PC's session (`/resume` + stream setup, retried every 100 ms until the network is back;
  no probe, no app list). Markers: `power: picture back <ms> after the wake`. `LAMINA_LID_SLEEP`.
  With an outside monitor connected and the laptop's own panel present, the lid does nothing.
- **Lost or stolen: switched off** (`link/lamina-link-admin`, `guest/lamina-link`):
  `lamina-link-admin off NAME` expires the Lamina's node and the join key it used. The Lamina
  then forgets its keys (Lamina Link, the image's join key, its pairing, saved Wi-Fi), reaches no
  PC, and shows the approved "switched off" screen with Headscale's registration code;
  `lamina-link-admin on CODE` lets it back in (it pairs again). The state survives restarts
  (`/var/lib/lamina/switched-off`).
- **Line check** (`guest/lamina-linecheck`, `hostlink/linecheck.go`): once per network, before
  the first stream there, about 12 s over Lamina Link:
  - down and up to the PC (4 TCP streams each);
  - round trips while the line is idle and while it is busy (UDP echo on 47904): bufferbloat,
    graded like Waveform.
  It sets the network's starting bitrate and ceiling, and shows one line ("Your line: 48 Mbps,
  stays quick when busy."). `LAMINA_LINECHECK`.
- **4G backup** (engine patch 0007):
  - Wi-Fi is preferred while both are up (NetworkManager's route metrics). When Wi-Fi drops, the
    default route moves to 4G, Lamina Link roams with it and the stream carries on.
  - On a metered network (NetworkManager's "metered": 4G modems, phone hotspots) the bitrate stays
    under `LAMINA_METERED_BITRATE` (4000).
  - 2-second labels "On 4G" / "Back on Wi-Fi".
  - Real laptops: ModemManager and a mobile broadband profile ("Lamina 4G": APN picked from the
    provider list, metered, route metric 700) are in the image. Not tested with a real modem yet.
- **Battery saver** (`guest/lamina-power`, patch 0007):
  - at 20 % on battery (`LAMINA_SAVER_AT`; `LAMINA_SAVER=auto/on/off`), bitrate under
    `LAMINA_SAVER_BITRATE` (5000) and `LAMINA_SAVER_FPS` (30), the new frame rate at a still moment;
  - idle on battery for `LAMINA_DIM_AFTER` (60 s), the screen dims to `LAMINA_DIM_LEVEL` (30 %),
    and a key brings it back;
  - labels "Battery saver on" and "Battery 10%. Plug in soon." / "... 5% ...".
- **Hotel/cafe Wi-Fi login page** (`guest/lamina-portal`, `portal/`, patch 0009). A plain-HTTP
  probe (`LAMINA_PORTAL_PROBE`, default Debian's `http://network-test.debian.org/nm`) finds a login
  page in the way. It then opens by itself in the approved frame, as the user `lamina-portal` in
  its own session on tty2. While it is open:
  - nftables keeps that user from tailscale0, 100.64.0.0/10, fd7a:115c:a1e0::/48, LAMINA_HOST
    and loopback;
  - the unit hides our state.
  It closes once the probe gets its answer (or with Esc). The browser is our own minimal WPE
  WebKit + `lamina-portal-wpe` (`docs/portal-browser.md`, built by `wpe.yml`). CI test images use
  WebKitGTK instead (`guest/packages-portal-webkitgtk.txt`); it is not for the base.
- **The 2-second labels** are thinner (owner, 4 Dec): 20 px pixel text on a 32 px plate at 1080p
  (30 px from 1600p), Fast/Smooth/Auto included.
- **Second screen**: see `docs/second-screen.md` (client part built, PC side not).
- **Cloud PC** (`cloudpc/lamina-cloudpc`): Linux Mint Cinnamon VMs with Sunshine (software x264)
  and Lamina Host:
  - create / reset (a clean desktop; same node and pairings) / delete / list;
  - the Mint ISO is shared read-only, and each PC has a `casper-rw` overlay + an identity disk.
- **CI**: `.github/workflows/feat.yml` (push to `feat/ci`):
  - builds its own image with no Lamina Link key;
  - throwaway Headscale, Sunshine 2026.914 on the runner;
  - tests `build/feattest*.py`, `build/cloudpc_test.py`.
