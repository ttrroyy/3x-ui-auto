#!/bin/bash
# Test the embedded migration against an isolated panel DB, including rollback.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
domain_root=$tmp main=origin.example.org name=relay.example.org
udp_local=32246
relay=$(dirname "$0")/../relay.sh
source <(sed -n '/^domain_db() {/,/^}/p' "$relay" | sed "s|/etc/x-ui/x-ui.db|$tmp/db|g")
db() { sqlite3 "$tmp/db" "$1"; }
db "$(cat <<'SQL'
CREATE TABLE inbounds (id INTEGER PRIMARY KEY,user_id,up,down,total,remark,enable,expiry_time,listen,port,protocol,settings,stream_settings,tag,sniffing);
CREATE TABLE hosts(id INTEGER PRIMARY KEY,inbound_id,group_id,sort_order,remark,address,port,sni,security,host_header,alpn,fingerprint,snis,pinned_peer_cert_sha256);
CREATE TABLE client_inbounds(client_id,inbound_id);
CREATE TABLE settings(key,value);
SQL
)"
# Exercise the installer DB writers without installing services.
installer=$(dirname "$relay")/3x-ui-auto.sh
XUIDB=$tmp/db domain=$main HP=https://$main
sub_port=12345 sub_path=sub json_path=json xhttp_path=transport
private_key=fixture public_key=fixture shor=(fixture) emoji_flag=test
hy2_port=30000 salamander_pass=fixture EMOJI_FLAG=test
gen_group_id() { echo "$RANDOM"; }
source <(sed -n '/^    python3 .*<<PY_XA_DB /,/^PY_XA_DB$/p' "$installer")
[[ $(db 'SELECT COUNT(*) FROM hosts') == 2 ]]
[[ $(db "SELECT COUNT(*) FROM hosts WHERE address='$main' AND sni='$main' AND port=443 AND remark IN ('tcp-reality','xhttp-tls')") == 2 ]]
source <(sed -n '/^    python3 .*hy2_port.*salamander_pass/,/^PY$/p' "$installer")
[[ $(db 'SELECT COUNT(*) FROM hosts') == 3 ]]
[[ $(db "SELECT COUNT(*) FROM hosts WHERE address='$main' AND port=$hy2_port AND remark='hy2'") == 1 ]]
db "$(cat <<'SQL'
UPDATE inbounds SET settings='{"version":2,"clients":[{"email":"original"}]}' WHERE id=3;
INSERT INTO client_inbounds VALUES (9,3);
CREATE TRIGGER no_client_add BEFORE INSERT ON client_inbounds BEGIN SELECT RAISE(ABORT,'client insert'); END;
CREATE TRIGGER no_client_edit BEFORE UPDATE ON client_inbounds BEGIN SELECT RAISE(ABORT,'client update'); END;
CREATE TRIGGER no_client_delete BEFORE DELETE ON client_inbounds BEGIN SELECT RAISE(ABORT,'client delete'); END;
CREATE TRIGGER no_other_changes BEFORE UPDATE ON inbounds WHEN OLD.id != 1 BEGIN SELECT RAISE(ABORT,'unrelated inbound'); END;
UPDATE hosts SET group_id='initial' WHERE inbound_id=1;
INSERT INTO hosts(inbound_id,group_id,address,sni) VALUES (2,'manual','relay.example.org','relay.example.org');
CREATE TRIGGER no_add BEFORE INSERT ON hosts BEGIN SELECT RAISE(ABORT,'host insert'); END;
CREATE TRIGGER no_edit BEFORE UPDATE ON hosts BEGIN SELECT RAISE(ABORT,'host update'); END;
CREATE TRIGGER no_delete BEFORE DELETE ON hosts BEGIN SELECT RAISE(ABORT,'host delete'); END;
SQL
)"
domain_db check
domain_db add
if domain_db check 2>/dev/null; then exit 1; fi
domain_db undo
domain_db check
domain_db add
domain_db hy2
[[ $(db "SELECT json_extract(stream_settings,'$.tlsSettings.serverName') FROM inbounds WHERE port=$udp_local") == "$name" ]]
[[ $(db 'SELECT COUNT(*) FROM client_inbounds WHERE client_id=9') == 1 ]]
[[ $(db "SELECT json_array_length(settings,'$.clients') FROM inbounds WHERE port=$udp_local") == 0 ]]
[[ $(db "SELECT json_array_length(settings,'$.clients') FROM inbounds WHERE id=3") == 1 ]]
domain_db undo
[[ $(db 'SELECT COUNT(*) FROM inbounds') == 3 ]]
domain_db hy2
domain_db remove
[[ $(db 'SELECT COUNT(*) FROM inbounds') == 3 ]]
[[ $(db "SELECT json_array_length(stream_settings,'$.realitySettings.serverNames') FROM inbounds WHERE port=8443") == 1 ]]
domain_db undo
[[ $(db 'SELECT COUNT(*) FROM client_inbounds') == 1 ]]
# Exercise the EXIT trap after edit_domain has unwound its local variables.
# The failing nginx check must restore both the DB and the removed site.
echo original > "$tmp/zz-xa-$name.conf"
set +e
(
    set -e
    root=$tmp
    source <(sed -n '/^cleanup()/,/^}/p; /^edit_domain()/,/^}/p; /^rollback_domain()/,/^}/p' "$relay" |
        sed 's|/etc/nginx/sites-enabled/|$root/|g;s|/etc/x-ui/x-ui.db|$root/db|g')
    panel_installed() { return 0; }
    systemctl() { return 0; }
    edge_panel_sni() { echo origin.example.org; }
    domain_ok() { return 0; }
    ask() { value=relay.example.org; }
    nginx() {
        [[ -f $root/zz-xa-relay.example.org.conf ]] && return 0
        touch "$root/failed-check"
        return 1
    }
    domain_restart() { touch "$root/restored"; }
    downloaded_helper='' NFT_RELAY=$root
    rollback=()
    unset name main site probe
    trap cleanup EXIT
    edit_domain remove <<<1
) > "$tmp/log" 2>&1
rc=$?
set -e
if [[ $rc == 0 || ! -e $tmp/failed-check || ! -e $tmp/restored ]]; then
    cat "$tmp/log"
    exit 1
fi
grep -qx original "$tmp/zz-xa-$name.conf"
[[ $(db 'SELECT COUNT(*) FROM inbounds') == 4 ]]
[[ $(db "SELECT json_array_length(stream_settings,'$.realitySettings.serverNames') FROM inbounds WHERE port=8443") == 2 ]]
# Pre-migration IDs and groups must never be used to delete existing hosts.
echo '{"1":"initial","2":"manual","4":"other"}' > "$tmp/$name.json"
domain_db remove
domain_db undo
db "DROP TRIGGER no_client_add; INSERT INTO client_inbounds VALUES (10,4);"
if domain_db remove 2>/dev/null; then exit 1; fi
[[ $(db "SELECT json_array_length(stream_settings,'$.realitySettings.serverNames') FROM inbounds WHERE port=8443") == 2 ]]
db "DROP TRIGGER no_add; INSERT INTO hosts(inbound_id,group_id,address) VALUES (4,'other','$name');"
if domain_db remove 2>/dev/null; then exit 1; fi
[[ $(db 'SELECT COUNT(*) FROM inbounds') == 4 ]]
[[ $(db 'SELECT COUNT(*) FROM hosts') == 5 ]]
echo ok
