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
endpoint_host() {
    if [[ $1 == *:* ]]; then printf '[%s]' "$1"; else printf '%s' "$1"; fi
}
ipv6_ok() {
    [[ $1 =~ ^[0-9a-f:]+$ && $1 == *:* ]] || return 1
    python3 -I - "$1" <<'PY'
import ipaddress, sys
try:
    ip = ipaddress.IPv6Address(sys.argv[1])
except ValueError:
    sys.exit(1)
sys.exit(0 if ip.is_global and not ip.is_multicast and not ip.ipv4_mapped else 1)
PY
}
ipv6_host_ok() { domain_ok "$1" || ipv6_ok "$1"; }
forward_host_ok() { host_ok "$1" || ipv6_ok "$1"; }

# stdout contains only the address to store. Report the source even before B is configured.
ipv6_path() {
    python3 -I - "$1" "${2:-0}" <<'PY'
import ipaddress, socket, sys
host, port = sys.argv[1], int(sys.argv[2])
def public(addr):
    ip = ipaddress.IPv6Address(addr)
    return ip.is_global and not ip.is_multicast and not ip.ipv4_mapped
try:
    addresses = socket.getaddrinfo(host, port or 443, socket.AF_INET6, socket.SOCK_STREAM)
except OSError as exc:
    sys.exit(f"Нет доступной записи AAAA для {host} ({exc})")
for _, _, _, _, dest in addresses:
    if not public(dest[0]):
        continue
    try:
        with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as route:
            route.connect(dest)
            src = route.getsockname()[0]
        if not public(src):
            continue
        print(f"Исходящий IPv6 {src} → {dest[0]}", file=sys.stderr)
        if port:
            with socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as tcp:
                tcp.settimeout(4)
                tcp.connect(dest)
            print(f"TCP {port} доступен. Для приёма разрешите {src}/128.", file=sys.stderr)
        print(dest[0] if port else src)
        break
    except OSError as exc:
        print(f"[{dest[0]}]:{port} — {exc}", file=sys.stderr)
else:
    sys.exit("Проверьте публичный IPv6, маршрут, порт приёма и firewall.")
PY
}
edge_mode_ok() {
    case $1 in
        1|proxy) value=proxy ;;
        2|tcp) value=tcp ;;
        3|https) [[ $name != '-' && ( $port != 443 || $shared_443 == 0 ) ]] || return 1; value=https ;;
        *) return 1 ;;
    esac
}
shared_sni_ok() { domain_ok "$1" && [[ $1 != "$panel_sni" ]]; }
origin_ok() { [[ $1 != "$name" ]] && domain_ok "$1"; }
receive_mode_ok() {
    case $1 in
        1|reality) value=reality ;;
        2|3|forward) value=forward ;;
        *) return 1 ;;
    esac
}
proto_ok() {
    case $1 in
        1|tcp) value=tcp ;;
        2|udp) value=udp ;;
        3|ssh) value=ssh ;;
        4|tcp6) value=tcp6 ;;
        *) return 1 ;;
    esac
}
ssh_port_ok() { value=${1:-22}; port_ok "$value"; }
edge_ssh_add_port_ok() { [[ $1 == 0 ]] || edge_port_ok "$1"; }
edge_ssh_delete_port_ok() { [[ $1 == 0 ]] || port_ok "$1"; }
available_for_tcp() {
    # A disconnected reverse tunnel still owns its port when SSH reconnects.
    if tunnel_list | awk -v port="$1" '$1==port {found=1} END {exit !found}'; then
        echo "Порт $1 зарезервирован для обратного SSH-туннеля на этом VPS. Выберите другой порт." >&2
        return 1
    fi
}
receive_port_ok() {
    port_ok "$1" && [[ $1 != 80 && $1 != 443 && $1 != 7443 && $1 != 8443 ]] &&
        ! ssh_ports | grep -Fx "$1" >/dev/null || return 1
    available_for_tcp "$1" || return 1
    if [[ $1 != "$legacy_port" && ! -f $stream/xa-receive-$1.conf && -n $(listener "$1") ]]; then
        echo "TCP-порт $1 занят на этом VPS. Для приёма нужен отдельный свободный порт." >&2
        return 1
    fi
}

[[ $EUID == 0 ]] || die 'Запустите скрипт от root.'
role=${1:-}
if [[ -z $role ]]; then
    printf '\n1) Настроить прокиды\n2) Настроить приёмы\n3) Показать все маршруты и туннели\n4) Домены подключения\n'
    read -rp 'Выбор [1–4]: ' role
    case $role in 1) role=edge ;; 2) role=receive ;; 3) role=status ;; 4) role=domains ;; esac
fi
case $role in
    edge|receive|domains|status|ssh-key|attach-panel-443|release-panel-443) ;;
    *) die "Использование: bash $0 [edge|receive|domains|status|ssh-key]" ;;
esac
exec 9>/run/3x-ui-auto-relay.lock
flock -n 9 || die 'Настройка прокидов уже запущена.'

cfg=/etc/haproxy/haproxy.cfg
cert_dir=/etc/haproxy/xa-relay-certs
stream=/etc/nginx/stream-enabled
edge_socket=/run/xa-relay-443.sock
edge_sni_dir=/etc/nginx/xa-relay-sni.d
edge_sni_map=$edge_sni_dir/haproxy-443.conf
shared_443=0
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
            libnginx-mod-stream)
                [[ -r /usr/lib/nginx/modules/ngx_stream_module.so ]] || packages+=("$package")
                continue ;;
        esac
        command -v "$binary" >/dev/null || packages+=("$package")
    done
    if (( ${#packages[@]} )); then
        apt-get update
        apt-get -o DPkg::Lock::Timeout=300 install -y "${packages[@]}"
    fi
}

listener() { ss -Hltn "sport = :$1"; }
edge_listener() {
    if [[ $1 == 443 && $shared_443 == 1 ]]; then
        [[ -S $edge_socket ]] && systemctl is-active --quiet nginx
    else
        [[ -n $(listener "$1") ]]
    fi
}
# A reload returns before the new worker binds its ports.
wait_listener() {
    for _ in {1..25}; do
        edge_listener "$1" && return 0
        sleep .2
    done
    return 1
}
edge_panel_sni() {
    awk '
        $0 == "map $ssl_preread_server_name $sni_name {" { in_map=1; next }
        in_map && $1 == "}" { exit }
        in_map && NF == 2 && $2 == "xray;" && $1 != "default" { print tolower($1); exit }
    ' "$stream/stream.conf"
}

edge_port_ok() {
    port_ok "$1" || return 1
    available_for_tcp "$1" || return 1
    # Certbot can temporarily stop nginx. A quiet socket is still owned by the panel.
    if panel_installed; then
        case $1 in
            80|7443|8443|10080) return 1 ;;
            443) ss -Hltnp 'sport = :443' | grep -q '"nginx"' || return 1 ;;
        esac
    fi
    [[ -z $(listener "$1") ]] || grep -q "^$1 " <<< "$routes" ||
        { [[ $1 == 443 && -f $stream/stream.conf && -n $(edge_panel_sni) ]] &&
          ss -Hltnp 'sport = :443' | grep -q '"nginx"'; }
}

edge_routes() {
    [[ ! -f $cfg ]] || awk '
        $0=="# BEGIN 3x-ui-auto relay" { managed=1; next }
        $0=="# END 3x-ui-auto relay" { managed=0 }
        managed && /^# xa-route / { print $3, $4, $5, $6, $7 }
    ' "$cfg"
}

