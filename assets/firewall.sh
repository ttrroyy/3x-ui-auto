#!/bin/bash
# The project's port policy and Fail2ban action for the panel's IP Limit.
set -euo pipefail

CONFIG=/etc/3x-ui-auto/firewall.nft
UNIT=3x-ui-auto-firewall.service
UNIT_PATH=/etc/systemd/system/$UNIT
NFT_RELAY=/etc/3x-ui-auto/relay-nft
NFT_RELAY_UNIT=3x-ui-auto-relay-nft.service
RELAY_FORWARD_SYSCTL=/etc/sysctl.d/90-3x-ui-auto-relay.conf
RELAY_UDP_MARK=0x20000000
RELAY_STREAM=/etc/nginx/stream-enabled
RELAY_PEERS=/etc/3x-ui-auto/relay-peers.cidr
# A reinstall purges nginx with /etc/nginx, so receive configs wait here until the next install.
RELAY_STASH=/etc/3x-ui-auto/relay-stream
RELAY_JAIL=/etc/fail2ban/jail.d/90-3x-ui-auto-relay.local
TUNNEL_KEYS=/var/lib/3x-ui-auto/tunnel/.ssh/authorized_keys
# Tunnels allowed on this node, "PORT IPV4 KEYTYPE KEY" per line; authorized_keys is built from it.
TUNNEL_LIST=/etc/3x-ui-auto/relay-tunnels

apply_relay_nft() {
    local file=/etc/systemd/system/$NFT_RELAY_UNIT
    install -d -m 0755 "$NFT_RELAY"
    cat > "$NFT_RELAY/ruleset" <<EOF
add table inet xa_relay
delete table inet xa_relay
table inet xa_relay {
    chain input { type filter hook input priority -10; policy accept; }
    chain forwarded_udp { }
    chain forward { type filter hook forward priority -10; policy accept; }
    chain prerouting { type nat hook prerouting priority dstnat; policy accept; }
    chain postrouting { type nat hook postrouting priority srcnat; policy accept; }
}
EOF
    if [[ -f $RELAY_FORWARD_SYSCTL ]]; then
        printf 'add rule inet xa_relay forward ct mark & %s != 0 jump forwarded_udp\n' "$RELAY_UDP_MARK" >> "$NFT_RELAY/ruleset"
    fi
    printf 'include "%s/*.nft"\nadd rule inet xa_relay forwarded_udp drop\n' "$NFT_RELAY" >> "$NFT_RELAY/ruleset"
    nft -c -f "$NFT_RELAY/ruleset"
    if [[ ! -f $file ]]; then
        cat > "$file" <<EOF
[Unit]
Description=3x-ui-auto relay rules
DefaultDependencies=no
Wants=network-pre.target
Before=network-pre.target
After=local-fs.target nftables.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $NFT_RELAY/ruleset
ExecReload=/usr/sbin/nft -f $NFT_RELAY/ruleset
ExecStop=-/usr/sbin/nft delete table inet xa_relay

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
    fi
    systemctl is-enabled --quiet "$NFT_RELAY_UNIT" || systemctl enable "$NFT_RELAY_UNIT"
    systemctl reload-or-restart "$NFT_RELAY_UNIT"
}

# With no relay rules left (an edge on this host keeps its own), the table and its unit go too.
remove_relay_nft_if_empty() {
    if compgen -G "$NFT_RELAY/*.nft" >/dev/null; then return 0; fi
    systemctl disable --now "$NFT_RELAY_UNIT" 2>/dev/null || true
    nft delete table inet xa_relay 2>/dev/null || true
    rm -rf -- "/etc/systemd/system/$NFT_RELAY_UNIT" "$NFT_RELAY"
    rmdir --ignore-fail-on-non-empty "${NFT_RELAY%/*}" 2>/dev/null || true
    systemctl daemon-reload
}

receive_nft_rule() {
    local proto=$1 port=$2 ip=$3 out=$4 family=ip other=ipv6
    if [[ $ip == *:* ]]; then family=ip6 other=ipv4; fi
    printf '# xa-receive %s %s\n' "$port" "$ip" > "$out"
    printf 'add rule inet xa_relay input iifname != "lo" %s dport %s %s saddr != %s counter drop\n' "$proto" "$port" "$family" "$ip" >> "$out"
    printf 'add rule inet xa_relay input iifname != "lo" meta nfproto %s %s dport %s counter drop\n' "$other" "$proto" "$port" >> "$out"
}

