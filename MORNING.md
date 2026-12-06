# Where StreamOS and Lamina Host stand (6 Dec 2026, late)

Software work is stopped after StreamOS v0.7.13 and Lamina Host 0.2.5, one combined update the
owner approved. Nothing is running.

## Shipped

- **StreamOS v0.7.13** (stable; build 47707557250, all 18 test boots green; green again in
  47708320781 with test 16's race fixed; robot run 47710475460 confirmed it from v0.7.0 and
  v0.7.5):
  - **Waking from the lid is fast again.** On the ThinkPad it took 13 s (boot d88f3aa3, v0.7.11
    against Host 0.2.4). The first /resume after the wake timed out on the Lamina (1 s, via DERP)
    but still reached the PC. Sunshine keeps the FIRST pending launch for 10 s, so every retry,
    each with a new key, failed its RTSP replies ("Failed to decrypt RTSP response") until that
    launch expired. The cached DESCRIBE was not the cause: the 4th try reused it and worked.
    Fixes:
    - The wake's retries keep the first try's launch key (engine 0042; this works with any host).
    - A full RTSP handshake after a sleep.
    - A failed quick reconnect does the full handshake at once.
    - Lamina Host 0.2.5 lets a newer launch replace a pending one (Sunshine patch 0008; Linux 0006).

    CI (features runs 47706273793 and 47708983672; the Lamina Host leg all green in the second):
    the wake's first /resume reply is made lost after the PC has taken it. With the stock PC (same
    key) and with Lamina Host (a new key), the picture came 101-162 ms after the PC's answer, with
    no decrypt failures in any cycle. Wake to picture: 0.6-3.8 s. The slow ones were wakes whose
    first try timed out by itself (2 to 5 tries).
  - **Power key**: a short press sleeps, the same way as the lid. Held for 4 s it powers off.
    - logind's power key handling is inhibited; lamina-power watches every device with KEY_POWER.
    - A power-key sleep sets no update alarm.
    - Test 16 presses both: QEMU's ACPI button, and a uinput key held for 5 s.
    - The ThinkPad's log does have its lid: "Lid Switch" on event6, watched by lamina-power. A lid
      sleep of 26 s woke at 414.5 s, so the lid path works there.
  - **The quiet-screen cap** (10 Mbps) is lifted from the input path itself. The first key, mouse
    or touch after 3 s without any asks the PC for the full rate BEFORE that input is sent (engine
    0043). Before, the stream loop did it up to 100 ms later. A big frame still lifts it too.
  - **Live updates**: a ready version starts without a restart once the Lamina has been idle for
    60 s and awake. Idle means no stream, and no key, mouse or touch.
    - How it works: lamina-live-switch stops our services, mounts the new layer read-only, runs
      layer-boot, and starts the services again. The base's lamina-guard then decides, as at a
      restart. A version that fails goes back by a restart, the proven way.
    - It never runs while streaming or asleep. With the lid closed, the restart way is unchanged.
    - CI test 18: v.1 switched live in 1390 ms and was confirmed 17 s later with no restart. The
      broken v.2 switched in 1653 ms, failed its check, restarted back onto v.1 and was skipped.
    - The first real live switch will be v0.7.13 -> v0.7.14 (v0.7.13 itself arrives by a restart).
  - **Sound levels**: Master, PCM, Front, Speaker, Headphone (and Bass Speaker) go to 90 % as
    heard (amixer -M), unmuted.
    - They are set again 10 s later, because alsa-restore can put a stored low level back.
    - The log has the levels before and after ("audio: mixer on CARD: before: ...; after: ...").
      The ThinkPad's next log will show what its levels were.
    - Auto-Mute is left alone, and the volume keys still go to the PC.
- **Lamina Host 0.2.5** (host-stable; installer CI 47707426971):
  - **Logs without an administrator**: `C:\ProgramData\Lamina Host\logs-public\sunshine.log` and
    `hostlink.log`.
    - Each holds the last 1 MB, copied every 30 s.
    - Every line that could carry a secret is left out: PIN as a word, password, credential,
      secret, token, auth, key, cert, salt, challenge, signature, cookie, bearer.
    - Users can read the folder. They can also list the Lamina Host folder itself, but nothing
      else in it.
    - CI checks both files, the filter, that the Sunshine password is absent, and the access.
  - **Wake**: a newer launch replaces a pending one (patch 0008, above).
  - **The lock screen's gap, measured only** (patch 0009). Sunshine logs "capture re-acquired in
    N ms (input desktop: Winlogon)" and "picture gap after the capture restart: N ms". Lock the PC
    once, then read logs-public.

