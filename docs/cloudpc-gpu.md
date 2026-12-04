# Cloud PC on a GPU: what was measured (4 Dec 2026)

Our test cloud PC runs on the `ai` server (a VM with a GeForce GTX 1660 SUPER, driver 595.99.02): a
container with Linux Mint 22.3 + Cinnamon, Sunshine and Lamina Host (`cloudpc/lamina-cloudpc-docker`).
Numbers come from the **robot Lamina** (`.github/workflows/robot.yml`): a StreamOS VM on a GitHub
runner in the US that joins the real Lamina Link and streams the cloud PC at 1920x1080, 60 fps, for
3 minutes, with a moving test picture. From the US, every packet goes through a relay in London,
so only the PC's own time, the frame rate and stability are meaningful here, not the total lag.

## The legal setup (the default image, `lamina-cloudpc:mint22`)

- The desktop draws on the GPU. Xorg runs inside the container with NVIDIA's own X driver: the
  server's driver files, mounted read-only, plus the GPU's device nodes. A virtual monitor is
  "connected" with its own EDID (`make_edid.py`). There is no docker restart and no NVIDIA
  container toolkit.
- Sunshine captures the screen with X11 and encodes with NVENC.

## What the internal cloud PC runs now (owner decision, 4 Dec 2026)

> **The NvFBC variant, by the owner's decision on 4 Dec 2026, for internal use on `ai` only.**
> It is **not** for any sold or commercial service. The commercial path is data-centre GPUs (with
> NVIDIA's licences) or AMD/Intel (open drivers, KMS capture, no datacenter clause).

**Guardrails:**
- The patched library is a copy inside the `lamina-cloudpc:mint22-fbc-experiment` image only. The
  server's driver files stay untouched (`dpkg -V libnvidia-fbc1-595` clean).
- **One command back to the legal image:** `lamina-cloudpc-docker variant 1 legal`. Its counterpart
  is `variant 1 fbc`. The choice is kept in `/opt/lamina-cloudpc/pcs/1/variant`.
- **Automatic fallback when the driver changes:**
  - **The tool:** at every start it compares the server's driver with the version the patched copy
    was made from (`image-fbc/driver-version`). If they differ, it runs the legal image instead
    and writes `/opt/lamina-cloudpc/FBC-FALLBACK.txt`.
  - **The container (e.g. after a reboot):** it compares the kernel driver with its patched copy.
    If they differ, it captures with X11 instead and notes it in
    `/var/lib/lamina-id/fbc-fallback.log`.
  - To use NvFBC again after a driver update: `build-fbc`, then `variant 1 fbc`. This needs a
    published patch-fbc.sh that supports the new driver version.
- **Unchanged:** the screen-size hook (`/v1/mode` and the do/undo commands), the HTTPS watchdog,
  lock on leave (off for this cloud PC) and the robot's pairing all work the same with NvFBC.

## The NvFBC experiment: INTERNAL ONLY

> **Not for any commercial or sold service, and never shipped.** On a GeForce card, NvFBC needs
> NVIDIA's `libnvidia-fbc` patched (the published keylase/nvidia-patch `patch-fbc.sh`, which
> supports 595.99.02). NVIDIA's driver licence forbids modifying its binaries (§2.3) and getting
> around its technical limits (§2.6).
>
> We ran it once on our own box, as the owner decided on 4 Dec 2026, to see the limits:
> - The patch is applied to a **copy** inside a separate image tag,
>   `lamina-cloudpc:mint22-fbc-experiment` (`cloudpc/docker-fbc`, `lamina-cloudpc-docker build-fbc`).
> - The server's driver files are untouched (`dpkg -V` clean).
> - The default image stays the legal one.

## Results (robot, 1920x1080 at 60 fps asked)

| Setup | PC time, capture to sent (median / p95 / max) | fps (median / min) | server CPU | GPU / NVENC |
|---|---|---|---|---|
| Software screen (Xorg dummy), X11 capture (owner's stream, VirtualBox Lamina, UK) | 15.9 / – / 52.7 ms | 59.9 / 34.7 | 1.0–1.3 cores | 10% / 12% |
| **Legal:** NVIDIA Xorg (desktop on the GPU), X11 capture, stock Sunshine | 15.6 / 21.1 / 28.7 ms | 59.8 / 5.8 | ~1.2 cores | 17% / 12% |
| **Legal, the cloud PC's default now:** the same with Lamina Host (CUDA; patches 0001–0004) | 12.9 / 20.7 / 24.1 ms | 60.0 / 31.8 | (as above) | (as above) |
| **Internal experiment:** NVIDIA Xorg, NvFBC (patched copy), stock Sunshine | not reported¹ | 60.0 / 38 | ~0.5 core | 1–2% / 12% |
| **Internal experiment:** NVIDIA Xorg, NvFBC (patched copy), Lamina Host (CUDA, patch 0003) | **3.5 / 9.2 / 13.1 ms** | 60.0 / – | (as above) | (as above) |

- NVENC itself takes 2.1–2.2 ms in every case (nvidia-smi).
- At idle the GPU desktop uses about 2% of a core, 510 MB of RAM and 207 MB of GPU memory.

¹ Stock Sunshine does not timestamp NvFBC frames, so the client shows 0. Lamina Host patch 0003
adds the timestamp. The row below it is Lamina Host built with CUDA (workflow
`lamina-host-linux.yml`). A Lamina Host build without CUDA cannot use NvFBC at all, and its X11 path
converts colours on the CPU: 41 ms.

**What this shows:**
- Drawing the desktop on the GPU did not lower the PC's time on its own: X11 capture reads the
  whole screen back from the GPU for every frame.
- NvFBC removes that readback: half the CPU, and the GPU nearly idle.

## The same on AMD or Intel (a desk estimate; no hardware tested)

| | NVIDIA GeForce (this box) | AMD Radeon (amdgpu + Mesa) | Intel Arc / Flex (i915/xe + Mesa) |
|---|---|---|---|
| Drivers | proprietary; licence forbids datacenter use and hosting (§2.7, §2.8) | open source (GPL/MIT), no datacenter clause | open source (GPL/MIT), no datacenter clause; Flex is a data-centre card |
| Fast capture | NvFBC: GeForce only with a licence-breaking patch | KMS (DMA-BUF, zero copy) | KMS (DMA-BUF, zero copy) |
| Encoder | NVENC, ~2 ms at 1080p60 | VCN through VAAPI, ~3–6 ms | Quick Sync / VAAPI low-power, ~2.5–5 ms |
| Expected PC time | 15.6 ms legal (X11) | ~4–8 ms with KMS + VAAPI | ~3–7 ms with KMS + VAAPI |
| Streams per card at 1080p60 | 8 NVENC sessions (GeForce driver limit) | no fixed session limit; roughly 6–10 per VCN | Arc A380 ~8; Flex 170 ~20–30 (Intel's figures) |

**Caveats:**
- KMS capture needs a KMS output: a virtual connector, an EDID override or a dummy plug.
- In a container it also needs DRM access, and Sunshine needs CAP_SYS_ADMIN for it, which is a
  privilege to weigh.
- A Wayland desktop with screencopy avoids that privilege; Cinnamon is still X11.

For anything sold, the answer is AMD or Intel (or NVIDIA's data-centre cards with their licences),
not GeForce.
