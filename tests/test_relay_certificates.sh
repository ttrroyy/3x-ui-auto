#!/bin/bash
# A temporary HTTP-01 listener must release nginx even if issuance fails.
set -euo pipefail
STATE_DIR=$(mktemp -d)
trap 'rm -rf -- "$STATE_DIR"' EXIT
domain=relay-check.invalid
source <(sed -n '/^get_ssl_certs() {/,/^}/p' "$(dirname "$0")/../3x-ui-auto.sh")

systemctl() {
    case $1 in
        is-active) [[ $running == yes ]] ;;
        stop) running=no ;;
        start) running=yes ;;
        *) return 1 ;;
    esac
}
ss() {
    if [[ $running == yes || $occupied == yes ]]; then echo LISTEN; fi
}
certbot() { called=yes; [[ $issue == yes ]]; }
ensure_panel_cert_links() { linked=yes; }
msg_err() { :; }

running=yes occupied=no issue=no called=no linked=no
if get_ssl_certs; then exit 1; fi
[[ $running == yes && $called == yes && $linked == no ]]
[[ ! -e $STATE_DIR/new-certificate ]]

occupied=yes called=no
if get_ssl_certs; then exit 1; fi
[[ $running == yes && $called == no ]]

occupied=no issue=yes
get_ssl_certs
[[ $running == yes && $linked == yes && $(cat "$STATE_DIR/new-certificate") == "$domain" ]]
echo ok