# A separate UDP port, open only to the relay, leads to the inbound; direct clients keep its own port.
receive_udp_nft_rule() {
    local port=$1 ip=$2 target=$3 out=$4
    printf '# xa-receive-udp %s %s %s\n' "$port" "$ip" "$target" > "$out"
    printf 'add rule inet xa_relay prerouting iifname != "lo" ip saddr %s udp dport %s counter redirect to :%s\n' "$ip" "$port" "$target" >> "$out"
}

# UFW rules follow the receive files: TCP and old UDP receives open their port, new UDP receives
# open the inbound port (UFW sees the port after the redirect).
sync_receive_ufw() {
    local file tag port ip target kind wanted=' '
    for file in "$NFT_RELAY"/receive-*.nft; do
        [[ -f $file ]] || continue
        read -r _ tag port ip target < "$file"
        if [[ $tag == xa-receive-udp ]]; then
            port=$target kind=udp tag=xa-receive-hy2-$target
        else
            kind=${file##*/receive-} kind=${kind%%-*}
            tag=xa-receive-$kind-$port
        fi
        allow_port "$port/$kind" "$tag"
        wanted+="$tag "
    done
    while read -r tag; do
        if [[ -n $tag && $wanted != *" $tag "* ]]; then drop_ufw_rules "$tag"; fi
    done < <(LC_ALL=C ufw status numbered | grep -oE '# xa-receive-(tcp|udp|hy2)-[0-9]+$' | cut -c3- | sort -u || true)
}

relay_receive_peers() {
    local file
    for file in "$RELAY_STREAM"/xa-receive-*.conf "$NFT_RELAY"/receive-*.nft; do
        [[ -f $file ]] || continue
        awk 'NR==1 {print $4}' "$file"
    done
    if [[ -f $RELAY_STREAM/timeweb.conf ]]; then
        awk '$1=="set_real_ip_from" {ip=$2; sub(/;$/, "", ip); print ip}' "$RELAY_STREAM/timeweb.conf"
    fi
}

relay_tunnel_peers() {
    [[ ! -f $TUNNEL_KEYS ]] || grep -oE 'from="[0-9.,]+"' "$TUNNEL_KEYS" | cut -d'"' -f2 | tr , '\n' || true
}

# The tunnel list, or the one-line-per-port keys written before it existed.
tunnel_list() {
    if [[ -f $TUNNEL_LIST ]]; then
        cat "$TUNNEL_LIST"
    elif [[ -f $TUNNEL_KEYS ]]; then
        sed -nE 's/^.*permitlisten="([0-9]+)",from="([0-9.]+)" (ssh-ed25519 [A-Za-z0-9+\/=]+) xa-tunnel-[0-9]+$/\1 \2 \3/p' "$TUNNEL_KEYS"
    fi
}

# sshd applies the options of the first line holding a key, so each key gets one line with all
# of its ports; a node opening two tunnels here would otherwise lose the second one.
tunnel_keys_from_list() {
    awk '{
        key = $3 " " $4
        if (!(key in ports)) order[++n] = key
        ports[key] = ports[key] "permitlisten=\"" $1 "\","
        if (index("," ips[key] ",", "," $2 ",") == 0) ips[key] = ips[key] (ips[key] == "" ? "" : ",") $2
    } END {
        for (i = 1; i <= n; i++) printf "restrict,port-forwarding,%sfrom=\"%s\" %s xa-tunnel\n", ports[order[i]], ips[order[i]], order[i]
    }' "$1"
}

relay_jail_text() {
    local prefix=$1 receive=$2 tunnel=$3
    [[ -z $receive ]] || printf '[3x-ipl]\nignoreip = %s%s\n\n' "$prefix" "$receive"
    [[ -z $tunnel ]] || printf '[sshd]\nignoreip = %s%s\n' "$prefix" "$tunnel"
}

