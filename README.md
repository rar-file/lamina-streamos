# Lamina StreamOS v0

A tiny Debian 13 that boots straight into a full-screen remote-desktop stream of one PC
(Moonlight client, the PC runs Sunshine) and is nothing else: no desktop, no menus, no shell.

- `guest/`: everything baked into the OS (kiosk service, session loop, splash, provisioning).
- `build/`: CI build (Debian 13 generic cloud image + virt-customize), QEMU test boots.
- `.github/workflows/build.yml`: run it with *Run workflow*; the PC address is an input.

Flow on screen: `Connecting to <PC>...` -> first time only `Pairing with <PC>. PIN 1234`
(accept the PIN in Sunshine on the PC) -> the PC's desktop, full screen -> on any drop
`Reconnecting...` and it tries again forever.

The UI is deliberately plain (graphite, the word "lamina", one status line): design not approved yet.
