#!/bin/bash
# The project's port policy and Fail2ban action for the panel's IP Limit.
set -euo pipefail

CONFIG=/etc/3x-ui-auto/firewall.nft
UNIT=3x-ui-auto-firewall.service
UNIT_PATH=/etc/systemd/system/$UNIT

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
    local port=$1 tag=$2 rules
    rules=$(LC_ALL=C ufw show added)
    if ! grep -Eq "^ufw allow $port( comment .*)?$" <<< "$rules"; then
        ufw allow "$port" comment "$tag"
    fi
}

install_firewall() {
    local udp=${1:-} port
    [[ $udp =~ ^([1-9][0-9]*(,[1-9][0-9]*)*)?$ ]]
    allow_ssh
    allow_port 80/tcp xa-panel-web-80
    allow_port 443/tcp xa-panel-web-443
    for port in ${udp//,/ }; do
        allow_port "$port/udp" "xa-panel-hy2-$port"
    done
    enable_ufw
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
            exec 9>/run/3x-ui-auto-firewall.lock
            flock -n 9 || { echo 'Настройка портов уже запущена.' >&2; exit 1; }
            ;;
    esac
    case ${1:-} in
        install) install_firewall "${2:-}" ;;
        remove)
            drop_ufw_rules 'xa-panel-.*'
            remove_old_firewall
            ;;
        iplimit) configure_iplimit "${2:-}" ;;
        *) exit 2 ;;
    esac
fi