# One relay address carries many clients (UDP relays hide them all behind it), so Fail2ban and
# the scanner guard never block relay peers: 3x-ipl ignores receive peers, sshd ignores tunnel peers.
sync_relay_peers() {
    local receive tunnel all next changed=0
    receive=$(relay_receive_peers | grep -E '^([0-9]+(\.[0-9]+){3}|[0-9a-fA-F]*:[0-9a-fA-F:]+)$' | sort -u | paste -sd' ' -) || true
    tunnel=$(relay_tunnel_peers | sort -u | paste -sd' ' -) || true
    all=$(printf '%s\n' $receive $tunnel | sort -u)
    if [[ -n $all ]]; then
        install -d -m 0755 "${RELAY_PEERS%/*}"
        if [[ $(cat "$RELAY_PEERS" 2>/dev/null) != "$all" ]]; then
            printf '%s\n' "$all" > "$RELAY_PEERS"
            changed=1
        fi
    elif [[ -f $RELAY_PEERS ]]; then
        rm -f -- "$RELAY_PEERS"
        changed=1
    fi
    if (( changed )) && systemctl is-active --quiet 3x-ui-guard.service; then
        systemctl restart 3x-ui-guard.service
    fi

    [[ -d ${RELAY_JAIL%/*} ]] || return 0
    local current previous= extend plain
    current=$(cat "$RELAY_JAIL" 2>/dev/null) || true
    # Extend an ignoreip set elsewhere; fail2ban rejects %(known/...) when nothing sets it.
    extend=$(relay_jail_text '%(known/ignoreip)s ' "$receive" "$tunnel")
    plain=$(relay_jail_text '127.0.0.1/8 ::1 ' "$receive" "$tunnel")
    [[ $current != "$extend" && $current != "$plain" ]] || return 0
    [[ ! -f $RELAY_JAIL ]] || previous=$current
    if [[ -z $extend ]]; then
        rm -f -- "$RELAY_JAIL"
    elif ! command -v fail2ban-client >/dev/null; then
        printf '%s\n' "$extend" > "$RELAY_JAIL"
    else
        for next in "$extend" "$plain"; do
            printf '%s\n' "$next" > "$RELAY_JAIL"
            if fail2ban-client -t >/dev/null 2>&1; then break; fi
            next=
        done
        if [[ -z $next ]]; then
            if [[ -n $previous ]]; then printf '%s\n' "$previous" > "$RELAY_JAIL"; else rm -f -- "$RELAY_JAIL"; fi
            echo 'Fail2ban не принял исключения для адресов каскадов.' >&2
            return 1
        fi
    fi
    command -v fail2ban-client >/dev/null || return 0
    if systemctl is-active --quiet fail2ban; then
        fail2ban-client reload >/dev/null
        [[ -z $all ]] || fail2ban-client unban $all >/dev/null 2>&1 || true
    fi
}

ssh_ports() {
    {
        sshd -T 2>/dev/null | awk '$1=="port" {print $2}' || true
        awk 'NF==4 {print $4}' <<<"${SSH_CONNECTION:-}"
    } | sort -un
}

remove_old_firewall() {
    if [[ -f "$UNIT_PATH" ]]; then
        systemctl disable --now "$UNIT"
    fi
    if command -v nft >/dev/null && nft list table inet xa_host >/dev/null 2>&1; then
        nft delete table inet xa_host
    fi
    rm -f -- "$UNIT_PATH" "$CONFIG"
    systemctl daemon-reload
}

allow_ssh() {
    local port ports
    ports=$(ssh_ports)
    while read -r port; do
        ufw allow "$port/tcp"
    done <<<"${ports:-22}"
}

enable_ufw() {
    local status ipv6_changed=0
    if ! grep -Fxq IPV6=yes /etc/default/ufw; then
        sed -i '/^[[:space:]]*IPV6=/d' /etc/default/ufw
        printf '\nIPV6=yes\n' >> /etc/default/ufw
        ipv6_changed=1
    fi
    status=$(LC_ALL=C ufw status verbose)
    if [[ $status != *'Default: deny (incoming)'* ]]; then
        ufw default deny incoming
    fi
    if [[ $status != 'Status: active'* ]] || (( ipv6_changed )); then
        ufw --force enable
    fi
}

drop_ufw_rules() {
    local status number
    command -v ufw >/dev/null || return 0
    status=$(LC_ALL=C ufw status numbered)
    while read -r number; do
        [[ -z $number ]] || ufw --force delete "$number"
    done < <(awk -v tag="$1" '
        /^\[[[:space:]]*[0-9]+\]/ && $0 ~ ("# " tag "$") {
            sub(/^\[[[:space:]]*/, ""); sub(/\].*$/, ""); print
        }' <<<"$status" | sort -rn)
}

