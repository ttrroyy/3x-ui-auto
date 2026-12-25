#!/bin/bash
# Run the actual menu against temporary panel markers, without any services.
set -euo pipefail
relay=$(dirname "$0")/../relay.sh
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
stream=$root tmp=''
sed -n '/^while true; do$/,$p' "$relay" > "$root/menu"
source <(sed -n '
    /^ask()/,/^}/p
    /^domain_ok()/,/^}/p
    /^proto_ok()/,/^}/p
    /^panel_installed()/p
    /^edge_http01()/,/^domain_root=/{ /^domain_root=/!p; }
' "$relay" | sed 's|/etc/x-ui/x-ui.db|$root/x-ui.db|g;s|/etc/nginx/conf.d/xa-acme|$root/xa-acme|g')
edge_status() { :; }
receive_status() { :; }
add_edge_domain() { echo route; }
domain_menu() { echo domains; }
edit_edge() { echo "edge $*"; }
edit_receive() { echo "receive $*"; }
menu() {
    local role=$1
    edge_http01() { echo http01; }
    source "$root/menu" <<< "$2"
}

label='4) Настроить проверку домена без панели'
# A forwarding-only nginx installation is not a panel.
for marker in none stream.conf x-ui.db; do
    if [[ $marker != none ]]; then touch "$root/$marker"; fi
    result=$(menu edge $'4\n0')
    [[ $result == *"$label"* && $result == *http01* ]]
    rm -f "$root/$marker"
done
touch "$root/stream.conf" "$root/x-ui.db"
result=$(menu edge $'\n4\n3\n1\n4\n0')
[[ $result != *"$label"* && $result != *http01* ]]
[[ $result == *route* && $result == *'edge add tcp6'* ]]

# A panel installed after the menu was rendered must also block both actions.
touch "$root/xa-acme-test.example.org.conf"
for action in 1 2; do
    result=$(edge_http01 <<< "$action"$'\ntest.example.org')
    [[ $result == *'уже настроен панелью'* && -f $root/xa-acme-test.example.org.conf ]]
done
rm "$root/x-ui.db"
result=$(menu receive $'4\n3\n2\n4\n0')
[[ $result != *"$label"* && $result != *http01* ]]
[[ $result == *domains* && $result == *'receive delete tcp6'* ]]
result=$(menu edge $'4\n0')
[[ $result == *"$label"* && $result == *http01* ]]
echo ok
