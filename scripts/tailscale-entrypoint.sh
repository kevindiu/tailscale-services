#!/bin/sh
set -eu

# Enforce per-UID egress restrictions inside tailscale's shared network namespace
# so co-located services that need no public internet cannot leak via eth0.
#   UID 10001 (rustdesk-hbbs / rustdesk-hbbr): loopback + tailscale0 only
#   UID 10002 (caddy): loopback + RFC1918 Docker bridges only
#   UID 10003 (adguardhome): loopback + tailscale0 + fixed DNS upstreams + egress-guard:3128

apply_rustdesk_rules() {
  cmd="$1"
  chain="RUSTDESK_EGRESS"
  "$cmd" -N "$chain" 2>/dev/null || true
  "$cmd" -F "$chain"
  "$cmd" -A "$chain" -o lo -j RETURN
  "$cmd" -A "$chain" -o tailscale0 -j RETURN
  "$cmd" -A "$chain" -j REJECT
  "$cmd" -C OUTPUT -m owner --uid-owner 10001 -j "$chain" 2>/dev/null \
    || "$cmd" -A OUTPUT -m owner --uid-owner 10001 -j "$chain"
}

apply_caddy_v4_rules() {
  chain="CADDY_EGRESS"
  iptables -N "$chain" 2>/dev/null || true
  iptables -F "$chain"
  iptables -A "$chain" -o lo -j RETURN
  iptables -A "$chain" -d 10.0.0.0/8 -j RETURN
  iptables -A "$chain" -d 172.16.0.0/12 -j RETURN
  iptables -A "$chain" -d 192.168.0.0/16 -j RETURN
  iptables -A "$chain" -j REJECT
  iptables -C OUTPUT -m owner --uid-owner 10002 -j "$chain" 2>/dev/null \
    || iptables -A OUTPUT -m owner --uid-owner 10002 -j "$chain"
}

apply_caddy_v6_rules() {
  chain="CADDY_EGRESS"
  ip6tables -N "$chain" 2>/dev/null || true
  ip6tables -F "$chain"
  ip6tables -A "$chain" -o lo -j RETURN
  ip6tables -A "$chain" -d ::1/128 -j RETURN
  ip6tables -A "$chain" -j REJECT
  ip6tables -C OUTPUT -m owner --uid-owner 10002 -j "$chain" 2>/dev/null \
    || ip6tables -A OUTPUT -m owner --uid-owner 10002 -j "$chain"
}

apply_adguard_v4_rules() {
  chain="ADGUARD_EGRESS"
  iptables -N "$chain" 2>/dev/null || true
  iptables -F "$chain"
  iptables -A "$chain" -o lo -j RETURN
  iptables -A "$chain" -o tailscale0 -j RETURN
  # Allow egress-guard proxy on RFC1918 bridges for HTTPS filter-list updates
  for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
    iptables -A "$chain" -d "$net" -p tcp --dport 3128 -j RETURN
  done
  # Allow fixed Quad9 & Cloudflare upstream/bootstrap DNS IPs only
  for ip in 9.9.9.9 9.9.9.10 149.112.112.112 149.112.112.10 1.1.1.1 1.0.0.1 104.16.248.249 104.16.249.249; do
    iptables -A "$chain" -d "$ip" -p udp --dport 53 -j RETURN
    iptables -A "$chain" -d "$ip" -p tcp --dport 53 -j RETURN
    iptables -A "$chain" -d "$ip" -p tcp --dport 443 -j RETURN
    iptables -A "$chain" -d "$ip" -p udp --dport 443 -j RETURN
    iptables -A "$chain" -d "$ip" -p tcp --dport 853 -j RETURN
  done
  iptables -A "$chain" -j REJECT
  iptables -C OUTPUT -m owner --uid-owner 10003 -j "$chain" 2>/dev/null \
    || iptables -A OUTPUT -m owner --uid-owner 10003 -j "$chain"
}

apply_adguard_v6_rules() {
  chain="ADGUARD_EGRESS"
  ip6tables -N "$chain" 2>/dev/null || true
  ip6tables -F "$chain"
  ip6tables -A "$chain" -o lo -j RETURN
  ip6tables -A "$chain" -o tailscale0 -j RETURN
  for ip in 2620:fe::fe 2620:fe::9 2620:fe::10 2620:fe::fe:10 2606:4700:4700::1111 2606:4700:4700::1001 2606:4700::6810:f8f9 2606:4700::6810:f9f9; do
    ip6tables -A "$chain" -d "$ip" -p udp --dport 53 -j RETURN
    ip6tables -A "$chain" -d "$ip" -p tcp --dport 53 -j RETURN
    ip6tables -A "$chain" -d "$ip" -p tcp --dport 443 -j RETURN
    ip6tables -A "$chain" -d "$ip" -p udp --dport 443 -j RETURN
    ip6tables -A "$chain" -d "$ip" -p tcp --dport 853 -j RETURN
  done
  ip6tables -A "$chain" -j REJECT
  ip6tables -C OUTPUT -m owner --uid-owner 10003 -j "$chain" 2>/dev/null \
    || ip6tables -A OUTPUT -m owner --uid-owner 10003 -j "$chain"
}

apply_rustdesk_rules iptables
apply_rustdesk_rules ip6tables
apply_caddy_v4_rules
apply_caddy_v6_rules
apply_adguard_v4_rules
apply_adguard_v6_rules

exec /usr/local/bin/containerboot "$@"
