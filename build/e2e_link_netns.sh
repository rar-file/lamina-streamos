#!/bin/bash
# e2e_link_netns.sh: CI only. A network namespace for the Lamina VM of the Lamina Link end-to-end
# test, so network trouble (tc netem) and blocked UDP (relay only) hit the VM's own line only.
#   runner: Headscale, Sunshine, lamina-hostlink  <->  veth-h 10.200.0.1 | veth-n 10.200.0.2
#   (netns "lam")  <->  QEMU user-net  <->  the Lamina VM (tailscaled, MTU 1280, lamina-stream)
# Trouble for the stream (PC -> Lamina) goes on veth-h's egress. Based on e2e_netns.sh (e2e branch).
set -eux
NS=lam
WAN=$(ip route show default | awk '{print $5; exit}')
ip netns add "$NS"
ip link add veth-h type veth peer name veth-n
ip link set veth-n netns "$NS"
ip addr add 10.200.0.1/24 dev veth-h
ip link set veth-h up
ip netns exec "$NS" ip link set lo up
ip netns exec "$NS" ip addr add 10.200.0.2/24 dev veth-n
ip netns exec "$NS" ip link set veth-n up
ip netns exec "$NS" ip route add default via 10.200.0.1
sysctl -qw net.ipv4.ip_forward=1
iptables -t nat -A POSTROUTING -s 10.200.0.0/24 -o "$WAN" -j MASQUERADE
iptables -I FORWARD 1 -s 10.200.0.0/24 -j ACCEPT
iptables -I FORWARD 1 -d 10.200.0.0/24 -j ACCEPT
# the runner's own firewall (docker) must let the namespace reach Headscale on 10.200.0.1:8080
iptables -I INPUT 1 -i veth-h -j ACCEPT
mkdir -p /etc/netns/"$NS"
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/netns/"$NS"/resolv.conf
modprobe sch_netem || true
# netem must work here, or the loss numbers mean nothing
tc qdisc replace dev veth-h root netem loss 1% && tc qdisc del dev veth-h root
# DNS and HTTPS out of the namespace (Tailscale's public relays, as in production) must work
ip netns exec "$NS" getent hosts controlplane.tailscale.com
ip netns exec "$NS" curl -sS -m 15 -o /dev/null -w 'derp map: HTTP %{http_code}\n' https://controlplane.tailscale.com/derpmap/default
echo "netns $NS ready (WAN $WAN)"
