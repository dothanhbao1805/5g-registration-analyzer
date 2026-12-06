#!/bin/bash
# Bật forwarding + NAT cho dải IP của UE
sysctl -w net.ipv4.ip_forward=1
iptables -t nat -C POSTROUTING -s 10.45.0.0/16 ! -o ogstun -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -s 10.45.0.0/16 ! -o ogstun -j MASQUERADE

# UERANSIM cần file này (Ubuntu 26.04 không tạo sẵn)
mkdir -p /etc/iproute2
[ -f /etc/iproute2/rt_tables ] || printf '255\tlocal\n254\tmain\n253\tdefault\n0\tunspec\n' > /etc/iproute2/rt_tables

# Network namespace riêng cho UE (tránh Linux coi IP của UE là địa chỉ local)
ip netns add ue1 2>/dev/null
ip link add veth-h type veth peer name veth-ue 2>/dev/null
ip link set veth-ue netns ue1 2>/dev/null
ip addr add 10.10.0.1/24 dev veth-h 2>/dev/null
ip link set veth-h up
ip netns exec ue1 ip addr add 10.10.0.2/24 dev veth-ue 2>/dev/null
ip netns exec ue1 ip link set veth-ue up
ip netns exec ue1 ip link set lo up

systemctl restart 'open5gs-*'