edge_status() {
    local port name host target mode status file has_internal=0
    routes=$(edge_routes)
    shared_443=0
    if [[ -f $cfg ]] && grep -qx '# xa-nginx-443' "$cfg"; then shared_443=1; fi
    printf '\nПРОКИДЫ\n'
    while read -r port name host target mode; do
        [[ -n $port ]] || continue
        status='не слушает'
        if systemctl is-active --quiet haproxy && edge_listener "$port"; then
            status='слушает'
        fi
        if [[ $mode == ssh ]]; then
            if [[ -n $(listener "$target") ]]; then status+='; туннель подключён'; else status+='; туннель не подключён'; fi
        fi
        printf '  TCP %s  %s  →  %s:%s (%s; %s)\n' "$port" "$name" "$(endpoint_host "$host")" "$target" "$mode" "$status"
    done <<< "$routes"
    while read -r port host _; do
        [[ -n $port ]] || continue
        if public_tunnel "$port"; then continue; fi
        has_internal=1
        status='туннель не подключён'
        if [[ -n $(listener "$port") ]]; then status='туннель подключён'; fi
        printf '  SSH от %s → 127.0.0.1:%s (внутренний вход для цепочки; %s)\n' "$host" "$port" "$status"
    done < <(tunnel_list)
    for file in "$NFT_RELAY"/edge-udp-*.nft; do
        [[ -f $file ]] || continue
        read -r _ _ port host target < "$file"
        status='не активен'
        systemctl is-active --quiet "$NFT_RELAY_UNIT" && status='активен'
        printf '  UDP %s  →  %s:%s (nftables; %s)\n' "$port" "$host" "$target" "$status"
    done
    if [[ -z $routes && $has_internal == 0 ]] && ! compgen -G "$NFT_RELAY/edge-udp-*.nft" >/dev/null; then
        echo '  Список пуст.'
    fi
}

build_edge() {
    local port name host target mode route_port id=0 has_sni send bind
    awk '
        $0=="# BEGIN 3x-ui-auto relay" { managed=1; next }
        $0=="# END 3x-ui-auto relay" { managed=0; next }
        !managed { print }
    ' "$cfg"
    [[ -s $tmp/routes ]] || return 0
    echo '# BEGIN 3x-ui-auto relay'
    sed 's/^/# xa-route /' "$tmp/routes"
    for port in $(awk '{ print $1 }' "$tmp/routes" | sort -un); do
        bind=0.0.0.0:$port
        if [[ $port == 443 && $shared_443 == 1 ]]; then
            echo '# xa-nginx-443'
            bind="$edge_socket mode 660 user root group www-data accept-proxy"
        elif awk -v port="$port" '$1==port && $3 ~ /:/ {found=1} END {exit !found}' "$tmp/routes"; then
            bind+=$'\n    bind [::]:'"$port v6only"
        fi
        printf '\nfrontend xa_relay_%s\n    bind %s\n    mode tcp\n    option tcplog\n    timeout client 5m\n' "$port" "$bind"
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
        host=$(endpoint_host "$host")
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
    if [[ ! -s $lineage/fullchain.pem ]]; then
        [[ -z $(listener 80) ]] || die 'TCP-порт 80 занят. Для HTTPS-подписки нужен свободный порт 80 или готовый PEM. Не останавливайте nginx панели.'
    fi
    if panel_installed; then allow_port 80/tcp xa-panel-web-80; else allow_port 80/tcp xa-edge-acme; fi
    if [[ ! -s $lineage/fullchain.pem ]]; then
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
    if ! panel_installed; then systemctl enable --now certbot.timer; fi
}

public_tunnel() {
    awk -v port="$1" '$5=="ssh" && $4==port {found=1} END {exit !found}' <<< "$routes"
}

tunnel_port_ok() {
    port_ok "$1" && available_for_tcp "$1" || return 1
    if [[ $1 == "${port:-}" || -f $stream/xa-receive-$1.conf || -n $(listener "$1") ]] || public_tunnel "$1"; then
        echo "Для туннеля нужен свободный порт на этом VPS, отличный от публичного порта и порта приёма." >&2
        return 1
    fi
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
        if panel_installed; then allow_port 80/tcp xa-panel-web-80; else drop_ufw_rules xa-edge-acme; fi
        rm -f -- /etc/letsencrypt/renewal-hooks/deploy/90-xa-relay
    fi
}

prepare_edge_nginx() {
    local include="    include $edge_sni_dir/*.conf;" default=xray add_include=1 add_bucket=1
    cp -p -- "$stream/stream.conf" "$tmp/nginx-previous"
    if [[ -f $edge_sni_map ]]; then cp -p -- "$edge_sni_map" "$tmp/sni-previous"; fi
    cp -p -- "$tmp/nginx-previous" "$tmp/nginx-next"
    if grep -Fxq "$include" "$tmp/nginx-next"; then add_include=0; fi
    if grep -Eq '^[[:space:]]*map_hash_bucket_size[[:space:]]' "$tmp/nginx-previous"; then add_bucket=0; fi
    if grep -q '^443 - ' "$tmp/routes"; then default=unix:$edge_socket; fi
    awk -v sni_include="$include" -v add_include="$add_include" -v fallback="$default" -v add_bucket="$add_bucket" '
        $1 == "map_hash_bucket_size" && $2 + 0 < 512 { print "map_hash_bucket_size 512;"; next }
        $0 == "map $ssl_preread_server_name $sni_name {" {
            in_map=1
            if (add_bucket) print "map_hash_bucket_size 512;"
            print
            if (add_include) print sni_include
            next
        }
        in_map && $1 == "}" { in_map=0 }
        in_map && $1 == "default" { printf "    default      %s;\n", fallback; next }
        { print }
    ' "$tmp/nginx-previous" > "$tmp/nginx-next"
    awk -v socket="$edge_socket" '$1 == 443 && $2 != "-" { printf "%s unix:%s;\n", $2, socket }' "$tmp/routes" > "$tmp/sni-next"
}

apply_edge_nginx() {
    install -d -m 0755 "$edge_sni_dir"
    install -m 0644 "$tmp/sni-next" "$edge_sni_map"
    mv -f -- "$tmp/nginx-next" "$stream/stream.conf"
    nginx -T > "$tmp/nginx-check"
    grep -Fxq "# configuration file $edge_sni_map:" "$tmp/nginx-check" || die 'Nginx не подключает таблицу SNI для прокидов.'
    systemctl reload-or-restart nginx
}

rollback_tunnel_keys() {
    local ok=0
    [[ -f $tmp/keys ]] || return 0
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
    return "$ok"
}

rollback_edge() {
    local port=$1 existing_port=$2 ok=0
    mv -f -- "$tmp/previous" "$cfg" || ok=1
    systemctl reload-or-restart haproxy || ok=1
    if [[ -f $tmp/nginx-previous ]]; then
        mv -f -- "$tmp/nginx-previous" "$stream/stream.conf" || ok=1
        if [[ -f $tmp/sni-previous ]]; then
            mv -f -- "$tmp/sni-previous" "$edge_sni_map" || ok=1
        else
            rm -f -- "$edge_sni_map" || ok=1
        fi
        if systemctl is-active --quiet nginx; then systemctl reload nginx || ok=1; fi
    elif [[ -z $existing_port ]]; then
        drop_ufw_rules "xa-edge-$port" || ok=1
    fi
    rollback_tunnel_keys || ok=1
    return "$ok"
}

