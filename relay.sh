#!/bin/bash
set -euo pipefail
umask 077

die() { printf '%s\n' "$*" >&2; exit 1; }
ask() {
    while read -rp "$1" value; do
        [[ ${3:-} == raw ]] || value=${value,,}
        "$2" "$value" && return 0
        echo 'Проверьте значение и введите его ещё раз.' >&2
    done
    die 'Ввод завершён.'
}
port_ok() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }
ip_ok() {
    local octet
    [[ $1 =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    for octet in ${1//./ }; do (( octet <= 255 )) || return 1; done
}
domain_ok() {
    [[ ${#1} -le 253 && $1 =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}
route_ok() { [[ $1 == '-' ]] || domain_ok "$1"; }
host_ok() { ip_ok "$1" || domain_ok "$1"; }
edge_mode_ok() { [[ $1 == proxy || $1 == tcp || ( $1 == https && $name != '-' ) ]]; }
origin_ok() { [[ $1 != "$name" ]] && domain_ok "$1"; }
receive_mode_ok() { [[ $1 == reality || $1 == https ]]; }
proto_ok() { [[ $1 == tcp || $1 == udp || $1 == ssh ]]; }
receive_port_ok() {
    port_ok "$1" && [[ $1 != 80 && $1 != 443 && $1 != 7443 && $1 != 8443 ]] &&
        ! ssh_ports | grep -Fx "$1" >/dev/null || return 1
    [[ $1 == "$legacy_port" || -f $stream/xa-receive-$1.conf || -z $(listener "$1") ]]
}

[[ $EUID == 0 ]] || die 'Запустите скрипт от root.'
role=${1:-}
[[ $role == edge || $role == receive ]] || die "Использование: bash $0 edge|receive"
exec 9>/run/3x-ui-auto-relay.lock
flock -n 9 || die 'Настройка прокидов уже запущена.'

cfg=/etc/haproxy/haproxy.cfg
cert_dir=/etc/haproxy/xa-relay-certs
stream=/etc/nginx/stream-enabled
TUNNEL_USER=xa-tunnel
TUNNEL_DIR=/etc/3x-ui-auto/tunnel
SSHD_TUNNEL=/etc/ssh/sshd_config.d/90-3x-ui-auto-tunnel.conf
helper=$(dirname -- "$(realpath -- "$0")")/assets/firewall.sh
downloaded_helper=

tmp=
rollback=()
cleanup() {
    local code=$?
    if (( code && ${#rollback[@]} )); then
        "${rollback[@]}" || echo 'Автоматический откат не завершился.' >&2
    fi
    [[ -z $tmp ]] || rm -r -- "$tmp"
    [[ -z $downloaded_helper ]] || rm -f -- "$downloaded_helper"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ ! -r $helper ]]; then
    downloaded_helper=$(mktemp)
    helper=$downloaded_helper
    curl -fsSL --retry 2 --proto '=https' --proto-redir '=https' \
        https://raw.githubusercontent.com/ttrroyy/3x-ui-auto/main/assets/firewall.sh \
        -o "$helper" || die 'Не удалось скачать модуль настройки портов.'
fi
bash -n "$helper"
source "$helper"

require_packages() {
    local packages=() package binary
    for package in "$@"; do
        binary=$package
        case $package in
            nftables) binary=nft ;;
            iproute2) binary=ss ;;
            procps) binary=sysctl ;;
            ca-certificates) binary=update-ca-certificates ;;
            openssh-client) binary=ssh ;;
        esac
        command -v "$binary" >/dev/null || packages+=("$package")
    done
    if (( ${#packages[@]} )); then
        apt-get update
        apt-get -o DPkg::Lock::Timeout=300 install -y "${packages[@]}"
    fi
}

listener() { ss -Hltn "sport = :$1"; }
# A reload returns before the new worker binds its ports.
wait_listener() {
    for _ in {1..25}; do
        [[ -z $(listener "$1") ]] || return 0
        sleep .2
    done
    return 1
}
edge_port_ok() {
    port_ok "$1" && { [[ -z $(listener "$1") ]] || grep -q "^$1 " <<< "$routes"; }
}

edge_routes() {
    [[ ! -f $cfg ]] || awk '
        $0=="# BEGIN 3x-ui-auto relay" { managed=1; next }
        $0=="# END 3x-ui-auto relay" { managed=0 }
        managed && /^# xa-route / { print $3, $4, $5, $6, $7 }
    ' "$cfg"
}

edge_status() {
    local port name host target mode status file
    routes=$(edge_routes)
    printf '\nПрокиды: протокол, публичный порт, SNI, назначение\n'
    while read -r port name host target mode; do
        [[ -n $port ]] || continue
        status='не слушает'
        if systemctl is-active --quiet haproxy && [[ -n $(listener "$port") ]]; then
            status='слушает'
        fi
        if [[ $mode == ssh ]]; then
            if [[ -n $(listener "$target") ]]; then status+='; туннель подключён'; else status+='; туннель не подключён'; fi
        fi
        printf '  TCP %s  %s  →  %s:%s (%s; %s)\n' "$port" "$name" "$host" "$target" "$mode" "$status"
    done <<< "$routes"
    for file in "$NFT_RELAY"/edge-udp-*.nft; do
        [[ -f $file ]] || continue
        read -r _ _ port host target < "$file"
        status='не активен'
        systemctl is-active --quiet "$NFT_RELAY_UNIT" && status='активен'
        printf '  UDP %s  →  %s:%s (nftables; %s)\n' "$port" "$host" "$target" "$status"
    done
    if [[ -z $routes ]] && ! compgen -G "$NFT_RELAY/edge-udp-*.nft" >/dev/null; then
        echo '  Список пуст.'
    fi
}

build_edge() {
    local port name host target mode route_port id=0 has_sni send
    awk '
        $0=="# BEGIN 3x-ui-auto relay" { managed=1; next }
        $0=="# END 3x-ui-auto relay" { managed=0; next }
        !managed { print }
    ' "$cfg"
    [[ -s $tmp/routes ]] || return 0
    echo '# BEGIN 3x-ui-auto relay'
    sed 's/^/# xa-route /' "$tmp/routes"
    for port in $(awk '{ print $1 }' "$tmp/routes" | sort -un); do
        printf '\nfrontend xa_relay_%s\n    bind 0.0.0.0:%s\n    mode tcp\n    option tcplog\n    timeout client 5m\n' "$port" "$port"
        has_sni=$(awk -v port="$port" '$1==port && $2!="-" {print $2; exit}' "$tmp/routes")
        if [[ -n $has_sni ]]; then
            printf '    tcp-request inspect-delay 5s\n    tcp-request content accept if { req.ssl_hello_type 1 }\n'
        fi
        id=0
        while read -r route_port name host target mode; do
            id=$((id + 1))
            [[ $route_port == "$port" ]] || continue
            if [[ $name == '-' ]]; then
                printf '    default_backend xa_relay_target_%s\n' "$id"
            else
                printf '    use_backend xa_relay_target_%s if { req.ssl_sni -i %s }\n' "$id" "$name"
            fi
        done < "$tmp/routes"
    done
    id=0
    while read -r port name host target mode; do
        id=$((id + 1))
        if [[ $mode == https ]]; then
            cat <<EOF

backend xa_relay_target_$id
    mode tcp
    timeout connect 5s
    timeout server 30s
    server tls abns@xa_relay_tls_$id send-proxy-v2

listen xa_relay_https_$id
    bind abns@xa_relay_tls_$id accept-proxy ssl crt $cert_dir/$name.pem
    mode http
    no log
    timeout client 30s
    timeout server 30s
    timeout connect 10s
    http-request deny deny_status 405 unless { method GET HEAD }
    http-request set-header Host $host
    http-request set-header X-Forwarded-Proto https
    server origin $host:$target ssl sni str($host) verify required verifyhost $host ca-file /etc/ssl/certs/ca-certificates.crt
EOF
            continue
        fi
        send=
        [[ $mode == tcp ]] || send=' send-proxy-v2'
        printf '\nbackend xa_relay_target_%s\n    mode tcp\n    timeout connect 10s\n    timeout server 5m\n    server target %s:%s%s\n' "$id" "$host" "$target" "$send"
    done < "$tmp/routes"
    echo '# END 3x-ui-auto relay'
}

edge_cert() {
    local name=$1 lineage=/etc/letsencrypt/live/xa-relay-$1 hook
    hook=/etc/letsencrypt/renewal-hooks/deploy/90-xa-relay
    [[ -s $cert_dir/$name.pem && ! -s $lineage/fullchain.pem ]] && return 0
    require_packages certbot
    allow_port 80/tcp xa-edge-acme
    if [[ ! -s $lineage/fullchain.pem ]]; then
        [[ -z $(listener 80) ]] || die 'TCP-порт 80 занят. Освободите его для HTTP-01 или используйте готовый PEM.'
        certbot certonly --standalone --non-interactive --agree-tos --register-unsafely-without-email \
            --cert-name "xa-relay-$name" -d "$name"
    fi
    install -d -m 0700 "$cert_dir"
    install -d -m 0755 "$(dirname "$hook")"
    cat > "$hook" <<'HOOK'
#!/bin/bash
set -euo pipefail
umask 077
case ${RENEWED_LINEAGE:-} in /etc/letsencrypt/live/xa-relay-*) ;; *) exit 0 ;; esac
name=${RENEWED_LINEAGE##*/xa-relay-}
dir=/etc/haproxy/xa-relay-certs
tmp=$(mktemp "$dir/.pem.XXXXXXXX")
trap 'rm -f -- "$tmp"' EXIT
cat "$RENEWED_LINEAGE/fullchain.pem" "$RENEWED_LINEAGE/privkey.pem" > "$tmp"
mv -f -- "$tmp" "$dir/$name.pem"
if [[ ${1:-} != prepare ]] && grep -Fq "crt $dir/$name.pem" /etc/haproxy/haproxy.cfg; then
    systemctl reload haproxy
fi
HOOK
    chmod 0700 "$hook"
    RENEWED_LINEAGE=$lineage "$hook" prepare
    systemctl enable --now certbot.timer
}

tunnel_port_ok() {
    port_ok "$1" && [[ -z $(listener "$1") ]] &&
        ! awk -v port="$1" '$3=="127.0.0.1" && $4==port {found=1} END {exit !found}' <<< "$routes"
}
pubkey_ok() {
    [[ $1 =~ ^ssh-ed25519\ AAAA[A-Za-z0-9+/]+=*(\ .*)?$ ]] && ssh-keygen -l -f - <<< "$1" >/dev/null 2>&1
}

# The foreign node logs in as xa-tunnel only to open its -R listener on 127.0.0.1 here.
ensure_tunnel_user() {
    local home=${TUNNEL_KEYS%/.ssh/*} before acl
    if ! id -u "$TUNNEL_USER" >/dev/null 2>&1; then
        install -d -m 0755 "${home%/*}"
        useradd --system --user-group --home-dir "$home" --create-home --shell /usr/sbin/nologin "$TUNNEL_USER"
        # "!" would mark the account locked for sshd without PAM.
        usermod -p '*' "$TUNNEL_USER"
    fi
    install -d -m 0700 -o "$TUNNEL_USER" -g "$TUNNEL_USER" "$home/.ssh"
    if [[ ! -f $SSHD_TUNNEL ]]; then
        grep -Eqi '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config ||
            die 'sshd не подключает /etc/ssh/sshd_config.d/*.conf.'
        before=$(sshd -T)
        cat > "$SSHD_TUNNEL" <<EOF
# 3x-ui-auto: reverse tunnels from foreign nodes.
Match User $TUNNEL_USER
    AuthorizedKeysFile .ssh/authorized_keys
    PubkeyAuthentication yes
    AuthenticationMethods publickey
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    AllowTcpForwarding remote
    GatewayPorts no
    AllowAgentForwarding no
    AllowStreamLocalForwarding no
    X11Forwarding no
    PermitTunnel no
    PermitTTY no
    ClientAliveInterval 15
    ClientAliveCountMax 3
EOF
        # The block must not change settings of other users.
        if ! sshd -t || [[ $(sshd -T) != "$before" ]]; then
            rm -f -- "$SSHD_TUNNEL"
            die 'Настройка sshd для туннеля не прошла проверку.'
        fi
        systemctl try-reload-or-restart ssh.service
    fi
    # Not grep -q: an early exit breaks the pipe and pipefail fails the check.
    sshd -T -C "user=$TUNNEL_USER,host=localhost,addr=127.0.0.1" | grep -Ex 'allowtcpforwarding (yes|remote)' >/dev/null ||
        die "sshd запрещает пользователю $TUNNEL_USER обратный проброс."
    acl=$(sshd -T | awk '$1=="allowusers" || $1=="allowgroups" {print $1, $2}')
    if [[ -n $acl ]] && ! grep -Eq "^(allowusers $TUNNEL_USER(@.*)?|allowgroups $TUNNEL_USER)\$" <<< "$acl"; then
        die "В sshd заданы AllowUsers или AllowGroups: добавьте туда $TUNNEL_USER и запустите снова."
    fi
}

tunnel_key() {
    local action=$1 port=$2 peer=$3 key=$4
    if [[ $action == add ]]; then ensure_tunnel_user; fi
    [[ -f $TUNNEL_KEYS || -f $TUNNEL_LIST ]] || [[ $action == add ]] || return 0
    if [[ -f $TUNNEL_KEYS ]]; then cp -p -- "$TUNNEL_KEYS" "$tmp/keys-previous"; fi
    if [[ -f $TUNNEL_LIST ]]; then cp -p -- "$TUNNEL_LIST" "$tmp/list-previous"; fi
    tunnel_list | awk -v port="$port" 'NF == 4 && $1 != port' > "$tmp/list"
    if [[ $action == add ]]; then printf '%s %s %s\n' "$port" "$peer" "$key" >> "$tmp/list"; fi
    tunnel_keys_from_list "$tmp/list" > "$tmp/keys"
    install -d -m 0755 "${TUNNEL_LIST%/*}"
    install -m 0600 "$tmp/list" "$TUNNEL_LIST"
    install -m 0600 -o "$TUNNEL_USER" -g "$TUNNEL_USER" "$tmp/keys" "$TUNNEL_KEYS"
    # A removed key does not end a session that already logged in; other tunnels reconnect.
    if [[ $action == delete ]]; then pkill -u "$TUNNEL_USER" || true; fi
}

# The certificate goes with the last HTTPS route of its name, port 80 with the last HTTPS route.
drop_edge_cert() {
    local name=$1
    awk -v name="$name" '$2==name && $5=="https" {found=1} END {exit !found}' "$tmp/routes" && return 0
    if [[ -d /etc/letsencrypt/live/xa-relay-$name ]]; then
        certbot delete --non-interactive --cert-name "xa-relay-$name" || true
    fi
    rm -f -- "$cert_dir/$name.pem"
    if ! awk '$5=="https" {found=1} END {exit !found}' "$tmp/routes"; then
        drop_ufw_rules xa-edge-acme
        rm -f -- /etc/letsencrypt/renewal-hooks/deploy/90-xa-relay
    fi
}

rollback_edge() {
    local port=$1 existing_port=$2 ok=0
    mv -f -- "$tmp/previous" "$cfg" || ok=1
    systemctl reload-or-restart haproxy || ok=1
    if [[ -z $existing_port ]]; then drop_ufw_rules "xa-edge-$port" || ok=1; fi
    if [[ -f $tmp/keys ]]; then
        if [[ -f $tmp/keys-previous ]]; then
            install -m 0600 -o "$TUNNEL_USER" -g "$TUNNEL_USER" "$tmp/keys-previous" "$TUNNEL_KEYS" || ok=1
        else
            rm -f -- "$TUNNEL_KEYS" || ok=1
        fi
        if [[ -f $tmp/list-previous ]]; then
            mv -f -- "$tmp/list-previous" "$TUNNEL_LIST" || ok=1
        else
            rm -f -- "$TUNNEL_LIST" || ok=1
        fi
        sync_relay_peers || ok=1
    fi
    return "$ok"
}

edit_edge() {
    local action=$1 kind=${2:-tcp} port name host target mode prior existing_port changed=0 peer= key=
    require_packages iproute2
    if [[ $action == add ]]; then
        ask 'Публичный TCP-порт (например, 443): ' edge_port_ok
    else
        ask 'Публичный TCP-порт: ' port_ok
    fi
    port=$value
    ask 'Домен SNI (или - для маршрута по умолчанию): ' route_ok; name=$value
    existing_port=$(awk -v port="$port" '$1==port {print; exit}' <<< "$routes")
    prior=$(awk -v port="$port" -v name="$name" '$1==port && $2==name {print; exit}' <<< "$routes")
    if [[ $action == add && $kind == ssh ]]; then
        if [[ -n $prior ]]; then
            echo 'Маршрут с этим портом и SNI уже есть. Удалите его перед заменой.'
            return 0
        fi
        mode=ssh host=127.0.0.1
        ask 'Порт туннеля на 127.0.0.1 этого сервера (например, 20443): ' tunnel_port_ok; target=$value
        ask 'IPv4 иностранного сервера: ' ip_ok; peer=$value
        ask 'Открытый ключ иностранного сервера (строка ssh-ed25519 ...): ' pubkey_ok raw
        key=$(awk '{print $1, $2}' <<< "$value")
    elif [[ $action == add ]]; then
        echo 'Режимы: proxy — PROXY v2 (нужен для relay.sh receive), tcp — обычный TCP, https — подписка с сертификатом.'
        ask 'Режим [proxy/tcp/https]: ' edge_mode_ok
        mode=$value
        if [[ $mode == https ]]; then
            ask 'Домен HTTPS-ориджина (должен отличаться от SNI): ' origin_ok
        else
            ask 'IPv4 или домен назначения: ' host_ok
        fi
        host=$value
        ask 'TCP-порт назначения (обычно 443 для HTTPS): ' port_ok; target=$value
        if [[ -n $prior && $prior != "$port $name $host $target $mode" ]]; then
            echo 'Маршрут с этим портом и SNI уже есть. Удалите его перед заменой.'
            return 0
        fi
    elif [[ -z $prior ]]; then
        echo 'Такого маршрута нет.'
        return
    else
        read -r _ _ host target mode <<< "$prior"
    fi

    require_packages haproxy ufw ca-certificates
    tmp=$(mktemp -d /etc/haproxy/.xa-relay.XXXXXXXX)
    cp -p -- "$cfg" "$tmp/previous"
    if [[ $action == delete ]]; then
        awk -v port="$port" -v name="$name" 'NF && !($1==port && $2==name)' <<< "$routes" > "$tmp/routes"
    elif [[ -n $prior ]]; then
        printf '%s\n' "$routes" > "$tmp/routes"
    else
        printf '%s' "$routes" > "$tmp/routes"
        [[ -z $routes ]] || printf '\n' >> "$tmp/routes"
        printf '%s %s %s %s %s\n' "$port" "$name" "$host" "$target" "$mode" >> "$tmp/routes"
    fi
    if [[ $action == add && $mode == https ]]; then
        allow_ssh
        enable_ufw
        edge_cert "$name"
    fi
    build_edge > "$tmp/next"
    haproxy -c -f "$tmp/next"
    chmod --reference="$cfg" "$tmp/next"
    chown --reference="$cfg" "$tmp/next"
    allow_ssh
    enable_ufw
    rollback=(rollback_edge "$port" "$existing_port")
    if [[ $action == add ]]; then allow_port "$port/tcp" "xa-edge-$port"; fi
    if [[ $mode == ssh ]]; then tunnel_key "$action" "$target" "$peer" "$key"; fi
    if ! cmp -s "$tmp/next" "$cfg"; then
        mv -f -- "$tmp/next" "$cfg"
        changed=1
    fi
    systemctl is-enabled --quiet haproxy || systemctl enable haproxy
    if (( changed )) || ! systemctl is-active --quiet haproxy ||
        [[ $action == add && -z $(listener "$port") ]]; then
        systemctl reload-or-restart haproxy
    fi
    if [[ $action == add ]]; then
        wait_listener "$port" || die "HAProxy не открыл TCP $port."
    elif ! awk -v port="$port" '$1==port {found=1} END {exit !found}' "$tmp/routes"; then
        drop_ufw_rules "xa-edge-$port"
    fi
    if [[ $mode == ssh ]]; then sync_relay_peers; fi
    if [[ $action == delete && $mode == https ]]; then drop_edge_cert "$name"; fi
    rollback=()
    if [[ $action == add && $mode == ssh ]]; then
        local hostkey
        hostkey=$(awk '{print $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub) || die 'Не найден ключ ed25519 сервера SSH.'
        printf '\nНа иностранном сервере в relay.sh receive → ssh укажите:\n'
        printf '  SSH-порт этого сервера: %s\n  порт туннеля: %s\n  ключ этого сервера: %s\n' \
            "$(ssh_ports | head -n 1)" "$target" "$hostkey"
    fi
}

edit_edge_ssh() { edit_edge "$1" ssh; }

udp_route_rule() {
    ufw route allow proto udp from any to "$1" port "$2" comment "xa-edge-udp-${1//./-}-$2"
}

drop_udp_route_rule() {
    local host=$1 target=$2 file mapping_host mapping_target
    for file in "$NFT_RELAY"/edge-udp-*.nft; do
        [[ -f $file ]] || continue
        read -r _ _ _ mapping_host mapping_target < "$file"
        [[ $mapping_host != "$host" || $mapping_target != "$target" ]] || return 0
    done
    drop_ufw_rules "xa-edge-udp-${host//./-}-$target"
}

rollback_edge_udp() {
    local file=$1 host=$2 target=$3 ok=0
    if [[ -f $tmp/previous ]]; then
        mv -f -- "$tmp/previous" "$file" || ok=1
        udp_route_rule "$host" "$target" || ok=1
    else
        rm -f -- "$file" || ok=1
        drop_udp_route_rule "$host" "$target" || ok=1
    fi
    apply_relay_nft || ok=1
    return "$ok"
}

udp_edge_port_ok() {
    port_ok "$1" && { [[ -f $NFT_RELAY/edge-udp-$1.nft ]] || [[ -z $(ss -Hlun "sport = :$1") ]]; }
}

edit_edge_udp() {
    local action=$1 port host target file prior_host prior_target
    require_packages iproute2
    if [[ $action == add ]]; then
        ask 'Публичный UDP-порт: ' udp_edge_port_ok
    else
        ask 'Публичный UDP-порт: ' port_ok
    fi
    port=$value
    file=$NFT_RELAY/edge-udp-$port.nft
    if [[ -f $file ]]; then
        read -r _ _ _ prior_host prior_target < "$file"
    elif [[ $action == delete ]]; then
        echo 'Такого UDP-прокида нет.'
        return
    fi
    if [[ $action == add ]]; then
        ask 'IPv4 назначения: ' ip_ok; host=$value
        ask 'UDP-порт назначения: ' port_ok; target=$value
        if [[ -f $file && ( $host != "$prior_host" || $target != "$prior_target" ) ]]; then
            echo 'На этом UDP-порту уже есть прокид. Удалите его перед заменой.'
            return 0
        fi
    else
        host=$prior_host target=$prior_target
    fi
    require_packages nftables ufw procps
    allow_ssh
    enable_ufw
    install -d -m 0755 "$NFT_RELAY"
    tmp=$(mktemp -d "$NFT_RELAY/.edit.XXXXXXXX")
    if [[ -f $file ]]; then cp -p -- "$file" "$tmp/previous"; fi
    rollback=(rollback_edge_udp "$file" "$host" "$target")
    if [[ $action == add ]]; then
        if [[ ! -f $RELAY_FORWARD_SYSCTL ]]; then
            printf 'net.ipv4.ip_forward = 1\n' > "$RELAY_FORWARD_SYSCTL"
        fi
        if [[ $(sysctl -n net.ipv4.ip_forward) != 1 ]]; then
            sysctl -p "$RELAY_FORWARD_SYSCTL"
        fi
        cat > "$tmp/next" <<EOF
# xa-edge-udp $port $host $target
add rule inet xa_relay prerouting iifname != "lo" meta nfproto ipv4 fib daddr type local udp dport $port ct mark set ct mark | $RELAY_UDP_MARK counter dnat ip to $host:$target
add rule inet xa_relay forwarded_udp meta l4proto udp ct original proto-dst $port ct reply ip saddr $host ct reply proto-src $target accept
add rule inet xa_relay forward ip daddr $host udp dport $target ct status != dnat drop
add rule inet xa_relay postrouting ip daddr $host udp dport $target ct original proto-dst $port ct mark & $RELAY_UDP_MARK != 0 masquerade
EOF
        if ! cmp -s "$tmp/next" "$file" || ! systemctl is-active --quiet "$NFT_RELAY_UNIT"; then
            mv -f -- "$tmp/next" "$file"
            apply_relay_nft
        fi
        udp_route_rule "$host" "$target"
    else
        rm -f -- "$file"
        apply_relay_nft
        drop_udp_route_rule "$host" "$target"
    fi
    rollback=()
}

receive_status() {
    local file port ip kind status tag target host ssh_port empty=1
    printf '\nПриёмы: протокол, порт, IPv4 VPS-прокидчика, назначение\n'
    for file in "$stream"/xa-receive-*.conf "$stream"/timeweb.conf; do
        [[ -f $file ]] || continue
        empty=0
        receive_info "$file"
        status='не слушает'
        [[ -z $(listener "$port") ]] || status='слушает'
        printf '  TCP %s  ←  %s  →  %s (%s)\n' "$port" "$ip" "$kind" "$status"
    done
    for file in "$NFT_RELAY"/receive-udp-*.nft; do
        [[ -f $file ]] || continue
        empty=0
        read -r _ tag port ip target < "$file"
        # An old receive closes the inbound's own port to everyone but the relay.
        [[ $tag == xa-receive-udp ]] || target=$port
        status='не слушает'
        [[ -z $(ss -Hlun "sport = :$target") ]] || status='слушает'
        printf '  UDP %s  ←  %s  →  инбаунд UDP %s (%s)\n' "$port" "$ip" "$target" "$status"
    done
    for file in /etc/systemd/system/xa-tunnel-*.service; do
        [[ -f $file ]] || continue
        empty=0
        read -r _ _ host ssh_port port kind < "$file"
        status='не подключён'
        if tunnel_connected "${file##*/}" "$ssh_port"; then status='подключён'; fi
        printf '  SSH %s:%s, туннель 127.0.0.1:%s  →  %s (%s)\n' "$host" "$ssh_port" "$port" "$kind" "$status"
    done
    if (( empty )); then echo '  Список пуст.'; fi
}

receive_info() {
    local file=$1
    if [[ $file == "$stream/timeweb.conf" ]]; then
        read -r port ip < <(awk '
            $1=="listen" && $3=="proxy_protocol;" {port=$2}
            $1=="set_real_ip_from" {ip=$2; sub(/;$/, "", ip)}
            $1=="proxy_pass" && $2=="127.0.0.1:8443;" {reality=1}
            END {if (port && ip && reality) print port, ip}
        ' "$file") || die "Не распознан старый конфиг $file."
        kind=reality
    else
        read -r _ _ port ip kind < "$file"
    fi
    port_ok "$port" && ip_ok "$ip" || die "Некорректный конфиг $file."
}

migrate_panel_firewall() {
    require_packages ufw nftables
    if [[ -f $CONFIG || -f $UNIT_PATH ]] || nft list table inet xa_host >/dev/null 2>&1 ||
        ! LC_ALL=C ufw status | grep -Fx 'Status: active' >/dev/null; then
        local udp
        udp=$(sqlite3 /etc/x-ui/x-ui.db "SELECT DISTINCT port FROM inbounds WHERE enable AND protocol = 'hysteria' ORDER BY port;" | paste -sd, -)
        install_firewall "$udp"
    fi
    if ! cmp -s "$helper" /usr/local/lib/3x-ui-auto/firewall.sh; then
        install -D -m 0755 "$helper" /usr/local/lib/3x-ui-auto/firewall.sh
    fi
}

rollback_receive() {
    local proto=$1 port=$2 ip=$3 file=$4 nft_file=$5 ok=0
    if [[ -f $tmp/nft-previous ]]; then
        mv -f -- "$tmp/nft-previous" "$nft_file" || ok=1
    else
        if [[ $proto == tcp && -f $tmp/previous ]]; then receive_rule "$port" "$ip" || ok=1; fi
        rm -f -- "$nft_file" || ok=1
    fi
    apply_relay_nft || ok=1
    sync_receive_ufw || ok=1
    sync_relay_peers || ok=1
    if [[ $proto == tcp ]]; then
        if [[ -f $tmp/previous ]]; then
            mv -f -- "$tmp/previous" "$file" || ok=1
        else
            rm -f -- "$file" || ok=1
        fi
        systemctl reload nginx || ok=1
    fi
    return "$ok"
}

receive_prepare() {
    local proto=$1 port=$2 ip=$3 file=${4:-}
    migrate_panel_firewall
    install -d -m 0755 "$NFT_RELAY"
    tmp=$(mktemp -d "$NFT_RELAY/.edit.XXXXXXXX")
    nft_file=$NFT_RELAY/receive-$proto-$port.nft
    if [[ -f $file ]]; then cp -p -- "$file" "$tmp/previous"; fi
    if [[ -f $nft_file ]]; then cp -p -- "$nft_file" "$tmp/nft-previous"; fi
    rollback=(rollback_receive "$proto" "$port" "$ip" "$file" "$nft_file")
}

# Install $tmp/nft-next as the receive's nft file, then bring UFW and the ban exclusions in line.
commit_receive_nft() {
    local nft_file=$1
    if ! cmp -s "$tmp/nft-next" "$nft_file" || ! systemctl is-active --quiet "$NFT_RELAY_UNIT"; then
        mv -f -- "$tmp/nft-next" "$nft_file"
        apply_relay_nft
    fi
    sync_receive_ufw
    sync_relay_peers
}

delete_receive_firewall() {
    local proto=$1 port=$2 nft_file=$3
    rm -f -- "$nft_file"
    apply_relay_nft
    sync_receive_ufw
    if [[ $proto == tcp ]]; then drop_ufw_rules "xa-receive-$port-(allow|deny)"; fi
    sync_relay_peers
}

edit_receive() {
    local action=$1 port ip kind file target nft_file legacy_port=
    local saved_ip saved_kind
    if [[ -f $stream/timeweb.conf ]]; then
        legacy_port=$(awk '$1=="listen" && $3=="proxy_protocol;" {print $2; exit}' "$stream/timeweb.conf")
    fi
    if [[ $action == add ]]; then
        ask 'TCP-порт приёма (например, 2443): ' receive_port_ok
    else
        ask 'TCP-порт приёма: ' port_ok
    fi
    port=$value
    file=$stream/xa-receive-$port.conf
    [[ $legacy_port != "$port" ]] || file=$stream/timeweb.conf
    if [[ -f $file ]]; then
        receive_info "$file"
        saved_ip=$ip
        saved_kind=$kind
    elif [[ $action == delete ]]; then
        echo 'Такого приёма нет.'
        return
    fi
    if [[ $action == add ]]; then
        ask 'Публичный IPv4 сервера HAProxy: ' ip_ok; ip=$value
        ask 'Назначение [reality/https]: ' receive_mode_ok; kind=$value
        case $kind in
            reality) target=8443 ;;
            https) target=7443 ;;
        esac
        if [[ -f $file && ( $ip != "$saved_ip" || $kind != "$saved_kind" ) ]]; then
            echo 'На этом TCP-порту уже есть приём. Удалите его перед заменой.'
            return 0
        fi
        [[ $(listener "$target") == *"127.0.0.1:$target "* ]] || die "Служба на 127.0.0.1:$target не слушает."
    fi

    receive_prepare tcp "$port" "$ip" "$file"
    if [[ $action == add ]]; then
        receive_nft_rule tcp "$port" "$ip" "$tmp/nft-next"
        commit_receive_nft "$nft_file"
        drop_ufw_rules "xa-receive-$port-(allow|deny)"
        if [[ ! -f $file ]]; then
            cat > "$tmp/next" <<EOF
# xa-receive $port $ip $kind
server {
    listen 0.0.0.0:$port proxy_protocol;
    set_real_ip_from $ip;
    proxy_protocol on;
    proxy_pass 127.0.0.1:$target;
}
EOF
            mv -f -- "$tmp/next" "$file"
        fi
        nginx -T > "$tmp/nginx"
        grep -Fxq "# configuration file $file:" "$tmp/nginx" || die "Nginx не подключает $file."
    else
        rm -f -- "$file"
        nginx -t
    fi
    systemctl reload nginx
    if [[ $action == add ]]; then
        wait_listener "$port" || die "Nginx не открыл TCP $port."
    else
        delete_receive_firewall tcp "$port" "$nft_file"
    fi
    rollback=()
}

udp_receive_port_ok() {
    port_ok "$1" && ss -Hlun "sport = :$1" | awk '$4 !~ /^(127\.|\[::1\]:)/ {ok=1} END {exit !ok}'
}
udp_free_port_ok() {
    port_ok "$1" && ! ssh_ports | grep -Fx "$1" >/dev/null &&
        { [[ -f $NFT_RELAY/receive-udp-$1.nft ]] || [[ -z $(ss -Hlun "sport = :$1") ]]; }
}

# The relay sends to its own UDP port here, redirected to the inbound: direct clients keep the
# inbound port, and nothing but the relay reaches the receive port.
edit_receive_udp() {
    local action=$1 port ip target nft_file tag= prior_ip= prior_target=
    if [[ $action == add ]]; then
        ask 'UDP-порт приёма (свободный, на него шлёт прокидчик): ' udp_free_port_ok
    else
        ask 'UDP-порт приёма: ' port_ok
    fi
    port=$value
    if [[ -f $NFT_RELAY/receive-udp-$port.nft ]]; then
        read -r _ tag _ prior_ip prior_target < "$NFT_RELAY/receive-udp-$port.nft"
    elif [[ $action == delete ]]; then
        echo 'Такого UDP-приёма нет.'
        return
    fi
    if [[ $action == add ]]; then
        ask 'UDP-порт инбаунда Hysteria 2: ' udp_receive_port_ok; target=$value
        ask 'Публичный IPv4 сервера прокида: ' ip_ok; ip=$value
        if [[ -n $tag && "$tag $prior_ip $prior_target" != "xa-receive-udp $ip $target" ]]; then
            echo 'На этом UDP-порту уже есть приём. Удалите его перед заменой.'
            return 0
        fi
    else
        ip=$prior_ip
    fi
    receive_prepare udp "$port" "$ip"
    if [[ $action == add ]]; then
        receive_udp_nft_rule "$port" "$ip" "$target" "$tmp/nft-next"
        commit_receive_nft "$nft_file"
    else
        delete_receive_firewall udp "$port" "$nft_file"
    fi
    rollback=()
}

tunnel_connected() {
    local pid
    pid=$(systemctl show -P MainPID "$1")
    [[ $pid != 0 ]] && ss -Htnp state established "( dport = :$2 )" | grep -F "pid=$pid," >/dev/null
}

# Up means the session survived 3 s after login: ExitOnForwardFailure ends it on a refused -R.
tunnel_wait() {
    local unit=$1 ssh_port=$2 seen=0
    for _ in {1..40}; do
        sleep .5
        [[ $(systemctl show -P NRestarts "$unit") == 0 ]] && systemctl is-active --quiet "$unit" || return 1
        if tunnel_connected "$unit" "$ssh_port"; then
            seen=$((seen + 1))
            (( seen < 6 )) || return 0
        else
            seen=0
        fi
    done
    return 1
}

rollback_tunnel() {
    systemctl disable --now "$1" || true
    rm -f -- "$2" "$3"
    systemctl daemon-reload
}

# The foreign node dials the Russian node over SSH and opens -R there; HAProxy on the Russian
# node sends clients with PROXY v2 into it, so nothing ever connects to this server.
edit_receive_ssh() {
    local action=$1 host port ssh_port kind target unit file known key
    ask 'Адрес российского сервера (IPv4 или домен): ' host_ok; host=$value
    ask 'Порт туннеля на российском сервере: ' port_ok; port=$value
    unit=xa-tunnel-${host//[^a-z0-9]/-}-$port.service
    file=/etc/systemd/system/$unit
    known=$TUNNEL_DIR/known_hosts-${unit%.service}
    if [[ $action == delete ]]; then
        if [[ ! -f $file ]]; then echo 'Такого туннеля нет.'; return; fi
        systemctl disable --now "$unit"
        rm -f -- "$file" "$known"
        systemctl daemon-reload
        return
    fi
    if [[ -f $file ]]; then
        echo 'Такой туннель уже есть. Удалите его перед заменой.'
        return 0
    fi
    ask 'SSH-порт российского сервера: ' port_ok; ssh_port=$value
    ask 'Назначение [reality/https]: ' receive_mode_ok; kind=$value
    case $kind in
        reality) target=8443 ;;
        https) target=7443 ;;
    esac
    [[ $(listener "$target") == *"127.0.0.1:$target "* ]] || die "Служба на 127.0.0.1:$target не слушает."
    require_packages openssh-client
    install -d -m 0700 "$TUNNEL_DIR"
    if [[ ! -f $TUNNEL_DIR/id_ed25519 ]]; then
        ssh-keygen -q -t ed25519 -N '' -C "xa-tunnel@$(hostname)" -f "$TUNNEL_DIR/id_ed25519"
    fi
    printf '\nОткрытый ключ этого сервера (вставьте его на российском сервере в relay.sh edge → ssh):\n%s\n\n' \
        "$(cat "$TUNNEL_DIR/id_ed25519.pub")"
    ask 'Ключ российского сервера (строка ssh-ed25519 ..., которую показал relay.sh edge): ' pubkey_ok raw
    key=$(awk '{print $1, $2}' <<< "$value")
    rollback=(rollback_tunnel "$unit" "$file" "$known")
    if [[ $ssh_port == 22 ]]; then
        printf '%s %s\n' "$host" "$key" > "$known"
    else
        printf '[%s]:%s %s\n' "$host" "$ssh_port" "$key" > "$known"
    fi
    cat > "$file" <<EOF
# xa-tunnel $host $ssh_port $port $kind
[Unit]
Description=3x-ui-auto reverse tunnel to $host:$port
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
ExecStart=/usr/bin/ssh -4 -NT -F none -i $TUNNEL_DIR/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$known -o GlobalKnownHostsFile=/dev/null -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ConnectTimeout=10 -p $ssh_port -R $port:127.0.0.1:$target $TUNNEL_USER@$host
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now "$unit"
    if ! tunnel_wait "$unit" "$ssh_port"; then
        journalctl -u "$unit" -n 15 --no-pager >&2 || true
        die 'Туннель не подключился. Проверьте маршрут ssh на российском сервере, ключи и доступ к его SSH.'
    fi
    rollback=()
    echo 'Туннель подключён.'
}

if [[ $role == receive ]]; then
    [[ -f $stream/stream.conf && -f /etc/x-ui/x-ui.db ]] || die 'Штатная установка 3x-ui-auto не найдена.'
fi

while true; do
    "${role}_status"
    printf '\n1) Добавить  2) Удалить  0) Выход\n'
    while true; do
        read -rp '> ' value || break 2
        [[ $value == [012] ]] && break
    done
    case $value in
        1|2)
            action=add
            [[ $value == 1 ]] || action=delete
            ask 'Протокол [tcp/udp/ssh]: ' proto_ok
            if [[ $value == tcp ]]; then "edit_$role" "$action"; else "edit_${role}_$value" "$action"; fi
            ;;
        0) break ;;
    esac
    if [[ -n $tmp ]]; then rm -r -- "$tmp"; tmp=; fi
done
