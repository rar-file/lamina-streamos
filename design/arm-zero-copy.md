# Design note: zero-copy video on the RK3576 (build when there is a board)

Status: design only (4 Dec 2026). Nothing here is built yet; today's x86 path stays as it is and
stays the fallback on every machine.

## Why

Today every frame takes this path (measured on the owner's VirtualBox, 1080p60, x86):

    network -> FFmpeg software decode (1.3 ms) -> swscale YUV420 -> XRGB straight into a KMS
    dumb buffer (0.4 ms, changed 16-row bands only) -> page flip on the primary plane (0.9 ms)

On x86 that is cheap. On the RK3576's Cortex-A72 cores the same path would cost, as an estimate
(not measured: no board yet):

- software H.264 decode of a 20 Mbps 1080p frame: roughly 8-15 ms on 4 slice threads, i.e. most
  of two big cores at 60 fps (battery, heat, and a frame-time risk at 120 Hz);
- YUV -> RGB: 3-5 ms per full 1080p frame with NEON, plus 8 MB written per frame into
  write-combined memory: ~500 MB/s of memory traffic at 60 fps for nothing the panel needs.

The RK3576 has a hardware decoder (H.264, H.265, AV1) and a display engine (VOP2) whose
"Cluster" and "Esmart" windows scan NV12 directly. So the frame never needs to touch the CPU.

## The target path

    network -> VPU decode into a DMA-BUF (NV12, or NV15 for 10-bit) -> that buffer is put on a
    VOP2 plane as it is (drmPrimeFDToHandle + drmModeAddFB2WithModifiers) -> atomic commit

No copy, no colour conversion, no CPU time per pixel. Expected: render ~0 ms (today 0.4 ms
x86 / est. 3-5 ms A72), decode on the VPU (typically 2-4 ms for 1080p, to be measured), present
bound by the panel's vblank as today.

## Pieces

1. **Decoder.** Two possible routes; which one depends on the kernel the board ships with.
   - Mainline kernel: the RK3576 decoder is a V4L2 *stateless* (request API) device (rkvdec /
     hantro). FFmpeg needs the v4l2-request hwaccel; it is not in upstream FFmpeg 7.1 but exists
     as maintained patches (used by LibreELEC). Output: AV_PIX_FMT_DRM_PRIME frames.
   - Rockchip BSP kernel: MPP + the ffmpeg-rockchip decoders (h264_rkmpp, hevc_rkmpp,
     av1_rkmpp). Also DRM_PRIME frames, optionally AFBC-compressed.
   Either goes into **our own FFmpeg build** (build/build_me.sh, perf/ffmpeg-min): add the
   patches/decoders and `--enable-v4l2-request --enable-libudev` (or the rkmpp decoders) for the
   arm64 build only. moonlight's ffmpeg.c already tries named decoders in order; add
   "h264_rkmpp"/"hevc_rkmpp" or the hwaccel setup for v4l2-request there (Lamina patch).
2. **Display.** In lm_display.c, next to today's dumb-buffer path:
   - at start, list the CRTC's planes and their formats/modifiers (IN_FORMATS); pick a plane
     that takes NV12 (and the decoder's modifier, e.g. AFBC) for video, and keep the primary
     (XRGB) plane for our own screens;
   - per frame: import the DRM_PRIME frame's fd once (cache by fd/inode), AddFB2WithModifiers,
     atomic commit {video plane: FB_ID, SRC/CRTC rect (letterbox as today)};
   - lifetime: the AVFrame stays referenced until the page-flip event of the *next* commit
     says the buffer left the screen (today's B_PREV rule, per frame instead of per buffer);
   - the lag meter and the pacing label go on the primary/overlay ARGB plane above the video,
     drawn only while shown; the status screens use the primary plane with the video plane off.
   - pacing: unchanged (lm_pacer.c decides when; the commit is just a different call). Async
     flips are a primary-plane feature on most drivers, so Fast mode becomes "next vblank";
     a 120 Hz panel halves that wait.
3. **Software decode on ARM** (VPU driver missing, or a codec it lacks): decode to YUV420P as
   today, copy the planes into an NV12 dumb buffer on the video plane (3 MB/frame instead of a
   conversion writing 8 MB). Still no colour conversion on the CPU.
4. **Fallback:** no YUV plane (every x86 VM: bochs-drm, vmwgfx, virtio-gpu) -> today's XRGB path,
   unchanged.

## Testing before there is a board

- vkms (virtual KMS in the kernel) can expose overlay planes with YUV formats and a writeback
  connector that captures the composed picture: a CI test boot can load vkms, put an NV12 test
  frame on the overlay plane and compare the written-back image with the expected one.
- visl (the kernel's virtual stateless decoder, for testing the V4L2 request API) lets CI exercise
  the v4l2-request plumbing in FFmpeg without a real VPU (it returns dummy frames).
- On the board: the self-test clip (LAMINA_SELFTEST) through the real decode/present path, with
  the 5 s stats (decode, render, present, cpu_pct, rss_mb from patch 0007) against today's path.

## Open questions for the board

- Which kernel (mainline vs Rockchip BSP 6.1) the board support ships; that decides route 1a/1b.
- Whether the VPU output is AFBC by default (bandwidth win; needs a plane that takes it).
- The panel's refresh rates (120 Hz would halve the present wait).
- Whether the VPU decodes 4-slice H.264 with low latency (some decoders hold a frame back:
  measure decode-to-display on the board before deciding codec and slice count).