show_tunnel_details() {
    local hostkey
    hostkey=$(awk '{print $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub) || die 'Не найден ключ ed25519 сервера SSH.'
    printf '\nНа следующем VPS в relay.sh receive → SSH укажите:\n'
    printf '  SSH-порт этого сервера: %s\n  порт туннеля: %s\n  ключ этого сервера: %s\n' \
        "$(ssh_ports | head -n 1)" "$1" "$hostkey"
}

edit_internal_tunnel() {
    local action=$1 target peer= key=
    if [[ $action == add ]]; then
        ask 'Внутренний порт обратного туннеля (например, 20443): ' tunnel_port_ok; target=$value
        ask 'IPv4 следующего VPS: ' ip_ok; peer=$value
        ask 'Открытый ключ следующего VPS (строка ssh-ed25519 ...): ' pubkey_ok raw
        key=$(awk '{print $1, $2}' <<< "$value")
    else
        ask 'Внутренний порт обратного туннеля: ' port_ok; target=$value
        if public_tunnel "$target" || ! tunnel_list | awk -v port="$target" '$1==port {found=1} END {exit !found}'; then
            echo 'Внутренний туннель с этим портом не найден.'
            return 0
        fi
    fi
    tmp=$(mktemp -d)
    rollback=(rollback_tunnel_keys)
    tunnel_key "$action" "$target" "$peer" "$key"
    sync_relay_peers
    rollback=()
    if [[ $action == add ]]; then show_tunnel_details "$target"; fi
}

edit_edge() {
    local action=$1 kind=${2:-tcp} port name host target mode prior existing_port peer= key=
    local panel_sni nginx_route=0
    require_packages iproute2
    if [[ $kind == ssh ]]; then
        if [[ $action == add ]]; then
            ask 'Публичный TCP-порт (0 — внутренний туннель для цепочки): ' edge_ssh_add_port_ok
        else
            ask 'Публичный TCP-порт (0 — внутренний туннель): ' edge_ssh_delete_port_ok
        fi
        if [[ $value == 0 ]]; then edit_internal_tunnel "$action"; return; fi
    elif [[ $action == add ]]; then
        ask 'Публичный TCP-порт (например, 443): ' edge_port_ok
    else
        ask 'Публичный TCP-порт: ' port_ok
    fi
    port=$value
    existing_port=$(awk -v port="$port" '$1==port {print; exit}' <<< "$routes")
    if [[ $port == 443 && $action == add && -z $existing_port && -n $(listener 443) ]]; then shared_443=1; fi
    if [[ $port == 443 && $shared_443 == 1 ]]; then
        panel_sni=$(edge_panel_sni)
        domain_ok "$panel_sni" || die 'Не удалось определить SNI панели nginx.'
        nginx_route=1
        echo "Nginx остаётся на 443. Для прокида выберите SNI, отличный от $panel_sni."
        if [[ $action == add ]]; then
            ask 'Домен SNI получателя: ' shared_sni_ok
        else
            ask 'Домен SNI удаляемого прокида (или - для старого маршрута по умолчанию): ' route_ok
        fi
    else
        ask 'Домен SNI (или - для маршрута по умолчанию): ' route_ok
    fi
    name=$value
    prior=$(awk -v port="$port" -v name="$name" '$1==port && $2==name {print; exit}' <<< "$routes")
    if [[ $action == add && $port == 443 && -f /etc/nginx/sites-enabled/zz-xa-$name.conf ]]; then
        die 'Этот домен уже используется локальным входом.'
    fi
    if [[ $action == add && $kind == ssh ]]; then
        if [[ -n $prior ]]; then
            echo 'Маршрут с этим портом и SNI уже есть. Удалите его перед заменой.'
            return 0
        fi
        mode=ssh host=127.0.0.1
        ask 'Порт туннеля на 127.0.0.1 этого сервера (например, 20443): ' tunnel_port_ok; target=$value
        ask 'IPv4 следующего VPS, который подключится по SSH: ' ip_ok; peer=$value
        ask 'Открытый ключ следующего VPS (строка ssh-ed25519 ...): ' pubkey_ok raw
        key=$(awk '{print $1, $2}' <<< "$value")
    elif [[ $action == add ]]; then
        printf '\n1) TCP с передачей IP клиента (для relay.sh receive)\n2) Обычный TCP\n'
        if (( nginx_route )) || [[ $kind == tcp6 ]]; then
            ask 'Режим [1–2]: ' edge_mode_ok
        else
            if [[ $name != '-' ]]; then echo '3) HTTPS-подписка с сертификатом'; fi
            ask 'Режим: ' edge_mode_ok
        fi
        mode=$value
        if [[ $kind == tcp6 ]]; then
            require_packages python3
            ask 'IPv6 или домен назначения (AAAA): ' ipv6_host_ok
        elif [[ $mode == https ]]; then
            ask 'Домен HTTPS-ориджина (должен отличаться от SNI): ' origin_ok
        else
            ask 'IPv4 или домен назначения: ' host_ok
        fi
        host=$value
        if [[ $mode == https ]]; then
            ask 'HTTPS-порт сервера подписки (обычно 443): ' port_ok
        else
            ask 'TCP-порт на следующем VPS (порт приёма для relay.sh receive): ' port_ok
        fi
        target=$value
        if [[ $kind == tcp6 ]]; then
            host=$(ipv6_path "$host" "$target") || return 0
        fi
        if [[ -n $prior && $prior != "$port $name $host $target $mode" ]]; then
            echo 'Маршрут с этим портом и SNI уже есть. Удалите его перед заменой.'
            return 0
        fi
    elif [[ -z $prior ]]; then
        echo 'Такого маршрута нет.'
        return
    else
        read -r _ _ host target mode <<< "$prior"
        if [[ ( $kind == tcp6 && $host != *:* ) || ( $kind == tcp && $host == *:* ) ||
              ( $kind == ssh && $mode != ssh ) || ( $kind != ssh && $mode == ssh ) ]]; then
            echo 'Маршрут относится к другому протоколу. Проверьте список.'
            return 0
        fi
    fi

    commit_edge "$action" "$port" "$name" "$host" "$target" "$mode" "$existing_port" "$nginx_route" "$peer" "$key"
}

commit_edge() {
    local action=$1 port=$2 name=$3 host=$4 target=$5 mode=$6 existing_port=$7 nginx_route=$8 peer=$9 key=${10}
    local changed=0 prior
    prior=$(awk -v port="$port" -v name="$name" '$1==port && $2==name {print; exit}' <<< "$routes")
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
    if (( nginx_route )); then
        prepare_edge_nginx
    else
        allow_ssh
        enable_ufw
    fi
    rollback=(rollback_edge "$port" "$existing_port")
    if [[ $action == add && $nginx_route == 0 ]]; then allow_port "$port/tcp" "xa-edge-$port"; fi
    # Several names may use one reverse listener. Only its last route owns cleanup.
    if [[ $mode == ssh ]]; then
        if [[ -n $key ]]; then
            tunnel_key add "$target" "$peer" "$key"
        elif [[ $action == delete ]] && ! awk -v t="$target" '$4==t && $5=="ssh" {used=1} END {exit !used}' "$tmp/routes"; then
            tunnel_key delete "$target" "" ""
        fi
    fi
    if [[ $action == delete && $nginx_route == 1 ]]; then apply_edge_nginx; fi
    if ! cmp -s "$tmp/next" "$cfg"; then
        mv -f -- "$tmp/next" "$cfg"
        changed=1
    fi
    systemctl is-enabled --quiet haproxy || systemctl enable haproxy
    if (( changed )) || ! systemctl is-active --quiet haproxy ||
        { [[ $action == add ]] && ! edge_listener "$port"; }; then
        systemctl reload-or-restart haproxy
    fi
    if [[ $action == add ]]; then
        wait_listener "$port" || die "HAProxy не открыл TCP $port."
        if (( nginx_route )); then apply_edge_nginx; fi
    elif ! awk -v port="$port" '$1==port {found=1} END {exit !found}' "$tmp/routes"; then
        if (( nginx_route )); then
            allow_port 443/tcp xa-panel-web-443
        else
            drop_ufw_rules "xa-edge-$port"
        fi
    fi
    if [[ $mode == ssh ]]; then sync_relay_peers; fi
    if [[ $action == delete && $mode == https ]]; then drop_edge_cert "$name"; fi
    rollback=()
    if [[ $action == add && $mode == ssh && -n $key ]]; then
        show_tunnel_details "$target"
    fi
}

edit_edge_ssh() { edit_edge "$1" ssh; }

rollback_panel_443() {
    local ok=0
    if [[ $role == attach-panel-443 ]]; then systemctl stop nginx || ok=1; fi
    rollback_edge 443 panel || ok=1
    return "$ok"
}

# Used by the panel installer while nginx is stopped and the old HAProxy routes still work.
switch_panel_443() {
    local panel_sni
    routes=$(edge_routes)
    if ! grep -q '^443 ' <<< "$routes"; then
        if [[ $role == attach-panel-443 ]]; then systemctl start nginx; fi
        return
    fi
    if [[ $role == attach-panel-443 ]]; then
        panel_sni=$(edge_panel_sni)
        domain_ok "$panel_sni" || die 'Не удалось определить SNI панели nginx.'
        if awk -v name="$panel_sni" '$1==443 && $2==name {found=1} END {exit !found}' <<< "$routes"; then
            die "Домен панели $panel_sni уже используется прокидом на 443."
        fi
        shared_443=1
    else
        shared_443=0
        if ! grep -qx '# xa-nginx-443' "$cfg"; then return 0; fi
    fi
    tmp=$(mktemp -d /etc/haproxy/.xa-relay.XXXXXXXX)
    cp -p -- "$cfg" "$tmp/previous"
    printf '%s\n' "$routes" > "$tmp/routes"
    build_edge > "$tmp/next"
    haproxy -c -f "$tmp/next"
    chmod --reference="$cfg" "$tmp/next"
    chown --reference="$cfg" "$tmp/next"
    if (( shared_443 )); then prepare_edge_nginx; fi
    rollback=(rollback_panel_443)
    mv -f -- "$tmp/next" "$cfg"
    systemctl reload-or-restart haproxy
    if (( shared_443 )); then
        # HAProxy can return from reload before its old worker releases TCP 443.
        for _ in {1..25}; do
            [[ -z $(listener 443) && -S $edge_socket ]] && break
            sleep .2
        done
        [[ -z $(listener 443) && -S $edge_socket ]] || die 'HAProxy не освободил TCP 443 для nginx.'
        apply_edge_nginx
    else
        wait_listener 443 || die 'HAProxy не открыл TCP 443.'
        allow_port 443/tcp xa-edge-443
    fi
    rollback=()
}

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
    port_ok "$1" && [[ ! -f $NFT_RELAY/receive-udp-$1.nft ]] && { [[ -f $NFT_RELAY/edge-udp-$1.nft ]] || [[ -z $(ss -Hlun "sport = :$1") ]]; }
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
    local file port ip kind status tag target host target_host ssh_port empty=1
    printf '\nПРИЁМЫ\n'
    for file in "$stream"/xa-receive-*.conf "$stream"/timeweb.conf; do
        [[ -f $file ]] || continue
        empty=0
        receive_info "$file"
        status='не слушает'
        [[ -z $(listener "$port") ]] || status='слушает'
        printf '  TCP %s  ←  %s  →  %s (%s)\n' "$port" "$ip" "$(receive_label "$kind" "$target_host" "$target")" "$status"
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
        read -r _ _ host ssh_port port kind target_host target < "$file"
        status='не подключён'
        if tunnel_connected "${file##*/}" "$ssh_port"; then status='подключён'; fi
        printf '  SSH к %s:%s, порт на том VPS 127.0.0.1:%s  →  %s (%s)\n' "$host" "$ssh_port" "$port" "$(receive_label "$kind" "$target_host" "$target")" "$status"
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
        target_host=127.0.0.1 target=8443
    else
        read -r _ _ port ip kind target_host target < "$file"
    fi
    port_ok "$port" && { ip_ok "$ip" || ipv6_ok "$ip"; } || die "Некорректный конфиг $file."
}

