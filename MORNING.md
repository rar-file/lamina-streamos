# Where StreamOS and Lamina Host stand (6 Dec 2026)

Software work is stopped by the owner's decision after StreamOS v0.7.9. Nothing is running.

## Shipped

- **StreamOS v0.7.9**, stable feed (build 47593922674): Wi-Fi scans are no longer taken for a clogged line, and
  remembered ceilings climb back. The access point lock is kept over restarts and set again
  whenever it is missing. A lost frame holds the last good picture until a clean key frame. A
  touchscreen sends real touch. Updates start with the lid closed. The feed is checked after a wake.
  Diagnostics carry the earlier boots that never reached the feed. The extras merge after the screen.
- **StreamOS v0.7.8**: auto zoom, PCs found in about 4 s, the lag meter's system page.
- **Lamina Host 0.2.2**, host-stable: zoom for the Lamina's panel and /v1/stats. Its programs in the
  user's session start without the "app starting" pointer, which had left the pointer drawn into
  every frame (17-36 fps; now 52 fps at 150 %).

## Pending

1. **System page and old hosts.** The cpu_pct of 100 % seen with the system page open is a
   measuring fault, not a busy loop: the 5 s stats line measured the microseconds just after the
   page's own CPU reading in the same thread. On the ThinkPad the whole laptop stayed at 2-5 %. The
   fix is drafted, not built and not tested: the engine work tree's local branch `v0710`, commit
   42613f7, not pushed anywhere. It gives each caller its own window, asks a PC without /v1/stats
   every 30 s and shows "PC stats need Lamina Host 0.2.2". Still to do: a CI test with the page open
   against an old host, asserting cpu_pct < 30 %.
2. **Adaptive FEC**: needs a Sunshine patch, in Lamina Host 0.2.3.
3. **Cloud PC zoom on Linux.** The Cloud PC runs its previous hostlink (no zoom). The zoom build is
   kept beside it on ai (`lamina-hostlink-v07.zoom-0.7.8`). Measure the stream with res.sh zoom
   before using it again.
4. **Present-latency latching**: off by default (engine 0027). It needs a kernel with vkms in CI,
   or the ThinkPad's present_p50/p95 from diagnostics.
5. **Boot time.** The extras no longer delay the screen. The targets (screen <= 4 s, Wi-Fi <= 3 s
   after it, streaming <= 2 s after the PC is found) still need: the base's kernel and initrd (3.6 s
   before the layer), the Wi-Fi first scan (3.4 s) and DHCP (2.1 s), and Sunshine's /launch (3.1 s,
   encoder probe; now marked as "the PC started the session in N ms").
6. **First-boot PC pick** (fixed in v0.7.9, engine 0036, test 11): with one PC online,
   Ctrl+Alt+Shift+N re-picked it as "next". Now it says "no other PC online, staying", and the
   first pick waits for Lamina Link's list. Worth watching on the ThinkPad's first boots.
7. **Codec measurement**, not started: H.264/HEVC/AV1 at 3/6/10 Mbps 1080p60 (VMAF/SSIM, decode
   ms), HEVC 4:4:4 vs 4:2:0, IDR vs RFI under 2-6 % loss bursts. Synthetic content only.

## Branches

- `v0.7` = `v079`: the release branch, v0.7.9.
- `host022` and `host022e`: Lamina Host 0.2.2's hostlink work. `host022` is merged into v0.7;
  `host022e` (zoom off on Windows) was not needed.
- `host-installer`: Lamina Host 0.2.2 (ci.env on v0.7). `feat/robot`: the robot.
- CI: the stock-Sunshine stale control packet check fails in feat.yml as it did before v0.7.9 (Lamina
  Host passes it).
