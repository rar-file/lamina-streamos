# Lamina StreamOS v0.4

A tiny Debian 13 that boots straight into a full-screen stream of ONE PC (the PC runs Sunshine)
and is nothing else: no desktop, no menus, no shell, no way out.

On screen, ever: graphite `#2c2d30`, the pixel word "lamina", one grey status line
(`Connecting to your PC...`, first time only `Pairing with <PC>. PIN 1234`, `Reconnecting...`),
or the PC's desktop. The UI design is NOT approved yet, so these screens are deliberately plain.

## What runs

- **lamina-stream** (`engine/`): Moonlight Embedded 2.7.1 + our patches (GPL-3.0, see
  `engine/NOTICE`). ONE process owns the screen from boot: it drives the display itself through
  KMS (no compositor, no GL), draws our status screens, pairs, streams and reconnects forever.
- `guest/lamina-start` starts it on tty1. Only if a machine has no usable KMS display (or
  lamina-stream keeps crashing) does it fall back to the v0 path: `cage` + `lamina-session` +
  `lamina-splash.py`, with the same patched engine (no vsync queue there either).
- Sound: plain ALSA straight to the first sound card (no sound server adding latency).
- Network: NetworkManager (wired DHCP by itself; `nmcli` is there for a future Wi-Fi screen).
- **Lamina Link** (`guest/lamina-link`, see below): our own private network, so the laptop
  reaches its PC from any Wi-Fi or 4G without anyone's Tailscale account. In VMs too.
- Real laptops only (never in a VM): `guest/lamina-netd` (Wi-Fi without latency spikes, see below).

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
  re-negotiation (stop, resume the same app with the new bitrate, start); the last frame stays
  on screen for that second. Baseline = the lowest round trip over the last 5 minutes. Down:
  round trip more than 20 ms above the baseline (or rttvar above 15 ms) for 1 s -> x0.7, floor
  3 Mbps (`LAMINA_ABR_FLOOR`). Up: within 8 ms of the baseline for 30 s -> +15% (at least
  +1 Mbps) up to the ceiling; a step up that brings congestion back within 15 s doubles the wait
  before the next. The rate that worked is remembered, so the next session starts there. The
  meter shows `rate` and `rtt ... base`, and the stats report carries `bitrate_kbps` and
  `rtt_base_ms`.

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
  the first join, so an image must be first booted within the key's lifetime (24 h).
- **Why a patched Tailscale**: Lamina Link's control server sits behind Cloudflare, which only
  passes WebSocket upgrades and drops Tailscale's own `Upgrade: tailscale-control-protocol`.
  `link/patches/0001` lets our builds speak the same control protocol over a WebSocket (as
  Tailscale's browser client does) when `TS_CONTROL_WEBSOCKET=1`. `build/build_link.sh` builds
  `tailscaled`/`tailscale` for the image and `lamina-hostlink.exe` from the pinned source.
- Test boot 6 joins Lamina Link from GitHub with an ephemeral key and must reach the PC's
  Sunshine through it (information only: it needs the PC's `lamina-hostlink` running).

## Wi-Fi and QoS (real laptops)

- NetworkManager `wifi.powersave = 2` (off): a napping radio adds 50-200 ms spikes.
- No background scans during streaming: wpa_supplicant's background scan stalls the radio for
  100+ ms every 30-300 s. `lamina-netd` locks the Wi-Fi profile to the current access point once
  Wi-Fi is up and no stream is running (NetworkManager then disables background scans), with one
  short reconnect before any stream; the lock is lifted at the next boot or if that access point
  is gone for 20 s. (Not testable in CI: there is no Wi-Fi in the test VM.)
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
`LAMINA_DISPLAY` (direct/cage). See `guest/stream.conf.in`.

**Pairing identity**: the client key + certificate are made on the first boot of each install in
`/var/lib/lamina/client` and kept across boots, so Sunshine remembers this laptop/VM. A fresh
import or a freshly written stick is a new client and asks for a PIN once. The image never
contains a key (the build fails if one is there).

## Build (GitHub Actions, `build.yml`)

Inputs: host, PC label, resolution, fps, bitrate. Steps: engine in a `debian:trixie` container ->
offline apt repo -> Debian 13 generic cloud image (4 GiB) + virt-customize (no network) ->
six test boots under KVM -> `lamina_streamos_v0_4.img.xz` (artifact `usb`) and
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
6. (information only) over Lamina Link from GitHub to the PC's Sunshine (probe only, no pairing).

Tests 1-5 run with `LAMINA_LINK=off`, so they never join Lamina Link with the image's key.

Timing numbers from CI are information only; no test fails on them. In CI the self-test's
`render` comes out at ~40 ms per frame, while the same code takes 0.5 ms to convert a frame
straight into a screen buffer when timed on its own (`selftest bench`) and the owner measured
render 0.7-3 ms in VirtualBox (decode 1.4 ms, present 1.0 ms, estimated total 22-27 ms over
Tailscale with rtt 13 ms). So it is a property of the CI VM (GitHub runners are VMs themselves,
our test VM is nested); the `wait/convert/meter` split in the stats line shows where it goes.

The engine's ldd gate (every library present) and a parse check of our scripts run inside the
image build.

## The images

- **USB stick** (`lamina_streamos_v0_4.img.xz`): one disk for BIOS and UEFI PCs (GPT, BIOS boot
  partition + EFI system partition with the removable-media loader; shim + signed GRUB + signed
  kernel). It never writes boot entries into the laptop's firmware. Flash with Rufus or
  balenaEtcher (they take the `.img.xz` as is), boot from the stick.
  Network: Ethernet, USB-Ethernet or phone USB tethering (DHCP). Wi-Fi drivers + firmware and
  NetworkManager are in, but there is no screen to choose a network yet (that needs an approved
  UI design first).
- **VirtualBox** (`.ova`): made from the same disk with `VBoxManage` (host side): 2 vCPU, 2 GB,
  VMSVGA 128 MB, Intel HD Audio, USB tablet, NAT, BIOS.