## Not done in v0.7.13

- **Capture across the secure desktop (lock screen) without a freeze** is unchanged. A desktop
  switch makes Sunshine drop the display, enumerate the displays again, duplicate the output again
  (sleeping 200 ms between failures) and restart the encoder. Keeping both desktops ready would
  mean a second duplication per desktop, and CI has no lock screen to exercise that. 0.2.5
  measures the gap first.
- **No cap on the lock screen, strictly.** After a capture restart the PC's encoder starts again
  at the session's full rate. The first input after a pause lifts the cap before it is sent, and a
  big frame lifts it too. But after 3 s of a still lock screen the Lamina caps again. A strict rule
  needs the PC to say which desktop it shows, which is a new Lamina Host message.
- **CI, stock Sunshine**: feat.yml's stock leg fails its stale-packet check, as it always has. Once
  (run 47706273793) it also lost its stream 15 s after switching back from 4G ("Connection
  terminated -1"), which is the same stale-control weakness. Once (47708983672) ModemManager was
  inactive in its portal step. Lamina Host passes all three.

## Shipped before


- **StreamOS v0.7.12** (stable; build 47697853205, robot run 47700448015 confirmed it from v0.7.0 and v0.7.5):
  - HEVC when the PC can encode it (software decode; H.264 otherwise).
  - A quiet screen is capped at 10 Mbps: after 3 s under 2.5 Mbps used, lifted at the first big
    frame. Needs Lamina Host's live bitrate.
  - The climb aims at 80 % of the line (the line check's measured download, else the learned
    ceiling), with no doubling above 70 % of it.
- **Lamina Host 0.2.4** (host-stable; installer CI 47700412081):
  - NVENC rate control is VBR capped at the bitrate, with the same one-frame VBV, instead of CBR.
    H.264 CBR padded a typing screen to the full 20 Mbps (GTX 1660 Super: 20000 kbps CBR vs 117 kbps
    VBR; motion 18.8 Mbps VBR; no slower to encode). Sunshine patch 0007; LAMINA_NVENC_CBR=1 brings
    CBR back. The software encoder (libx264) never padded (199 kbps).
  - Lamina Link maps no router port any more. The PC had two direct addresses (the mapped port and
    the NAT's own), and the ThinkPad's path flipped between them at 516, 707, 807 and 847 s. Those
    flips were the "restarts": lamina-link logs each path change; it did not restart.
  - HEVC is advertised whenever the PC's encoder has it (Sunshine's default, unchanged).
- **CI**: the test boots run as parallel jobs after one build job (a run-only cache hands the image
  over). The engine, Lamina Link and the downloads are cached by their sources. A full round took
  26 min the first time and 24 min for v0.7.12 (build 9-11 min; test 11, the PC switcher, is the
  long pole at 15 min).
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

- **Lock screen**: a strict "no cap while the PC shows the secure desktop" (Lamina Host tells the
  Lamina which desktop it shows), then capture across the switch without a freeze, once 0.2.5's
  gap numbers are in from a real lock.
- **The ThinkPad's sound**: read its next log's "audio: mixer" line. If the levels were already
  high, look at the codec's pins (hda-verb) or the speaker amp, not the mixer.

- **Keep the last good direct path during a re-handshake** instead of detouring via DERP. This needs
  a change inside Tailscale's magicsock (link/patches); not done. The flips that caused most
  re-handshakes are gone with the port mapping.
- **Test 11** could split into its sub-scenarios to bring a full CI round under 20 min.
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

- `v0.7` = `v079`: the release branch, v0.7.13.
- `measure/codecs`: the codec measurement workflow (CI only, nothing shipped).
- `host022` (merged into v0.7) and `host022e` (not needed): Lamina Host 0.2.2's hostlink work.
- `host-installer`: Lamina Host 0.2.5. `lamina-host`: its Sunshine build (patches 0001-0009). `feat/robot`: the robot.
- CI: stock Sunshine fails feat.yml's stale-control-packet check, as it always has (Lamina Host
  passes it).