allow_port() {
    local port=$1 tag=$2 rules previous=
    rules=$(LC_ALL=C ufw show added)
    # UFW has one comment per rule. Transfer ownership only between our own tags.
    case "$port:$tag" in
        443/tcp:xa-panel-web-443) previous=xa-edge-443 ;;
        443/tcp:xa-edge-443) previous=xa-panel-web-443 ;;
        80/tcp:xa-panel-web-80) previous=xa-edge-acme ;;
        80/tcp:xa-edge-acme) previous=xa-panel-web-80 ;;
    esac
    if [[ -n $previous ]] && grep -Fxq "ufw allow $port comment '$previous'" <<< "$rules"; then
        ufw allow "$port" comment "$tag"
    elif ! grep -Eq "^ufw allow $port( comment .*)?$" <<< "$rules"; then
        ufw allow "$port" comment "$tag"
    fi
}

receive_rule() {
    local port=$1 ip=$2 tag="xa-receive-$1"
    # Put the IPv4 source restriction before any pre-existing broad allow.
    ufw prepend deny "$port/tcp" comment "$tag-deny"
    ufw prepend allow from "$ip" to any port "$port" proto tcp comment "$tag-allow"
}

install_firewall() {
    local udp=${1:-} port ip file kind
    [[ $udp =~ ^([1-9][0-9]*(,[1-9][0-9]*)*)?$ ]]
    if [[ -d $RELAY_STASH ]]; then
        install -d -m 0755 /etc/nginx/stream-enabled
        for file in "$RELAY_STASH"/*.conf; do
            [[ -f $file ]] || continue
            mv -n -- "$file" /etc/nginx/stream-enabled/
        done
        rm -rf -- "$RELAY_STASH"
    fi
    allow_ssh
    allow_port 80/tcp xa-panel-web-80
    allow_port 443/tcp xa-panel-web-443
    for port in ${udp//,/ }; do
        allow_port "$port/udp" "xa-panel-hy2-$port"
    done
    for file in /etc/nginx/stream-enabled/xa-receive-*.conf; do
        [[ -f $file ]] || continue
        read -r _ _ port ip kind < "$file"
        install -d -m 0755 "$NFT_RELAY"
        receive_nft_rule tcp "$port" "$ip" "$NFT_RELAY/receive-tcp-$port.nft"
    done
    if [[ -f /etc/nginx/stream-enabled/timeweb.conf ]]; then
        # Preserve the source-restricted listener created by timeweb-setup.sh.
        while read -r ip port; do
            install -d -m 0755 "$NFT_RELAY"
            receive_nft_rule tcp "$port" "$ip" "$NFT_RELAY/receive-tcp-$port.nft"
        done < <(awk '
            $1=="listen" && $2 ~ /^[1-9][0-9]*$/ && $3=="proxy_protocol;" {port=$2}
            $1=="set_real_ip_from" && $2 ~ /^[0-9.]+;$/ {ip=$2; sub(/;$/, "", ip)}
            $1=="proxy_pass" && $2=="127.0.0.1:8443;" {reality=1}
            END {if (port && ip && reality) print ip, port}
        ' /etc/nginx/stream-enabled/timeweb.conf)
    fi
    if compgen -G "$NFT_RELAY/receive-*.nft" >/dev/null; then
        apply_relay_nft
        sync_receive_ufw
    fi
    enable_ufw
    drop_ufw_rules 'xa-receive-[0-9]+-(allow|deny)'
    if [[ -f $CONFIG || -f $UNIT_PATH ]] || nft list table inet xa_host >/dev/null 2>&1; then
        remove_old_firewall
    fi
}

configure_iplimit() {
    local panel=${1:-} ssh exempt check
    local sshd_override=/etc/fail2ban/jail.d/99-3x-ui-auto-sshd-journal.local
    ssh=$(ssh_ports | paste -sd, -)
    exempt=${ssh:-22}${panel:+,$panel}
    [[ "$exempt" =~ ^[0-9]+(,[0-9]+)*$ ]]
    install -d -m 0755 /var/log/x-ui /etc/fail2ban/{jail,filter,action}.d
    touch /var/log/x-ui/{3xipl,3xipl-banned}.log
    if [[ ! -f /etc/fail2ban/jail.d/3x-ipl.conf ]]; then
        cat >/etc/fail2ban/jail.d/3x-ipl.conf <<'EOF'
[3x-ipl]
enabled = true
backend = polling
filter = 3x-ipl
action = 3x-ipl
logpath = /var/log/x-ui/3xipl.log
maxretry = 1
findtime = 32
bantime = 30m
EOF
    fi
    cat >/etc/fail2ban/filter.d/3x-ipl.conf <<'EOF'
[Definition]
datepattern = ^%%Y/%%m/%%d %%H:%%M:%%S
failregex = \[LIMIT_IP\]\s*Email\s*=\s*<F-USER>.+</F-USER>\s*\|\|\s*Disconnecting OLD IP\s*=\s*<ADDR>\s*\|\|\s*Timestamp\s*=\s*\d+
EOF
    cat >/etc/fail2ban/action.d/3x-ipl.conf <<'EOF'
[INCLUDES]
before = nftables.conf

[Definition]
type = custom
rule_match-custom = meta l4proto \{ tcp, udp \} th dport != \{ <exemptports> \}
actionban = <nftables> add element <table_family> <table> <addr_set> \{ <ip> \} && echo "$(date +"%%Y/%%m/%%d %%H:%%M:%%S") BAN [Email] = <F-USER> [IP] = <ip> banned for <bantime> seconds." >> /var/log/x-ui/3xipl-banned.log
actionunban = <nftables> delete element <table_family> <table> <addr_set> \{ <ip> \} && echo "$(date +"%%Y/%%m/%%d %%H:%%M:%%S") UNBAN [IP] = <ip> unbanned." >> /var/log/x-ui/3xipl-banned.log

[Init]
table = xa_iplimit
chain = input
blocktype = drop
EOF
    printf 'exemptports = %s\n' "$exempt" >>/etc/fail2ban/action.d/3x-ipl.conf
    if check=$(LC_ALL=C fail2ban-client -t 2>&1); then
        printf '%s\n' "$check"
        return 0
    fi
    if [[ "$check" != *'Have not found any log file for sshd jail'* || -e "$sshd_override" || -L "$sshd_override" ]]; then
        printf '%s\n' "$check" >&2
        return 1
    fi
    printf '[sshd]\nbackend = systemd\n' >"$sshd_override"
    if ! fail2ban-client -t; then
        rm -f -- "$sshd_override"
        return 1
    fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    case ${1:-} in
        install|remove)
            exec 9>/run/3x-ui-auto-relay.lock
            flock -n 9 || { echo 'Настройка портов уже запущена.' >&2; exit 1; }
            ;;
    esac
    case ${1:-} in
        install) install_firewall "${2:-}" ;;
        remove)
            if grep -q '^# xa-route .* https$' /etc/haproxy/haproxy.cfg 2>/dev/null; then
                allow_port 80/tcp xa-edge-acme
            fi
            drop_ufw_rules 'xa-panel-.*'
            if [[ ${2:-} == reinstall ]]; then
                for file in /etc/nginx/stream-enabled/xa-receive-*.conf /etc/nginx/stream-enabled/timeweb.conf; do
                    [[ -f $file ]] || continue
                    install -d -m 0700 "$RELAY_STASH"
                    cp -p -- "$file" "$RELAY_STASH/"
                done
            else
                rm -f -- /etc/nginx/stream-enabled/xa-receive-*.conf
                drop_ufw_rules 'xa-receive-.*'
                if compgen -G "$NFT_RELAY/receive-*.nft" >/dev/null; then
                    rm -f -- "$NFT_RELAY"/receive-*.nft
                    apply_relay_nft
                fi
                for file in /etc/systemd/system/xa-tunnel-*.service; do
                    [[ -f $file ]] || continue
                    systemctl disable --now "${file##*/}" || true
                    rm -f -- "$file"
                done
                rm -rf -- /etc/3x-ui-auto/tunnel
                systemctl daemon-reload
                sync_relay_peers || true
                remove_relay_nft_if_empty
            fi
            remove_old_firewall
            ;;
        iplimit) configure_iplimit "${2:-}" && sync_relay_peers ;;
        *) exit 2 ;;
    esac
fi
