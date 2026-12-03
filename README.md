# Lamina StreamOS v0.2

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
- Real laptops only: Tailscale (`guest/lamina-tailscale`). If the laptop is not on the tailnet
  yet, the status line becomes `Sign in to Tailscale: login.tailscale.com/a/...`; open that on a
  phone and approve. Never runs in a VM (there the host's own Tailscale reaches the PC).

## Latency path (and what we cut)

PC: capture + encode (Sunshine) -> network -> laptop: reassemble -> decode -> colour convert
into a screen buffer -> page flip -> scan-out.

- **Decode**: FFmpeg with `AV_CODEC_FLAG_LOW_DELAY`, **slice threads only** (frame threading
  would add threads-1 frames), the PC sends 4 slices per frame. Frames are decoded on the
  receive thread the moment they complete (no decode queue). Upstream also re-opened and leaked a
  second decoder; fixed.
- **Present**: no vsync queue. `immediate` = async page flip as soon as a frame is ready where
  the GPU allows tearing flips; otherwise mailbox: at most one flip in flight, the newest finished
  frame waits for the next refresh and any older waiting frame is **dropped, never queued**.
- **No compositor**: the decoder writes straight into the buffer that is flipped onto the screen.
- **Changed bands only**: a desktop is mostly still from one frame to the next, so each 16-row
  band of a new frame is compared with the previous one (in RAM) and only bands that changed
  since that screen buffer was last written are converted and written (`LAMINA_PARTIAL=0` turns
  it off). Writing a whole 1080p frame into screen memory is the slow part on some machines
  (the self-test's `selftest bench` line measures it).
- **FPS**: `LAMINA_FPS` 60 / 90 / 120. Above 60 only helps if the PC renders that fast too: a
  120 Hz monitor on the PC, or a virtual display set to 120 Hz.
- **Bitrate**: 20 Mbps default at 1080p (`LAMINA_BITRATE`).

## Lag meter (hidden; Ctrl+Alt+Shift+L)

Off by default. Ctrl+Alt+Shift+L shows/hides a small panel in the top-left corner (the key
press never reaches the PC). Half-second averages:

| line | meaning | source |
|---|---|---|
| fps | frames that reached the screen per second; drop = frames overtaken by a newer one | page flips |
| rtt | network round trip | ENet estimate (moonlight-common-c) |
| host | capture + encode on the PC | Sunshine, sent with every frame |
| network | first packet .. frame handed to the decoder (transfer + reassembly) | per-frame timestamps |
| decode | FFmpeg decode | measured |
| render | colour conversion into the screen buffer (+ the meter) | measured |
| present | buffer ready .. on screen | page-flip event time |
| total | **estimated click-to-photon** = rtt + host + network + decode + render + present + half a stream frame | |

"Half a stream frame" is the average wait for the PC's next capture. Not included: the PC's own
app/game frame time and the panel's pixel response. Every 5 s one line goes to the journal (and
to the test port in CI): `stats stream fps=... rtt=... host=... decode=... total_est=...`.

**Self-test**: `LAMINA_SELFTEST=<seconds>` plays a recorded 1080p60 H.264 stream (4 slices,
no B-frames, 20 Mbps, like the PC sends) through the real decode/convert/present path at boot,
with the meter on, then carries on as normal. Gives honest client-side numbers without a PC.

## Settings (`/etc/lamina/stream.conf`, written from the workflow inputs)

`LAMINA_HOST` (default `100.73.177.8`), `LAMINA_PC_LABEL` (`your PC`), `LAMINA_RES` (VM stream
size; real laptops use the panel's own via `LAMINA_RES_ON_HARDWARE=auto`), `LAMINA_FPS`,
`LAMINA_BITRATE`, `LAMINA_PRESENT` (immediate/mailbox), `LAMINA_LAGMETER`, `LAMINA_SELFTEST`,
`LAMINA_AUDIO`, `LAMINA_DISPLAY` (direct/cage). See `guest/stream.conf.in`.

**Pairing identity**: the client key + certificate are made on the first boot of each install in
`/var/lib/lamina/client` and kept across boots, so Sunshine remembers this laptop/VM. A fresh
import or a freshly written stick is a new client and asks for a PIN once. The image never
contains a key (the build fails if one is there).

## Build (GitHub Actions, `build.yml`)

Inputs: host, PC label, resolution, fps, bitrate. Steps: engine in a `debian:trixie` container ->
offline apt repo -> Debian 13 generic cloud image (4 GiB) + virt-customize (no network) ->
five test boots under KVM -> `lamina_streamos_v0_2.img.xz` (artifact `usb`).

Test boots (each one fails the run if any screenshot is not our screen, or the lag meter shows
when it should not):
1. as shipped, BIOS: display + sound card come up, `Connecting to your PC...`;
2. fake PC: 11 s self-test video with the meter (stats recorded), PIN screen, then
   Ctrl+Alt+Shift+L sent over QMP: the meter must appear, and disappear on the second press;
3. compositor fallback path (`LAMINA_DISPLAY=cage`) still reaches the PIN screen;
4. the USB image booted as a USB stick under UEFI;
5. (information only) the same with Secure Boot on.

Timing numbers from CI are information only; no test fails on them. In particular the
self-test's `render` is ~40 ms per frame in CI: GitHub's runners are themselves VMs, so our test
VM is nested, and its emulated VGA memory is dirty-tracked by QEMU, which makes every write into
screen memory slow (`selftest bench` shows conversion into RAM vs. into the screen buffer). This
is CI-only: in VirtualBox on a normal PC the owner measured render 0.7-3 ms (decode 1.4 ms,
present 1.0 ms, estimated total 22-27 ms over Tailscale with rtt 13 ms).

The engine's ldd gate (every library present) runs inside the image build.

## The images

- **USB stick** (`lamina_streamos_v0_2.img.xz`): one disk for BIOS and UEFI PCs (GPT, BIOS boot
  partition + EFI system partition with the removable-media loader; shim + signed GRUB + signed
  kernel). It never writes boot entries into the laptop's firmware. Flash with Rufus or
  balenaEtcher (they take the `.img.xz` as is), boot from the stick.
  Network: Ethernet, USB-Ethernet or phone USB tethering (DHCP). Wi-Fi is not set up yet (needs a
  screen to type the network into, which needs an approved UI).
- **VirtualBox** (`.ova`): made from the same disk with `VBoxManage` (host side): 2 vCPU, 2 GB,
  VMSVGA 128 MB, Intel HD Audio, USB tablet, NAT, BIOS.
