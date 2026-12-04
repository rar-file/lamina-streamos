Lamina Host (prototype 0.1.0)
=============================

Streams this PC to your Lamina, from anywhere, through Lamina Link (your own private network).

Install:   right-click install.ps1 > Run with PowerShell (Windows asks for permission once).
           It needs the Lamina Link key file you were given:  install.ps1 -LinkKeyFile <file>
Uninstall: Settings > Apps > Lamina Host > Uninstall (or run uninstall.ps1).

What it adds:
 - Service "Lamina Host": the streaming host (Sunshine with Lamina's patches). It runs from boot,
   so the lock screen and Windows' permission prompts can be streamed too.
 - Service "Lamina Link": this PC's node on Lamina Link. Only your Laminas can reach it.
   It also locks this PC when you close your Lamina's lid, or when a Lamina that was streaming
   has been gone for 20 seconds (so nobody walks up to an unlocked PC). To turn that off, add
   -lock-on-leave=false to the "Lamina Link" service's command line.
 - A virtual display. While a Lamina streams, it is the PC's only screen, at the Lamina's own size
   (16:10, no black bars). Your monitor can be off, and it comes back when the stream ends.
 - Pairing a new Lamina: a window on this PC's screen asks you to tap the squares the Lamina
   shows. The 4-digit PIN still works (Ctrl+Alt+Shift+P on the Lamina).
 - Service "Lamina Cam" (Windows 11): your Lamina's camera shows up as a camera called "Lamina Cam"
   in Teams, Zoom or the browser. It is on only while an app is using it (the camera's own light
   shows it). Windows' camera privacy setting must allow desktop apps to use cameras.

Files: C:\Program Files\Lamina Host (programs), C:\ProgramData\Lamina Host (keys, logs; admins only),
C:\VirtualDisplayDriver (the virtual display's settings).
