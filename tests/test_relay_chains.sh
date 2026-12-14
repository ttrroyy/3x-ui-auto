#!/bin/bash
# Exercise the real prompts and renderers without touching services or host networking.
set -euo pipefail
relay=$(dirname "$0")/../relay.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
stream=$tmp TUNNEL_DIR=$tmp TUNNEL_USER=xa-tunnel
echo 'ssh-ed25519 fixture' > "$tmp/id_ed25519.pub"
source <(sed -n '
    /^die()/,/^\[\[ \$EUID/{ /^\[\[ \$EUID/!p; }
    /^receive_label()/,/^}/p
    /^choose_receive_target()/,/^}/p
    /^public_tunnel()/,/^}/p
    /^tunnel_port_ok()/,/^}/p
    /^edit_receive()/,/^udp_receive_port_ok()/{ /^udp_receive_port_ok()/!p; }
    /^edit_receive_ssh()/,/^}/{
        s|file=/etc/systemd/system/|file=$tmp/|
        p
    }
' "$relay")

ssh_ports() { echo 22; }
tunnel_list() { echo '20443 192.0.2.3 ssh-ed25519 fixture'; }
listener() { :; }
require_packages() { :; }
ipv6_ok() { [[ $1 == 2001:db8::* ]]; }
ipv6_path() {
    if [[ $# == 1 ]]; then echo 2001:db8::2; else echo "$1"; fi
}
ensure_forward_nginx() { :; }
receive_prepare() { nft_file=$tmp/rule; }
receive_nft_rule() { :; }
commit_receive_nft() { :; }
drop_ufw_rules() { :; }
nginx() { echo "# configuration file $file:"; }
systemctl() { :; }
wait_listener() { :; }
ensure_client_ssh_key() { :; }
pubkey_ok() { [[ $1 == 'ssh-ed25519 fixture' ]]; }
tunnel_wait() { :; }

[[ $(receive_label forward 127.0.0.1 20443) == 'локальный адрес 127.0.0.1:20443' ]]
[[ $(receive_label forward se.example.net 2443) == 'следующий VPS se.example.net:2443' ]]
[[ $(receive_label forward 2001:db8::3 2443) == 'следующий VPS [2001:db8::3]:2443' ]]
edge_ssh_add_port_ok 0
ssh_port_ok 22
if receive_port_ok 22; then exit 1; fi
legacy_port= routes= port=10443
if receive_port_ok 20443 2>/dev/null; then exit 1; fi
if tunnel_port_ok 10443 2>/dev/null; then exit 1; fi
tunnel_port_ok 20444

for incoming in tcp tcp6 ssh; do
    for outgoing in tcp tcp6 ssh; do
        case $outgoing in
            tcp) host=192.0.2.3 dest=192.0.2.3:2443 ;;
            tcp6) host=2001:db8::3 dest='[2001:db8::3]:2443' ;;
            ssh) host=127.0.0.1 dest=127.0.0.1:20443 ;;
        esac
        target_port=${dest##*:}
        if [[ $incoming == ssh ]]; then
            printf '192.0.2.1\n20444\n22\n2\n%s\n%s\nssh-ed25519 fixture\n' "$host" "$target_port" |
                edit_receive_ssh add >/dev/null
            unit=$tmp/xa-tunnel-192-0-2-1-20444.service
            grep -Fq -- "-p 22 -R 20444:$dest xa-tunnel@192.0.2.1" "$unit"
            if [[ $outgoing == tcp6 ]] && grep -Fq 'ssh -4 ' "$unit"; then exit 1; fi
            rm "$unit"
        else
            peer=192.0.2.1 bind=0.0.0.0
            if [[ $incoming == tcp6 ]]; then peer=2001:db8::1 bind='[2001:db8::2]'; fi
            printf '18443\n%s\n2\n%s\n%s\n' "$peer" "$host" "$target_port" |
                edit_receive add "$incoming" >/dev/null
            conf=$stream/xa-receive-18443.conf
            grep -Fq "listen $bind:18443;" "$conf"
            grep -Fq "allow $peer;" "$conf"
            grep -Fq 'deny all;' "$conf"
            grep -Fq "proxy_pass $dest;" "$conf"
            if grep -q proxy_protocol "$conf"; then exit 1; fi
            rm "$conf"
        fi
        echo "$incoming -> $outgoing ok"
    done
done
