#!/bin/sh
# lan_test_root.sh: cloud PC test only (fw_cfg, run as root by lamina-override.service before
# NetworkManager; never part of the image). The test VM's second network card sits on a LAN shared
# with the cloud PC VM (a QEMU socket network), like two machines in one data centre, so Lamina
# Link can go direct instead of through a relay.
mkdir -p /run/NetworkManager/system-connections
cat > /run/NetworkManager/system-connections/lamina-lan.nmconnection <<'EOF'
[connection]
id=lamina-lan
type=ethernet
[ethernet]
mac-address=52:54:00:77:00:20
[ipv4]
method=manual
address1=192.168.77.20/24
never-default=true
[ipv6]
method=disabled
EOF
chmod 0600 /run/NetworkManager/system-connections/lamina-lan.nmconnection
true
