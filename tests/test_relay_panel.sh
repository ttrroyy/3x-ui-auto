#!/bin/bash
# Render the real panel and relay templates in a temporary directory.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
base=$(dirname "$0")/..
stream=$tmp/stream
edge_sni_dir=/etc/nginx/xa-relay-sni.d
edge_sni_map=$tmp/sni
edge_socket=/run/xa-relay-443.sock
NFT_RELAY=$tmp
main=panel.example.org
name=relay.example.org
domain_web=/var/www/xa-acme
site=$tmp/alias
mkdir -p "$stream" "$tmp/sites-available" "$tmp/snippets"
source <(sed -n '
    /^port_ok()/p
    /^endpoint_host()/,/^}/p
    /^build_edge()/,/^}/p
    /^edge_port_ok()/,/^}/p
    /^edge_panel_sni()/,/^}/p
    /^prepare_edge_nginx()/,/^}/p
    /^udp_edge_port_ok()/,/^}/p
    /^udp_free_port_ok()/,/^}/p
    /^domain_site()/,/^}/p
' "$base/relay.sh" | sed 's|/etc/nginx/sites-available/|$tmp/sites-available/|;s|/etc/nginx/snippets/|$tmp/snippets/|')
nginx() { [[ $1 == -t ]]; }
systemctl() { [[ $* == 'reload nginx' ]]; }
die() { echo "$*" >&2; exit 1; }
ss() { :; }
ssh_ports() { echo 22; }
panel_installed() { return 0; }
available_for_tcp() { return 0; }
listener() { :; }
routes=''
for port in 80 443 7443 8443 10080; do
    if edge_port_ok "$port"; then exit 1; fi
done
edge_port_ok 2443
ss() { if [[ $* == *:443 ]]; then echo '"nginx"'; fi; }
listener() { if [[ $1 == 443 ]]; then echo LISTEN; fi; }
touch "$tmp/edge-udp-2443.nft" "$tmp/receive-udp-3443.nft"
if udp_free_port_ok 2443 || udp_edge_port_ok 3443; then exit 1; fi
udp_edge_port_ok 2443
udp_free_port_ok 3443

installer=$base/3x-ui-auto.sh
sed -n '/^map_hash_bucket_size 512;/,/^EOF$/p' "$installer" |
    sed 's/\\\$/\$/g;s/${domain}/panel.example.org/g;/^EOF$/d' > "$stream/stream.conf"
[[ $(edge_panel_sni) == "$main" ]]
edge_port_ok 443
printf '443 old.example.org origin.example.org 2443 proxy\n443 %s origin.example.org 2443 proxy\n443 ssh.example.org 127.0.0.1 20443 ssh\n' "$name" > "$tmp/routes"
cfg=$tmp/haproxy.cfg
echo '# unrelated' > "$cfg"
shared_443=1
build_edge > "$tmp/shared"
grep -Fq '# unrelated' "$tmp/shared"
grep -Fq "bind $edge_socket " "$tmp/shared"
if grep -Fq 'bind 0.0.0.0:443' "$tmp/shared"; then exit 1; fi
grep -Fq 'server target 127.0.0.1:20443 send-proxy-v2' "$tmp/shared"
[[ $(grep -c 'server target origin.example.org:2443 send-proxy-v2' "$tmp/shared") == 2 ]]
shared_443=0
build_edge > "$tmp/standalone"
grep -Fq 'bind 0.0.0.0:443' "$tmp/standalone"
prepare_edge_nginx
grep -Fq "$main    xray;" "$tmp/nginx-next"
grep -Fq 'default      xray;' "$tmp/nginx-next"
for d in old.example.org "$name" ssh.example.org; do
    grep -Fxq "$d unix:$edge_socket;" "$tmp/sni-next"
done

sed -n '/^    #XHTTP:/,/^    }/p' "$installer" | sed 's/${xhttp_path}/transport/g' > "$tmp/snippets/includes.conf"
for syntax in modern legacy; do
    sed -n '/^    listen 127.0.0.1:7443 /,/^    ssl_protocols /p' "$installer" |
        if [[ $syntax == modern ]]; then
            sed 's/${http2_listen}//;s/${http2_on}/http2 on;/'
        else
            sed 's/${http2_listen}/ http2/;s/${http2_on}//'
        fi > "$tmp/sites-available/$main"
    domain_site "/test/live/$name"
    grep -Fq "server_name $name;" "$site"
    grep -Fq "ssl_certificate /test/live/$name/fullchain.pem;" "$site"
    grep -Fq 'location ^~ /transport/' "$site"
    grep -Fq "grpc_set_header Host $main;" "$site"
    grep -Fq 'http2' "$site"
    if grep -Eq 'proxy_pass|listen .*:443 ' "$site"; then exit 1; fi
done
echo ok
