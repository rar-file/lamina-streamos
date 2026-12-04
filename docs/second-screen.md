# Second screen: design note (4 Dec 2026)

**Goal.** A monitor plugged into the Lamina becomes a second screen of the PC. The Lamina's own panel
shows the PC's display 1 and the monitor shows its display 2, both live and both through Lamina
Link.

## What the PC needs (Lamina Host; the installer is not part of this work)

1. **A second display to film.** Windows can only stream a screen it has. There are two cases:
   - the PC already has two monitors: use display 2;
   - otherwise, add a **virtual display**. The Lamina Host installer is adding a virtual display
     driver for the main screen anyway. Lamina Host plugs in a second virtual display only while a
     Lamina's second screen is in use, and unplugs it afterwards, so the PC's own desktop layout
     does not change when nobody uses it.
2. **A second Sunshine instance for that display.** One Sunshine streams one display.
   - It runs on its own ports (base port + 100 = 48089: HTTPS 48084, RTSP 48110, video/audio/control
     48098-48102).
   - It uses `output_name` = the second display.
   - It shares the first instance's `file_state` and `credentials_file`, so a Lamina that is
     paired with the PC is also paired with its second screen. Nobody pairs twice.
   - It starts with the second display and stops with it.
3. **Lamina Link forwards both instances.** `lamina-hostlink -also-offset 100` listens on the
   standard ports and on the +100 ports, each forwarded to the same port on 127.0.0.1. This is
   built.
4. **Input.** Windows sees one desktop that spans both displays. The keyboard and the mouse go
   through the main stream only:
   - relative mouse movement crosses onto display 2 by itself, as on a real two-monitor PC;
   - the second stream is view-only: no input and no sound.

## What the Lamina does (StreamOS)

- **Two streams, two processes.** moonlight-common-c runs one connection per process, so the
  second screen is a second `lamina-stream` process: `LAMINA_ROLE=second`.
- **One screen owner.** Only one process can own the display (be DRM master). The main
  `lamina-stream` keeps the laptop panel.
  - When an outside monitor is connected, the main process hands that connector and a free CRTC
    (+ its primary plane) to the second process as a **DRM lease** (`drmModeCreateLease`). The
    lease is a file descriptor the second process inherits (`LAMINA_DRM_LEASE_FD`).
  - The second process sees only what was leased, and drives it exactly like the main one drives
    the panel: same code, same "never a broken frame" rules.
  - Unplugging the monitor: the main process stops the second one and revokes the lease.
- **The second process:**
  - `LAMINA_PORT=48089` (the second Sunshine), `LAMINA_INPUT=off` (keyboard and mouse stay with
    the main stream), `LAMINA_AUDIO=off`, no Wi-Fi screen, no pairing screen;
  - while the PC has no second display, it shows the plain status screen (wordmark,
    "Connecting to your PC...") on the monitor.
- **Bandwidth.** Two streams share the line. The second one starts at half of the main stream's
  ceiling and has its own adaptive bitrate. A second screen is mostly still (documents, chat),
  and still pictures cost little.
- **Lid.** With a monitor connected and the lid closed, the laptop stays awake. This is
  `lamina-power`'s "docked" rule and is built. The main stream then has no panel to show; moving
  it to the monitor is left for later.

## Built now (client part)

- `LAMINA_PORT`: the PC's Sunshine base port (default 47989), for probe, pairing and stream.
- `LAMINA_INPUT=off`: a view-only stream (no keyboard/mouse grab, nothing sent to the PC).
- `LAMINA_DRM_LEASE_FD`: drive a leased output instead of opening a card.
- `LAMINA_SECOND_SCREEN=on` (main process):
  - watches for an outside monitor, leases it, and starts and stops the second process;
  - `LAMINA_SECOND_PORT` (default 48089) is where the second process connects.
- `lamina-hostlink -also-offset 100`: the second Sunshine's ports on Lamina Link.
- The second stream's bitrate: its own adaptive state per network (`abr-<network>-second`). The
  first time on a network it starts at half of the main stream's ceiling (from the main stream's
  state, or the line check's), never below the floor (3 Mbps). Engine patch 0011.
- Pairing and the Wi-Fi screen stay with the main stream; the second process only connects.

## Tested so far

- Compiles in the image build, and the main stream with `LAMINA_SECOND_SCREEN=on` runs unchanged
  when no second connector exists (CI feature tests).
- **Not yet tested end to end.** Our CI VM has one screen: QEMU's virtio-gpu enables its second
  head only when a display client asks for it, and the CI runs without one. The first end-to-end
  test is on hardware:
  1. a Lamina (or any StreamOS machine) with a monitor on HDMI/USB-C;
  2. the PC with a real second monitor, and a second Sunshine with `port = 48089`, `output_name` =
     that monitor, and the first instance's state and credentials files;
  3. `LAMINA_SECOND_SCREEN=on` in `/etc/lamina/stream.conf`.
  
  Expected: within ~2 s of plugging in, the marker "second screen: monitor ... connected: second
  stream started", and the monitor shows the PC's display 2. Unplugging it stops the second stream.

## Not built (needs the PC side)

- The second virtual display.
- The second Sunshine instance.
- Lamina Host switching both on and off as the Lamina asks. That belongs with the Lamina Host
  installer.

Until those exist, a PC that has a real second monitor can be tested by hand: run a second
Sunshine with `port = 48089`, `output_name` = that monitor, and the shared state and credentials
files.
