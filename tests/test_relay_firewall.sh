#!/bin/bash
# UFW follows the receive files; relay peers reach the Fail2ban and guard exclusions.
set -euo pipefail
source "$(dirname "$0")/../assets/firewall.sh"
t=$(mktemp -d)
trap 'rm -rf -- "$t"' EXIT
NFT_RELAY=$t/nft RELAY_STREAM=$t/stream RELAY_PEERS=$t/peers RELAY_JAIL=$t/jail.d/relay.local TUNNEL_KEYS=$t/keys
mkdir -p "$NFT_RELAY" "$RELAY_STREAM" "$t/jail.d"
systemctl() {
    [[ $* == *3x-ui-guard.service ]] || return 1
    case $1 in
        is-active) [[ -f $t/active ]] ;;
        is-enabled) [[ -f $t/enabled ]] ;;
        start|restart) touch "$t/active"; echo "$1" >> "$t/reloads" ;;
    esac
}
fail2ban-client() { echo "$*" >> "$t/f2b"; }
# UFW rules as "PORT TAG" lines.
ufw() {
    case $1 in
        show) sed -E "s/^([^ ]+) (.*)$/ufw allow \1 comment '\2'/" "$t/ufw" ;;
        allow) echo "$2 $4" >> "$t/ufw" ;;
        status) awk '{printf "[%2d] %s ALLOW IN Anywhere # %s\n", NR, $1, $2}' "$t/ufw" ;;
        --force) sed -i "${3}d" "$t/ufw" ;;
    esac
}

printf '2096/udp xa-panel-hy2-2096\n1111/tcp xa-receive-tcp-1111\n22/tcp ssh\n' > "$t/ufw"
receive_udp_nft_rule 30000 203.0.113.7 2096 "$NFT_RELAY/receive-udp-30000.nft"
receive_udp_nft_rule 30001 203.0.113.8 5555 "$NFT_RELAY/receive-udp-30001.nft"
receive_nft_rule udp 4444 203.0.113.9 "$NFT_RELAY/receive-udp-4444.nft"
receive_nft_rule tcp 2443 203.0.113.7 "$NFT_RELAY/receive-tcp-2443.nft"
grep -qx 'add rule inet xa_relay prerouting iifname != "lo" ip saddr 203.0.113.7 udp dport 30000 counter redirect to :2096' \
    "$NFT_RELAY/receive-udp-30000.nft"
sync_receive_ufw
# The receive port itself stays closed; the inbound port opens once; stale tags go.
[[ $(sort "$t/ufw") == "$(printf '%s\n' '2096/udp xa-panel-hy2-2096' '22/tcp ssh' '2443/tcp xa-receive-tcp-2443' \
    '4444/udp xa-receive-udp-4444' '5555/udp xa-receive-hy2-5555' | sort)" ]]

printf 'restrict,port-forwarding,permitlisten="20443",from="198.51.100.5" ssh-ed25519 AAAA xa-tunnel-20443\n' > "$TUNNEL_KEYS"
touch "$t/enabled"
sync_relay_peers
[[ $(cat "$t/reloads") == start ]]
[[ $(cat "$RELAY_PEERS") == "$(printf '%s\n' 198.51.100.5 203.0.113.7 203.0.113.8 203.0.113.9)" ]]
grep -qx 'ignoreip = %(known/ignoreip)s 203.0.113.7 203.0.113.8 203.0.113.9' "$RELAY_JAIL"
grep -qx 'ignoreip = %(known/ignoreip)s 198.51.100.5' "$RELAY_JAIL"
[[ $(grep -c '^\[' "$RELAY_JAIL") == 2 ]]
grep -qx -- '-t' "$t/f2b"

# Stock jail.conf sets no ignoreip, and fail2ban rejects %(known/ignoreip)s then.
fail2ban-client() { echo "$*" >> "$t/f2b"; [[ $1 != -t ]] || ! grep -q known/ "$RELAY_JAIL"; }
rm -f "$RELAY_JAIL"
sync_relay_peers
grep -qx 'ignoreip = 127.0.0.1/8 ::1 203.0.113.7 203.0.113.8 203.0.113.9' "$RELAY_JAIL"
sync_relay_peers
[[ $(grep -c -- '^-t$' "$t/f2b") == 3 ]]

# Old one-line-per-port keys migrate; one key with two ports and two IPs stays one line.
TUNNEL_LIST=$t/list
tunnel_list > "$t/l"
[[ $(cat "$t/l") == '20443 198.51.100.5 ssh-ed25519 AAAA' ]]
printf '20444 198.51.100.6 ssh-ed25519 AAAA\n20500 198.51.100.7 ssh-ed25519 BBBB\n' >> "$t/l"
tunnel_keys_from_list "$t/l" > "$TUNNEL_KEYS"
[[ $(cat "$TUNNEL_KEYS") == "$(printf '%s\n' \
    'restrict,port-forwarding,permitlisten="20443",permitlisten="20444",from="198.51.100.5,198.51.100.6" ssh-ed25519 AAAA xa-tunnel' \
    'restrict,port-forwarding,permitlisten="20500",from="198.51.100.7" ssh-ed25519 BBBB xa-tunnel')" ]]
[[ $(relay_tunnel_peers | sort | tr '\n' ' ') == '198.51.100.5 198.51.100.6 198.51.100.7 ' ]]

rm -f "$NFT_RELAY"/receive-*.nft "$TUNNEL_KEYS"
[[ $(cat "$t/reloads") == start ]]
file=$NFT_RELAY/receive-tcp-18443.nft
receive_nft_rule tcp 18443 2001:db8::1 "$file"
grep -Fq 'tcp dport 18443 ip6 saddr != 2001:db8::1 counter drop' "$file"
grep -Fq 'meta nfproto ipv4 tcp dport 18443 counter drop' "$file"
sync_relay_peers
grep -Fxq '2001:db8::1' "$RELAY_PEERS"
rm -f -- "$file"
sync_relay_peers
[[ ! -e $RELAY_PEERS && ! -e $RELAY_JAIL ]]
[[ $(cat "$t/reloads") == $'start\nrestart\nrestart' ]]
rm "$t/enabled" "$t/active"
sync_relay_peers
[[ ! -f $t/active ]]

# Shared listeners must survive removal of either service, without taking user rules.
ufw() {
    case $1 in
        show) cat "$t/shared" ;;
        allow) echo "ufw allow $2 comment '$4'" > "$t/shared" ;;
        *) return 1 ;;
    esac
}
for pair in '443 xa-edge-443' '80 xa-edge-acme'; do
    read -r port edge <<< "$pair"
    echo "ufw allow $port/tcp comment '$edge'" > "$t/shared"
    allow_port "$port/tcp" "xa-panel-web-$port"
    grep -Fxq "ufw allow $port/tcp comment 'xa-panel-web-$port'" "$t/shared"
    allow_port "$port/tcp" "$edge"
    grep -Fxq "ufw allow $port/tcp comment '$edge'" "$t/shared"
    echo "ufw allow $port/tcp comment 'custom'" > "$t/shared"
    allow_port "$port/tcp" "$edge"
    grep -Fxq "ufw allow $port/tcp comment 'custom'" "$t/shared"
done
echo ok
