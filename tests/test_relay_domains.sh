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
CREATE TABLE hosts(id INTEGER PRIMARY KEY,inbound_id,group_id,remark,address,port,sni,security,host_header,alpn,fingerprint,snis,pinned_peer_cert_sha256);
CREATE TABLE client_inbounds(client_id,inbound_id);
INSERT INTO inbounds (port,listen,protocol,enable,stream_settings) VALUES
(8443,'127.0.0.1','vless',1,'{"realitySettings":{"serverNames":["origin.example.org"]}}'),
(10080,'127.0.0.1','vless',1,'{"xhttpSettings":{"host":"origin.example.org"}}'),
(30000,'','hysteria',1,'{"tlsSettings":{"serverName":"origin.example.org","certificates":[{"certificateFile":"/root/cert/origin.example.org/fullchain.pem"}]}}');
UPDATE inbounds SET settings='{"version":2,"clients":[{"email":"original"}]}' WHERE id=3;
INSERT INTO client_inbounds VALUES (9,3);
CREATE TRIGGER no_client_add BEFORE INSERT ON client_inbounds BEGIN SELECT RAISE(ABORT,'client insert'); END;
CREATE TRIGGER no_client_edit BEFORE UPDATE ON client_inbounds BEGIN SELECT RAISE(ABORT,'client update'); END;
CREATE TRIGGER no_client_delete BEFORE DELETE ON client_inbounds BEGIN SELECT RAISE(ABORT,'client delete'); END;
CREATE TRIGGER no_other_changes BEFORE UPDATE ON inbounds WHEN OLD.id != 1 BEGIN SELECT RAISE(ABORT,'unrelated inbound'); END;
INSERT INTO hosts(inbound_id,group_id,address) VALUES (1,'initial','origin.example.org');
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
[[ $(db 'SELECT COUNT(*) FROM hosts') == 3 ]]
echo ok
