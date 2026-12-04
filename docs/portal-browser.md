# The hotel/cafe login page's browser

`lamina-portal` finds a Wi-Fi login page (a captive portal) and shows it. It does this only when
needed, in its own sandbox (the user `lamina-portal`, its own session on tty2, nftables keeping it
away from Lamina Link and the PC). The browser it uses is ours: a **minimal WPE WebKit** build plus
**`lamina-portal-wpe`**, a ~170-line launcher (`portal/lamina-portal-wpe.c`).

**Why this browser:**
- Real login pages need JavaScript, forms, cookies and redirect chains, so a full engine is
  needed.
- Debian's WebKit packages add 250–350 MB to the image: media, speech, image codecs and GTK.
- This build keeps the engine and leaves those out. Its measured size is in the CI run of
  `.github/workflows/wpe.yml` (artifact `lamina-portal-wpe-<arch>`, file `size.txt`).

**What it is:**
- WPE WebKit, pinned to a stable release: version and SHA-256 at the top of
  `portal/build_wpe.sh` and as the workflow defaults.
- It draws on the screen through WebKit's own DRM platform: no compositor, no GTK.
- **Left out:**
  - video/audio (GStreamer), WebRTC, WebCodecs, WebGL, WebXR, gamepads;
  - speech synthesis, AVIF, JPEG XL, colour management, WOFF2, XSLT, PDF.js;
  - spell checking, accessibility (ATK), WebDriver, the remote inspector;
  - the Wayland, headless and legacy (libwpe) platforms, the GPU process, docs, introspection.
- **Kept:**
  - HTML, CSS, JavaScript (with its JIT), forms, cookies, TLS, fonts;
  - WebKit's bubblewrap sandbox for web content.
- **The launcher:**
  - one full-screen view and an ephemeral session (nothing is kept);
  - no downloads, no new windows, http(s) only;
  - the approved frame, drawn by a user script in its own script world and closed shadow root;
  - Esc closes it.
- **Its own slim ICU** (ICU 76.1, `portal/icu-filter.json`: English locales, no CJK/Thai dictionaries,
  legacy converters, character names or transliteration), with libxml2 and HarfBuzz built against
  it. Debian's libicu76 alone is 37.5 MB, and Debian's libxml2 and HarfBuzz would pull it in. All
  three sit in `/opt/lamina-portal/lib`. Their versions and SHA-256 are pinned in
  `portal/build_wpe.sh`.
- **Installed as** `/opt/lamina-portal`: `lib/`, `libexec/`, and `bin/lamina-portal-wpe`, which
  `lamina-portal-kiosk.service` starts.
- **Needs from Debian** (beyond the StreamOS base): `libsoup-3.0-0` (0.7 MB), and the programs of
  WebKit's sandbox, `bubblewrap` (`/usr/bin/bwrap`) and `xdg-dbus-proxy`. Without bwrap the browser
  stops at once (CI run 18). `guest/packages-portal-wpe.txt` lists them; `provision.sh` fails the
  image build if a WPE library or bwrap is missing.

## Measured size (wpe.yml run 47374947185, 4 Dec 2026)

| | amd64 | arm64 |
|---|---|---|
| `/opt/lamina-portal` | 89.2 MB | 90.1 MB |
| of which WebKit | | 75.2 MB |
| of which ICU (data 3.2 MB), libxml2, HarfBuzz | | 11.2 MB |
| download (`.tar.xz`) | 25.2 MB | 22.7 MB |
| Debian packages the base lacks | 0.7 MB + sandbox programs | same |

About 91 MB in all. With Debian's own ICU (the build before) it was about 117 MB: 78.7 MB of
files plus 38.2 MB of packages, nearly all libicu76. "The base lacks" is measured by resolving
`guest/packages.txt` (without the firmware packages, which are in Debian's non-free-firmware
section) in a clean Debian trixie and comparing.

## A WebKit security release: rebuild

WebKit's security advisories (WSA) are listed at https://webkitgtk.org/security.html and
https://wpewebkit.org/security/. When one lists a fixed version:

1. Pick the new stable release from https://wpewebkit.org/releases/. It is a
   `wpewebkit-2.<even>.<n>.tar.xz`; odd minor numbers are development releases. Take its SHA-256
   from the `.sums` file next to it.
2. Run the workflow once (GitHub: Actions → wpe → Run workflow, or):
   ```
   gh workflow run wpe.yml -R rar-file/lamina-streamos -f version=2.54.5 -f sha256=<sha256>
   ```
   It builds amd64 and arm64. The first build of a new version takes hours; ccache makes later
   rebuilds of the same version shorter.
3. Put the artifacts `lamina-portal-wpe-amd64` / `-arm64` into the base image (they are base
   content, not the updatable layer), and update the pinned defaults in `portal/build_wpe.sh` and
   `wpe.yml` to the new version.

The build configuration lives only in `portal/build_wpe.sh`. If a new WebKit release renames an
option, CMake says so at the configure step.
