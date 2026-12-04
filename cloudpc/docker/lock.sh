#!/bin/bash
# lock.sh (root, called by lamina-hostlink when the Lamina leaves): lock the Cinnamon desktop.
A=$(cat /run/user/1000/dbus-address 2>/dev/null)
exec runuser -u mint -- env DISPLAY=:0 DBUS_SESSION_BUS_ADDRESS="$A" cinnamon-screensaver-command --lock