panel_installed() { [[ -f $stream/stream.conf && -f /etc/x-ui/x-ui.db ]]; }

receive_label() {
    case $1 in
        reality) printf 'Общий вход' ;;
        https) printf 'HTTPS-приём через nginx' ;;
        forward)
            if [[ $2 == 127.* || $2 == ::1 || $2 == localhost ]]; then
                printf 'локальный адрес %s:%s' "$(endpoint_host "$2")" "$3"
            else
                printf 'следующий VPS %s:%s' "$(endpoint_host "$2")" "$3"
            fi ;;
        *) printf '%s' "$1" ;;
    esac
}

choose_receive_target() {
    printf '\n1) Общий вход\n2) Переслать на следующий VPS или во внутренний SSH-туннель\n'
    ask 'Назначение [1–2]: ' receive_mode_ok; kind=$value
    if [[ $kind == forward ]]; then
        require_packages python3
        ask 'IPv4, IPv6 или домен следующего VPS (для туннеля на этом VPS — 127.0.0.1): ' forward_host_ok; target_host=$value
        ask 'TCP-порт приёма или внутренний порт туннеля: ' port_ok; target=$value
        if [[ $target_host == *:* ]]; then
            target_host=$(ipv6_path "$target_host" "$target") || die 'Следующий VPS недоступен по IPv6.'
        fi
    else
        panel_installed || die 'Для локального инбаунда требуется установка 3x-ui-auto. Для промежуточного VPS выберите пересылку.'
        target_host=127.0.0.1 target=8443
        [[ $(listener "$target") == *"$target_host:$target "* ]] || die "Служба на $target_host:$target не слушает."
    fi
}

ensure_forward_nginx() {
    local active
    require_packages nginx libnginx-mod-stream
    install -d -m 0755 "$stream"
    active=$(nginx -T)
    if ! grep -Fq "include $stream/*.conf;" <<< "$active"; then
        if grep -Eq '^[[:space:]]*stream[[:space:]]*\{' <<< "$active"; then
            die "В nginx уже есть блок stream. Добавьте в него include $stream/*.conf;"
        fi
        printf 'stream { include %s/*.conf; }\n' "$stream" > /etc/nginx/modules-enabled/99-3x-ui-auto-forward.conf
        if ! nginx -t; then
            rm -f /etc/nginx/modules-enabled/99-3x-ui-auto-forward.conf
            die 'Не удалось подключить конфигурацию пересылки nginx.'
        fi
    fi
    if ! systemctl is-active --quiet nginx; then systemctl enable --now nginx; fi
}

