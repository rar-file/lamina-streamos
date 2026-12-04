#!/bin/bash
# e2e_netns.sh: a network namespace for the end-to-end test VM, so network trouble (tc netem) is
# put on the VM's own link only, never on the runner's connection.
#   runner (NAT) <-> veth-h 10.200.0.1 | veth-n 10.200.0.2 (netns "lam") <-> QEMU user-net <-> VM
# Trouble for the stream (PC -> VM) goes on veth-h's egress: no IFB needed.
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
mkdir -p /etc/netns/"$NS"
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/netns/"$NS"/resolv.conf
modprobe sch_netem || true
modprobe sch_tbf || true
# netem and tbf must work here, or the test means nothing
tc qdisc replace dev veth-h root netem delay 1ms && tc qdisc del dev veth-h root
tc qdisc replace dev veth-h root tbf rate 6mbit burst 32kb latency 400ms && tc qdisc del dev veth-h root
# (no ping: Azure runners drop outbound ICMP) DNS and HTTPS out of the namespace must work
ip netns exec "$NS" getent hosts lamina-link.rar.md
ip netns exec "$NS" curl -sS -m 15 -o /dev/null -w 'lamina-link: HTTP %{http_code}
' https://lamina-link.rar.md/health
echo "netns $NS ready (WAN $WAN)"
