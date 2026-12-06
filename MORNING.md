# Where StreamOS and Lamina Host stand (6 Dec 2026)

Software work is stopped by the owner's decision after StreamOS v0.7.11 and Lamina Host 0.2.3, the
last update. Nothing is running.

## Shipped

- **StreamOS v0.7.11**, stable feed (build 47654622703; robot run 47662777132 confirmed it from
  v0.7.0 and v0.7.5):
  - Fast is the default frame mode, and Ctrl+Alt+Shift+S switches Fast and Auto only.
  - A battery saver's or metered network's cap is never learned as the line's rate.
- **Lamina Host 0.2.3**, host-stable (installer CI 47663987994):
  - ClearType is off (greyscale) while a Lamina streams. The user's own setting comes back when the
    last Lamina has gone, or at the next start after a crash. CI saw all three.
  - NVENC preset P4, spatial AQ and a quarter-resolution first pass. On a GTX 1660 Super this cost
    3.4 ms per 1080p frame, against 2.2 ms for P1 without AQ; an RTX should be faster.
  - "Sharpen when still" (Sunshine patch 0006) ships OFF; LAMINA_SHARPEN=1 turns it on. Measured
    on still text it gained next to nothing: SSIM 0.9986 -> 0.9987, PSNR +0.1 dB, for a 38 KB key
    frame. Its key frame also read as motion to the battery saver's switch, which waits for a still
    moment.
- **StreamOS v0.7.10**, stable feed (build 47644478776; robot run 47646912857 confirmed it from v0.7.0 and v0.7.5):
  - The backlight is found when it comes late: lamina-power looks again every second for 30 s and
    at each brightness key. On the ThinkPad, v0.7.9 started before amdgpu_bl0 existed.
  - Full quality: the ceiling is 20 Mbps at 1080p60, scaled by pixels and frame rate. With nothing
    remembered, the start is the line check's budget (70 % of what came down on a good line).
  - A clean line with live bitrate doubles every 3 s until the first sign of queueing.
  - Each network's remembered rate is forgotten once.
  - The stream is BT.709 full range (it was BT.601 limited).
  - The battery saver shows on screen.
  - The system page's CPU reading is fixed, and it says "PC stats need Lamina Host 0.2.2" on older
    hosts.
- **StreamOS v0.7.9**: Wi-Fi scans are not taken for a clogged line. The access point lock is kept
  and set again. Lost frames hold the last good picture. Touchscreens send real touch. Updates start
  with the lid closed. Diagnostics carry earlier boots. The extras merge after the screen.
- **StreamOS v0.7.8**: auto zoom, PCs found in about 4 s, the lag meter's system page.
- **Lamina Host 0.2.2**, host-stable: zoom and /v1/stats. Its programs in the user's session start
  without the "app starting" pointer (which had left the pointer drawn into every frame).

## Findings of the last round

- **"Stuck around 30 fps"** on the ThinkPad was its battery saver: under 20 % on battery the
  stream is capped at 30 fps and 5 Mbps (v0.7.9 boot 3f3c59ee: 54 fps until the saver came on at
  642 s, then 28). It was not the PC. From v0.7.10 the saver says so on screen.
- **The gold outline around Chrome on the PC** is not found. CI cannot reproduce it: its Sunshine
  captures with Desktop Duplication. The PC's own Sunshine log can only be read by an administrator.
  A Windows.Graphics.Capture border around one window points to some program capturing that window.
  No Lamina Host 0.2.3 was made.
- **H.264 vs HEVC 4:2:0**, 1080p60, synthetic content, software encoders (run 47641997574):

  | content | rate | H.264 VMAF | HEVC VMAF | decode ms/frame (4 threads) H.264 / HEVC |
  |---|---|---|---|---|
  | desktop | 5 Mbps | 98.1 | 98.3 | 0.6 / 1.0 |
  | desktop | 20 Mbps | 98.6 | 98.6 | 0.7 / 1.1 |
  | video | 5 Mbps | 24.2 | 58.2 | 0.9 / 1.7 |
  | video | 10 Mbps | 62.3 | 69.4 | 1.2 / 2.1 |
  | video | 20 Mbps | 79.6 | 79.6 | 1.7 / 2.8 |

  A key frame after a loss costs about 17-21 ms of line time for both codecs, and quality is back
  in 0-14 frames. HEVC wins only for motion on weak lines (10 Mbps or less). At v0.7.10's 20 Mbps
  ceiling, and on desktop content, the two are equal. So v0.7.11 (HEVC) was not made: H.264 stays.

## Pending

0. **CI (Windows, software encoder) at 1920x1200@75**: v0.7.11's main session ran at 19 fps, with
   the Lamina converting most of each frame (43-46 ms). The likely cause is the software encoder
   still refining at v0.7.10's higher ceiling (27.7 Mbps at that mode), since frame 1 converted in
   14.5 ms. The ThinkPad on v0.7.10 against the owner's NVENC PC: 54 fps, 1.2 ms per frame.
1. **HEVC for weak lines**: worth it only when the line holds under 10 Mbps. The client would need
   to advertise HEVC with H.264 as the fallback; HEVC decode is about 1-3 ms per frame in software
   here, and VCN2 / RK3576 decode it in hardware.
2. **Adaptive FEC**: needs a Sunshine patch (a Lamina Host release).
3. **Cloud PC zoom on Linux.** The Cloud PC runs its previous hostlink (no zoom). The zoom build is
   beside it on ai (`lamina-hostlink-v07.zoom-0.7.8`). Measure the stream with it first.
4. **Present-latency latching**: off by default (engine 0027). It needs a kernel with vkms in CI,
   or the ThinkPad's present_p50/p95.
5. **Boot time.** Still to cut: the base's kernel and initrd (3.6 s before the layer), the Wi-Fi
   first scan (3.4 s), DHCP (2.1 s), and Sunshine's /launch (3.1 s, its encoder probe).
6. **The gold outline** (above): read the PC's Sunshine log as an administrator, or let Lamina Host
   report its capture method in /v1/capture.
7. **System page CI test**: the page open against an old host, cpu_pct < 30 % (the fix shipped
   without its own test).

## Branches

- `v0.7` = `v079`: the release branch, v0.7.10.
- `measure/codecs`: the codec measurement workflow (CI only, nothing shipped).
- `host022` (merged into v0.7) and `host022e` (not needed): Lamina Host 0.2.2's hostlink work.
- `host-installer`: Lamina Host 0.2.2. `feat/robot`: the robot.
- CI: stock Sunshine fails feat.yml's stale-control-packet check, as it always has (Lamina Host
  passes it).