migrate_panel_firewall() {
    require_packages ufw nftables
    if [[ -f $CONFIG || -f $UNIT_PATH ]] || nft list table inet xa_host >/dev/null 2>&1 ||
        ! LC_ALL=C ufw status | grep -Fx 'Status: active' >/dev/null; then
        local udp
        udp=$(sqlite3 /etc/x-ui/x-ui.db "SELECT DISTINCT port FROM inbounds WHERE enable AND protocol = 'hysteria' AND instr(stream_settings, '$domain_root/acme/live/')=0 ORDER BY port;" | paste -sd, -)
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
    if panel_installed; then
        migrate_panel_firewall
    else
        require_packages ufw nftables
        allow_ssh
        enable_ufw
    fi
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
    local protocol=${2:-tcp} bind_host=0.0.0.0
    local action=$1 port ip kind file target target_host nft_file legacy_port=
    local saved_ip saved_kind saved_target_host saved_target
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
        if [[ ( $protocol == tcp6 && $ip != *:* ) || ( $protocol == tcp && $ip == *:* ) ]]; then
            echo 'У этого приёма другая версия IP. Проверьте список.'
            return 0
        fi
        saved_kind=$kind
        saved_target_host=$target_host
        saved_target=$target
    elif [[ $action == delete ]]; then
        echo 'Такого приёма нет.'
        return
    fi
    if [[ $action == add ]]; then
        if [[ $protocol == tcp6 ]]; then
            require_packages python3
            ask 'Публичный IPv6 предыдущего VPS без /128: ' ipv6_ok
            ip=$value
            bind_host=$(ipv6_path "$ip") || return 0
            echo "Адрес приёма [$bind_host]:$port"
        else
            ask 'Публичный IPv4 предыдущего VPS: ' ip_ok; ip=$value
        fi
        choose_receive_target
        if [[ -f $file && ( $ip != "$saved_ip" || $kind != "$saved_kind" ||
            ( $kind == forward && ( $target_host != "$saved_target_host" || $target != "$saved_target" ) ) ) ]]; then
            echo 'На этом TCP-порту уже есть приём. Удалите его перед заменой.'
            return 0
        fi
        if [[ $kind == forward ]]; then
            if [[ $target == "$port" && ( $target_host == localhost || $target_host == 127.* ) ]]; then
                die 'Порт приёма не может пересылать на себя.'
            fi
            ensure_forward_nginx
        fi
    fi

    receive_prepare tcp "$port" "$ip" "$file"
    if [[ $action == add ]]; then
        receive_nft_rule tcp "$port" "$ip" "$tmp/nft-next"
        commit_receive_nft "$nft_file"
        drop_ufw_rules "xa-receive-$port-(allow|deny)"
        if [[ ! -f $file ]]; then
            # Preserve the original PROXY frame across address families. Rebuilding
            # it in nginx can mix a TCP4 client and an IPv6 destination.
            cat > "$tmp/next" <<EOF
# xa-receive $port $ip $kind $target_host $target
server {
    listen $(endpoint_host "$bind_host"):$port;
    allow $ip;
    deny all;
    proxy_pass $(endpoint_host "$target_host"):$target;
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
    port_ok "$1" &&
        [[ $(sqlite3 /etc/x-ui/x-ui.db "SELECT count(*) FROM inbounds WHERE protocol='hysteria' AND enable=1 AND port=$1") == 1 ]] &&
        ss -Hlun "sport = :$1" | awk '$4 !~ /^(127\.|\[::1\]:)/ {ok=1} END {exit !ok}'
}
udp_free_port_ok() {
    port_ok "$1" && [[ ! -f $NFT_RELAY/edge-udp-$1.nft ]] && ! ssh_ports | grep -Fx "$1" >/dev/null &&
        { [[ -f $NFT_RELAY/receive-udp-$1.nft ]] || [[ -z $(ss -Hlun "sport = :$1") ]]; }
}

# The relay sends to its own UDP port here, redirected to the inbound: direct clients keep the
# inbound port, and nothing but the relay reaches the receive port.
edit_receive_udp() {
    local action=$1 port ip target nft_file tag= prior_ip= prior_target=
    panel_installed || die 'Для приёма Hysteria 2 требуется установка 3x-ui-auto.'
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
        # A domain-specific inbound must only receive redirected packets.
        if [[ -d $domain_root ]] && [[ $(sqlite3 /etc/x-ui/x-ui.db "SELECT count(*) FROM inbounds
            WHERE protocol='hysteria' AND port=$target AND stream_settings LIKE '%$domain_root/acme/live/%'") == 1 ]]; then
            printf 'add rule inet xa_relay input iifname != "lo" udp dport %s ct original proto-dst %s counter drop\n' "$target" "$target" >> "$tmp/nft-next"
        fi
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

ensure_client_ssh_key() {
    require_packages openssh-client
    install -d -m 0700 "$TUNNEL_DIR"
    if [[ ! -f $TUNNEL_DIR/id_ed25519 ]]; then
        ssh-keygen -q -t ed25519 -N '' -C "xa-tunnel@$(hostname)" -f "$TUNNEL_DIR/id_ed25519"
    fi
}

# The foreign node dials the Russian node over SSH and opens -R there; HAProxy on the Russian
# node sends clients with PROXY v2 into it, so nothing ever connects to this server.
edit_receive_ssh() {
    local action=$1 host port ssh_port kind target target_host unit file known key
    local ssh_family=-4
    ask 'Адрес предыдущего VPS (IPv4 или домен): ' host_ok; host=$value
    ask 'Порт туннеля на предыдущем VPS: ' port_ok; port=$value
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
    ask 'SSH-порт предыдущего VPS [22]: ' ssh_port_ok; ssh_port=$value
    choose_receive_target
    # -4 also restricts the outbound side of -R. Bind just the SSH connection to IPv4.
    if [[ $target_host == *:* ]]; then ssh_family=-oBindAddress=0.0.0.0; fi
    ensure_client_ssh_key
    printf '\nОткрытый ключ этого VPS для предыдущего VPS (relay.sh edge → 1 → 3):\n%s\n\n' \
        "$(cat "$TUNNEL_DIR/id_ed25519.pub")"
    ask 'Ключ SSH-сервера предыдущего VPS (строка ssh-ed25519 из relay.sh edge): ' pubkey_ok raw
    key=$(awk '{print $1, $2}' <<< "$value")
    rollback=(rollback_tunnel "$unit" "$file" "$known")
    if [[ $ssh_port == 22 ]]; then
        printf '%s %s\n' "$host" "$key" > "$known"
    else
        printf '[%s]:%s %s\n' "$host" "$ssh_port" "$key" > "$known"
    fi
    cat > "$file" <<EOF
# xa-tunnel $host $ssh_port $port $kind $target_host $target
[Unit]
Description=3x-ui-auto reverse tunnel to $host:$port
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
ExecStart=/usr/bin/ssh $ssh_family -NT -F none -i $TUNNEL_DIR/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$known -o GlobalKnownHostsFile=/dev/null -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ConnectTimeout=10 -p $ssh_port -R $port:$(endpoint_host "$target_host"):$target $TUNNEL_USER@$host
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now "$unit"
    if ! tunnel_wait "$unit" "$ssh_port"; then
        journalctl -u "$unit" -n 15 --no-pager >&2 || true
        die 'Туннель не подключился. Проверьте маршрут на предыдущем VPS, ключи и доступ к его SSH-порту.'
    fi
    rollback=()
    echo 'Туннель подключён.'
}

# Additional names reuse a TCP backend, including its PROXY header and SSH key.
route_index_ok() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= ${#choices[@]} )); }
add_edge_domain() {
    local choices=() name port old host target mode row panel_sni='' n=0
    mapfile -t choices < <(awk '$1==443 && ($5=="proxy" || $5=="ssh")' <<< "$routes")
    if (( ! ${#choices[@]} )); then
        echo 'Сначала добавьте на 443 TCP-прокид с передачей IP клиента или обратный SSH-туннель.'
        return
    fi
    echo 'Выберите маршрут для дополнительного домена на TCP 443'
    for row in "${choices[@]}"; do
        read -r port old host target mode <<< "$row"
        printf '  %d) %s → %s:%s\n' "$((++n))" "$old" "$(endpoint_host "$host")" "$target"
    done
    ask 'Номер маршрута: ' route_index_ok
    row=${choices[value-1]}
    read -r port old host target mode <<< "$row"
    if (( shared_443 )); then
        panel_sni=$(edge_panel_sni)
        domain_ok "$panel_sni" || die 'Не удалось определить SNI панели nginx.'
    fi
    if [[ -z $(listener 80) ]]; then
        echo 'Для выпуска и продления нужен HTTP-редирект с 80 на HTTPS 443 на входном VPS.'
        echo 'Без панели настройте редирект в меню прокидов через 4 → 1.'
    fi
    ask 'Новый домен подключения (DNS на этот VPS): ' shared_sni_ok
    name=$value
    if awk -v d="$name" '$3==d {used=1} END {exit !used}' <<< "$routes"; then
        die 'Домен назначения уже используется. Для подключения нужно отдельное имя.'
    fi
    if awk -v d="$name" '$1==443 && $2==d {used=1} END {exit !used}' <<< "$routes" ||
        [[ -f /etc/nginx/sites-enabled/zz-xa-$name.conf ]]; then
        echo 'Домен уже используется. Маршруты не изменены.'
        return
    fi
    commit_edge add 443 "$name" "$host" "$target" "$mode" "$row" "$shared_443" '' ''
    echo "Добавлен $name → $(endpoint_host "$host"):$target. Старый маршрут сохранён."
    echo 'На конечном VPS выберите «Домены подключения» → 1 и введите тот же домен.'
}

edge_http01() {
    local name file flag=/etc/nginx/conf.d/xa-acme
    echo 'Проверка сертификатов на входном VPS · TCP 80'
    echo '1) Добавить редирект  2) Удалить редирект  0) Назад'
    read -rp '> ' value || return 0
    local action=$value
    [[ $action == [12] ]] || return 0
    ask 'Домен маршрута на 443: ' domain_ok
    name=$value
    if panel_installed; then echo 'На этом VPS редирект уже настроен панелью.'; return 0; fi
    file=$flag-$name.conf
    if [[ $action == 2 ]]; then
        [[ -f $file ]] || { echo 'Отдельного редиректа для этого имени нет.'; return 0; }
        rm -f -- "$file"
        nginx -t
        systemctl reload nginx
        if ! compgen -G "$flag-*.conf" >/dev/null; then drop_ufw_rules xa-edge-http01; fi
        return
    fi
    awk -v d="$name" '$1==443 && $2==d && ($5=="proxy" || $5=="ssh") {ok=1} END {exit !ok}' <<< "$routes" ||
        die 'Сначала добавьте прокид этого имени на 443.'
    if awk '$5=="https" {used=1} END {exit !used}' <<< "$routes"; then
        die 'TCP 80 нужен для продления HTTPS-подписки в режиме standalone. Редирект не добавлен.'
    fi
    if [[ -n $(listener 80) ]] && ! compgen -G "$flag-*.conf" >/dev/null; then
        die 'TCP 80 уже занят. Проверьте действующий HTTP-редирект.'
    fi
    local fresh=0
    if ! command -v nginx >/dev/null; then fresh=1; fi
    require_packages nginx
    if (( fresh )) && [[ $(readlink /etc/nginx/sites-enabled/default || :) == /etc/nginx/sites-available/default ]]; then
        unlink /etc/nginx/sites-enabled/default
    fi
    if [[ ! -f $file ]]; then
        cat > "$file" <<EOF
server {
    listen 80;
    server_name $name;
    if (\$host != "$name") { return 404; }
    location ^~ /.well-known/acme-challenge/ { return 301 https://$name\$request_uri; }
    location / { return 404; }
}
EOF
        if ! nginx -t; then rm -f -- "$file"; die 'Ошибка проверки nginx.'; fi
    fi
    systemctl enable --now nginx
    systemctl reload nginx
    allow_port 80/tcp xa-edge-http01
    echo "Настроен HTTP-01 для $name. Теперь добавьте домен на конечном VPS."
}

domain_root=/etc/3x-ui-auto/domains
domain_web=/var/www/xa-acme
domain_timer=xa-domains-renew

# Hosts belong to the operator. Track only the optional HY2 inbound.
domain_db() {
    python3 - "$1" "$name" "$main" "$tmp" "$domain_root" "${udp_local:-0}" <<'PY'
import json, pathlib, sqlite3, sys
action, name, main, temp, root, local = sys.argv[1:]
state = pathlib.Path(root, name + ".json")
undo = pathlib.Path(temp, "undo")
db = sqlite3.connect("file:/etc/x-ui/x-ui.db?mode=rw", uri=True, timeout=10)
db.row_factory = sqlite3.Row
db.execute("BEGIN IMMEDIATE")

def update(i, stream):
    db.execute("UPDATE inbounds SET stream_settings=? WHERE id=?", (json.dumps(stream),i))

def remove_empty_hy2(i):
    row = db.execute("SELECT * FROM inbounds WHERE id=?", (i,)).fetchone()
    if row is None:
        return None
    if row["protocol"] != "hysteria":
        sys.exit("ID дополнительного входа уже используется другим протоколом.")
    tls = json.loads(row["stream_settings"])["tlsSettings"]
    if tls.get("serverName") != name or not any(c.get("certificateFile")==cert for c in tls["certificates"]):
        sys.exit("Проверьте изменения во входе Hysteria 2 перед удалением.")
    if db.execute("SELECT 1 FROM hosts WHERE inbound_id=?", (i,)).fetchone():
        sys.exit("Сначала отвяжите хосты от дополнительного входа Hysteria 2 в панели.")
    if (json.loads(row["settings"]).get("clients") or
            db.execute("SELECT 1 FROM client_inbounds WHERE inbound_id=?", (i,)).fetchone()):
        sys.exit("Сначала отвяжите клиентов от дополнительного входа Hysteria 2 в панели.")
    db.execute("DELETE FROM inbounds WHERE id=?", (i,))
    return dict(row)

cert = f"{root}/acme/live/{name}/fullchain.pem"
if action == "undo":
    backup = json.loads(undo.read_text())
    if "new_inbound" in backup:
        remove_empty_hy2(backup["new_inbound"])
    if backup.get("deleted"):
        row = backup["deleted"]
        db.execute(f"INSERT INTO inbounds ({','.join(row)}) VALUES ({','.join('?'*len(row))})", list(row.values()))
    if "reality" in backup:
        i, raw = backup["reality"]
        db.execute("UPDATE inbounds SET stream_settings=? WHERE id=?", (raw,i))
    db.commit()
    if backup["state"]:
        state.write_text(json.dumps(backup["state"]))
    else:
        state.unlink(missing_ok=True)
    sys.exit(0)

meta = json.loads(state.read_text()) if state.exists() else {}
backup = dict(state=meta.copy())
def inbound(query, args):
    rows = db.execute("SELECT id, stream_settings FROM inbounds WHERE "+query, args).fetchall()
    if len(rows) != 1:
        sys.exit("Проверьте штатные входы панели. Для Hysteria 2 нужен один включённый вход.")
    i, raw = rows[0]
    return i, json.loads(raw), raw

query = "port=? AND listen='127.0.0.1' AND protocol='vless'"
rid, stream, original = inbound(query, (8443,))
xid, xhttp, _ = inbound(query, (10080,))
names = stream["realitySettings"]["serverNames"]
if main not in names or xhttp["xhttpSettings"]["host"] != main:
    sys.exit("Проверьте домен и настройки штатных входов.")
if action in ("check","add"):
    if name in names:
        sys.exit("Имя уже используется в REALITY.")
    if action == "check":
        sys.exit(0)
    names.append(name)
    backup["reality"] = [rid, original]
    update(rid,stream)
    meta = {"hy2": None}
else:
    # Older state mapped inbound IDs to generated host groups. Ignore the groups.
    if "hy2" not in meta:
        legacy = [int(k) for k in meta if int(k) not in (rid,xid)]
        if len(legacy) > 1:
            sys.exit("Не удалось определить дополнительный вход Hysteria 2.")
        meta = {"hy2": next(iter(legacy), None)}

if action == "hy2":
    if meta["hy2"] is not None:
        sys.exit("Hysteria 2 уже настроена для этого имени.")
    if not db.execute("SELECT 1 FROM sqlite_master WHERE name='client_inbounds'").fetchone():
        sys.exit("Для Hysteria 2 требуется версия панели с общей таблицей клиентов.")
    src, hy, _ = inbound("protocol='hysteria' AND enable=1 AND json_extract(stream_settings,'$.tlsSettings.serverName')=?", (main,))
    tls = hy["tlsSettings"]
    if len(tls["certificates"]) != 1 or tls["certificates"][0].get("certificateFile") != f"/root/cert/{main}/fullchain.pem":
        sys.exit("Нужен штатный TLS-сертификат Hysteria 2.")
    tls["serverName"] = name
    tls["certificates"][0].update(certificateFile=cert,keyFile=cert.replace("/fullchain.pem","/privkey.pem"),oneTimeLoading=False)
    local = int(local)
    if db.execute("SELECT 1 FROM inbounds WHERE port=?", (local,)).fetchone():
        sys.exit("Порт уже используется панелью.")
    hid = db.execute("""INSERT INTO inbounds(user_id,up,down,total,remark,enable,expiry_time,listen,port,protocol,settings,stream_settings,tag,sniffing)
        SELECT user_id,0,0,0,?,1,0,listen,?,protocol,json_set(settings,'$.clients',json('[]')),?,?,sniffing FROM inbounds WHERE id=?""",
        ("hy2 "+name,local,json.dumps(hy),"inbound-"+str(local),src)).lastrowid
    backup["new_inbound"] = hid
    meta["hy2"] = hid
elif action == "remove":
    if name in names:
        names.remove(name)
    backup["reality"] = [rid, original]
    update(rid,stream)
    if meta["hy2"] is not None:
        backup["deleted"] = remove_empty_hy2(meta["hy2"])
undo.write_text(json.dumps(backup))
db.commit()
state.write_text(json.dumps(meta))
PY
}

domain_site() {
    local lineage=$1
    # Inherit the installed HTTP/2 syntax and the generated XHTTP path only.
    {
        echo 'server {'
        grep -E '^    (listen 127\.0\.0\.1:7443 |http2 on;|http2_body_preread_size |client_body_buffer_size |root |index |real_ip_header |set_real_ip_from |ssl_protocols )' "/etc/nginx/sites-available/$main"
        cat <<EOF
    server_name $name;
    server_tokens off;
    absolute_redirect off;
    ssl_certificate $lineage/fullchain.pem;
    ssl_certificate_key $lineage/privkey.pem;
    if (\$host != "$name") { return 444; }
    if (\$ssl_server_name != "$name") { return 444; }
    location ^~ /.well-known/acme-challenge/ { root $domain_web; try_files \$uri =404; }
    location / { try_files \$uri \$uri/ =404; }
EOF
        sed -n '/^    #XHTTP:/,/^    }/p' /etc/nginx/snippets/includes.conf |
            sed "s/grpc_set_header Host .*/grpc_set_header Host $main;/"
        echo '}'
    } > "$tmp/site"
    grep -q 'grpc_pass grpc://127.0.0.1:10080;' "$tmp/site" || die 'Не найден штатный XHTTP.'
    grep -q 'listen 127.0.0.1:7443 ' "$tmp/site" || die 'Не найден локальный TLS-вход.'
    install -m 0644 "$tmp/site" "$site"
    nginx -t && systemctl reload nginx || die 'Ошибка настройки nginx.'
}

# The panel renews standalone certificates with nginx stopped. Keep webroot
# lineages separate: both the HTTP redirect and the TLS endpoint must stay up.
domain_schedule() {
    cat > "$domain_root/deploy" <<'HOOK'
#!/bin/bash
set -eu
systemctl reload nginx
# HY2 uses TLS directly in Xray. Reload its files after a successful renewal.
if [[ $(sqlite3 /etc/x-ui/x-ui.db "SELECT count(*) FROM inbounds WHERE protocol='hysteria' AND instr(stream_settings, '$RENEWED_LINEAGE/fullchain.pem')>0") != 0 ]]; then
    systemctl restart x-ui
fi
HOOK
    chmod 0700 "$domain_root/deploy"
    cat > "/etc/systemd/system/$domain_timer.service" <<EOF
[Unit]
Description=Renew connection domain certificates
After=network-online.target nginx.service
[Service]
Type=oneshot
ExecStart=/usr/bin/certbot renew --config-dir $domain_root/acme --work-dir $domain_root/work --logs-dir $domain_root/log --deploy-hook $domain_root/deploy --quiet
EOF
    cat > "/etc/systemd/system/$domain_timer.timer" <<EOF
[Unit]
Description=Check connection domain certificates twice a day
[Timer]
OnCalendar=*-*-* 04,16:00:00
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now "$domain_timer.timer"
}

domain_restart() {
    systemctl restart x-ui || return 1
    for _ in {1..40}; do
        if [[ $(listener 8443) == *127.0.0.1:8443* && $(listener 10080) == *127.0.0.1:10080* ]]; then return 0; fi
        sleep .5
    done
    return 1
}

rollback_domain() {
    # Bash may unwind edit_domain's locals before running the EXIT trap.
    local name=$1 main=$2 site=$3 probe=$4 failed=0
    # Existing sites are touched only after a successful database transaction.
    if [[ -f $tmp/old && ! -f $tmp/undo ]]; then return 0; fi
    if [[ -f $tmp/old ]]; then
        cp -p "$tmp/old" "$site" || failed=1
    else
        rm -f -- "$site" || failed=1
    fi
    if [[ -n ${probe:-} ]]; then rm -f -- "$probe"; fi
    nginx -t && systemctl reload nginx || failed=1
    if [[ -f $tmp/undo ]]; then
        domain_db undo && domain_restart || failed=1
    fi

    return "$failed"
}

domain_udp_ok() {
    port_ok "$1" && (( $1 >= 1024 )) && [[ -z $(ss -Hlun "sport = :$1") && ! -e $NFT_RELAY/receive-udp-$1.nft && ! -e $NFT_RELAY/edge-udp-$1.nft ]] &&
        ! ufw status | grep -Eq "^$1(/udp)?[[:space:]]"
}

edit_domain() {
    local action=$1 main name site state probe='' token lineage udp_local=0
    panel_installed || die 'Выполните это действие на конечном VPS с панелью 3x-ui-auto.'
    systemctl is-active --quiet x-ui && systemctl is-active --quiet nginx ||
        die 'Сначала проверьте работу x-ui и nginx. Изменений нет.'
    main=$(edge_panel_sni)
    domain_ok "$main" || die 'Не удалось определить основной домен.'
    ask 'Домен подключения без порта и пути: ' domain_ok
    name=$value
    [[ $name != "$main" ]] || die 'Основной домен изменять нельзя.'
    site=/etc/nginx/sites-enabled/zz-xa-$name.conf
    state=$domain_root/$name.json
    lineage=$domain_root/acme/live/$name
    local cert=(certbot --config-dir "$domain_root/acme" --work-dir "$domain_root/work" --logs-dir "$domain_root/log")
    tmp=$(mktemp -d)
    if [[ $action == hy2 ]]; then
        [[ -s $state && -f $site && -s $lineage/fullchain.pem ]] || die 'Сначала добавьте домен подключения.'
        echo 'Будет создан пустой вход Hysteria 2. Для него нужен отдельный UDP-прокид.'
        ask 'Новый свободный UDP-порт инбаунда на этом VPS: ' domain_udp_ok
        udp_local=$value
        echo "Добавить вход Hysteria 2 для $name на локальном UDP-порту $udp_local? Xray перезапустится."
        read -rp '1) Продолжить  0) Отмена: ' value
        [[ $value == 1 ]] || return 0
        cp -p "$site" "$tmp/old"
        rollback=(rollback_domain "$name" "$main" "$site" "$probe")
        domain_db hy2
        domain_restart || die 'Не запустились входы Xray.'
        [[ -n $(ss -Hlun "sport = :$udp_local") ]] || die 'Не запустился вход Hysteria 2.'
        rollback=()
        echo "Добавьте UDP-приём на отдельный порт → $udp_local. В хосте вручную укажите $name и публичный UDP-порт прокида."
        echo 'Хост и привязки клиентов настройте вручную в панели.'
        return
    fi
    if [[ $action == remove ]]; then
        [[ -s $state && -f $site ]] || die 'Такого дополнительного домена нет.'
        local target file
        target=$(sqlite3 /etc/x-ui/x-ui.db "SELECT port FROM inbounds WHERE protocol='hysteria' AND stream_settings LIKE '%$lineage/fullchain.pem%'")
        if [[ -n $target ]]; then
            for file in "$NFT_RELAY"/receive-udp-*.nft; do
                [[ -f $file ]] || continue
                if awk -v t="$target" 'NR==1 {exit !($5==t)}' "$file"; then
                    die "Сначала удалите UDP-приём для инбаунда $target в меню приёмов."
                fi
            done
        fi
        echo "Удалить $name, дополнительный вход Hysteria 2 (если есть) и сертификат? Хосты останутся в панели. Xray перезапустится."
        read -rp '1) Удалить  0) Отмена: ' value
        [[ $value == 1 ]] || return 0
        cp -p "$site" "$tmp/old"
        rollback=(rollback_domain "$name" "$main" "$site" "$probe")
        domain_db remove
        rm -f -- "$site"
        nginx -t
        systemctl reload nginx
        domain_restart || die 'Не запустились входы Xray.'
        rollback=()
        rm -f -- "$state"
        "${cert[@]}" delete --non-interactive --cert-name "$name"
        if ! compgen -G "$domain_root/*.json" >/dev/null; then
            systemctl disable --now "$domain_timer.timer"
        fi
        echo "Домен $name удалён. Прокиды на других VPS сохранены."
        return
    fi
    [[ ! -e $state && ! -e $site && ! -L $site ]] || die 'Домен уже настроен.'
    if edge_routes | awk -v d="$name" '$1==443 && $2==d {used=1} END {exit !used}'; then die 'Этот SNI уже пересылается на другой VPS.'; fi
    domain_db check
    if [[ -n $(edge_routes | awk -v d="$name" '$3==d {print $3}') ]]; then
        die 'Это имя используется как адрес назначения прокида. Выберите другое имя.'
    fi
    echo "Будут настроены TLS и SNI для $name. Хосты настройте вручную. Xray кратковременно перезапустится."
    read -rp '1) Продолжить  0) Отмена: ' value
    [[ $value == 1 ]] || return 0
    install -d -m 0700 "$domain_root"
    install -d -m 0755 "$domain_web" "$domain_web/.well-known" "$domain_web/.well-known/acme-challenge"
    token=$(openssl rand -hex 24)
    probe=$domain_web/.well-known/acme-challenge/$token
    rollback=(rollback_domain "$name" "$main" "$site" "$probe")
    domain_site "/etc/letsencrypt/live/$main"
    printf '%s' "$token" > "$probe"
    chmod 644 "$probe"
    # The temporary vhost still has the panel certificate. Only probe a random
    # public file here. The final TLS check below always validates the chain.
    local url=http://$name/.well-known/acme-challenge/$token result=''
    for _ in {1..4}; do
        result=$(curl --noproxy '*' -ksL --proto-redir '=https' --max-time 8 "$url") || result=''
        [[ $result == "$token" ]] && break
        sleep 1
    done
    rm -f -- "$probe"
    [[ $result == "$token" ]] || die 'Проверка HTTP-01 не прошла. Проверьте DNS, порты 80/443, SNI и приём на конечном VPS.'
    "${cert[@]}" certonly --webroot -w "$domain_web" --non-interactive --agree-tos \
        --register-unsafely-without-email --keep-until-expiring --cert-name "$name" -d "$name"
    domain_site "$lineage"
    curl --noproxy '*' -sS --retry 3 --retry-all-errors --max-time 12 "https://$name/" -o /dev/null
    domain_schedule
    domain_db add
    domain_restart || die 'Не запустились входы Xray.'
    rollback=()
    echo "Автопродление включено. В хостах укажите адрес и SNI $name, порт 443. Для XHTTP укажите также Host $name."
}

domain_menu() {
    local file
    while true; do
        echo 'ДОМЕНЫ ПОДКЛЮЧЕНИЯ · конечный VPS'
        if compgen -G "$domain_root/*.json" >/dev/null; then
            if systemctl is-active --quiet "$domain_timer.timer"; then echo 'Автопродление включено'; else echo 'Автопродление не запущено'; fi
        else
            echo '  Список пуст.'
        fi
        for file in "$domain_root"/*.json; do
            [[ -f $file ]] || continue
            file=${file##*/}
            printf '  %s  · сертификат до ' "${file%.json}"
            openssl x509 -in "$domain_root/acme/live/${file%.json}/fullchain.pem" -noout -enddate 2>/dev/null | cut -d= -f2- || echo 'нет сертификата'
        done
        printf '1) Добавить домен  2) Удалить домен\n3) Добавить вход Hysteria 2 для домена  0) Назад\n'
        read -rp '> ' value || return 0
        case $value in
            1) edit_domain add ;;
            2) edit_domain remove ;;
            3) edit_domain hy2 ;;
            0) return ;;
        esac
        if [[ -n $tmp ]]; then rm -r -- "$tmp"; tmp=; fi
    done
}

case $role in
    domains) domain_menu; exit ;;
    status) edge_status; receive_status; exit 0 ;;
    ssh-key) ensure_client_ssh_key; cat "$TUNNEL_DIR/id_ed25519.pub"; exit ;;
    attach-panel-443|release-panel-443) switch_panel_443; exit ;;
esac

while true; do
    "${role}_status"
    show_http01=0
    if [[ $role == edge ]]; then
        printf '\n1) Добавить  2) Удалить  3) Добавить домен к маршруту\n'
        if ! panel_installed; then
            show_http01=1
            printf '4) Настроить проверку домена без панели  '
        fi
        echo '0) Выход'
    else
        printf '\n1) Добавить  2) Удалить  3) Домены подключения  0) Выход\n'
    fi
    while true; do
        read -rp '> ' value || break 2
        [[ $value == [0123] || ( $show_http01 == 1 && $value == 4 ) ]] && break
    done
    case $value in
        1|2)
            action=add
            [[ $value == 1 ]] || action=delete
            printf '\n1) TCP по IPv4\n2) UDP (Hysteria 2)\n3) Обратный SSH-туннель\n'
            echo '4) TCP между VPS по IPv6'
            ask 'Протокол [1–4]: ' proto_ok
            case $value in
                tcp|tcp6) "edit_$role" "$action" "$value" ;;
                *) "edit_${role}_$value" "$action" ;;
            esac
            ;;
        4) edge_http01 ;;
        3) if [[ $role == edge ]]; then add_edge_domain; else domain_menu; fi ;;
        0) break ;;
    esac
    if [[ -n $tmp ]]; then rm -r -- "$tmp"; tmp=; fi
done
