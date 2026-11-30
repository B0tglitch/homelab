#!/bin/bash
# Posture check for a private web app behind the reverse proxy.
# Runs on the HYPERVISOR, so it can test reachability from every container.
#
# Layers verified:
#   - only the reverse proxy can reach the app port; every other container cannot
#   - the app container runs healthy, non-root, bound to one interface
#   - firewall rules exist and are re-applied on boot
#   - HTTP redirects to HTTPS; the certificate validates against the internal CA
#   - the app cannot be fooled by a forged X-Forwarded-For (login rate limiting)
#   - secrets have sane permissions and lengths (values are never printed)
#   - the container is covered by the Proxmox backup job

CT="${CT:?set CT (app container id)}"
APP_IP="${APP_IP:?set APP_IP}"; APP_PORT="${APP_PORT:-8080}"
PROXY_CT="${PROXY_CT:?set PROXY_CT}"; PROXY_IP="${PROXY_IP:?set PROXY_IP}"
HOST="${HOST:?set HOST (the app hostname)}"
APP_DIR="${APP_DIR:?set APP_DIR}"; CONTAINER="${CONTAINER:?set CONTAINER}"
CA="${CA:-/root/app-ca.crt}"; HYPERVISOR_IP="${HYPERVISOR_IP:?set HYPERVISOR_IP}"
OTHERS="${OTHERS:-}"   # other container ids that must NOT reach the app port
PLACEHOLDER="${PLACEHOLDER:-change-me}"

ok(){  printf "  \033[32mOK\033[0m     %s\n" "$1"; }
bad(){ printf "  \033[31mFAIL\033[0m   %s\n" "$1"; }
warn(){ printf "  \033[33mWARN\033[0m   %s\n" "$1"; }
R="--resolve $HOST:443:$PROXY_IP --resolve $HOST:80:$PROXY_IP"
reach(){ timeout 4 bash -c "echo > /dev/tcp/$APP_IP/$APP_PORT" 2>/dev/null; }
reach_ct(){ pct exec "$1" -- timeout 4 bash -c "echo > /dev/tcp/$APP_IP/$APP_PORT" 2>/dev/null; }
in_ct(){ pct exec "$CT" -- bash -c "$1" 2>/dev/null; }
[ -f "$CA" ] || pct pull "$CT" "$APP_DIR/deploy/certs/ca.crt" "$CA" 2>/dev/null

echo; echo "== Who can reach the app port =="
reach && bad "the hypervisor reaches $APP_PORT" || ok "the hypervisor cannot"
for c in $OTHERS; do
  pct status "$c" 2>/dev/null | grep -q running || continue
  reach_ct "$c" && bad "CT $c reaches $APP_PORT" || ok "CT $c cannot"
done
reach_ct "$PROXY_CT" && ok "the reverse proxy can" || bad "the reverse proxy CANNOT: the site will not load"

echo; echo "== Container =="
s=$(in_ct "docker inspect -f '{{.State.Health.Status}}' $CONTAINER")
[ "$s" = "healthy" ] && ok "$CONTAINER healthy" || bad "$CONTAINER: ${s:-not found}"
b=$(in_ct "docker port $CONTAINER $APP_PORT")
echo "$b" | grep -qE '^0\.0\.0\.0|^\[::\]' && bad "published on all interfaces" || ok "published only on $b"
u=$(in_ct "docker exec $CONTAINER id -u")
[ -n "$u" ] && [ "$u" != "0" ] && ok "app runs as non-root (uid $u)" || bad "app runs as root"

echo; echo "== Firewall =="
r=$(in_ct "iptables -S DOCKER-USER")
echo "$r" | grep -q -- "-s $PROXY_IP/32 -p tcp -m tcp --dport $APP_PORT -j RETURN" && ok "allow rule for the proxy" || bad "allow rule missing"
echo "$r" | grep -q -- "-p tcp -m tcp --dport $APP_PORT -j DROP" && ok "drop rule for everyone else" || bad "drop rule missing"
in_ct "systemctl is-enabled docker-user-allowlist" | grep -q enabled && ok "rules re-applied on boot" || bad "allowlist unit not enabled"

echo; echo "== HTTPS at the proxy =="
c=$(curl -s -m 8 -o /dev/null -w "%{http_code} %{redirect_url}" $R "http://$HOST/")
case "$c" in 30[1278]*https://*) ok "HTTP redirects to HTTPS";; *) bad "HTTP does not redirect ($c)";; esac
curl -s -m 8 --cacert "$CA" $R "https://$HOST/api/health" | grep -q '"ok":true' \
  && ok "certificate valid for $HOST and signed by the internal CA" \
  || bad "certificate does not validate against the internal CA"
curl -sk -m 5 -o /dev/null "https://$PROXY_IP/" 2>/dev/null \
  && warn "proxy answers on a bare IP" \
  || ok "bare-IP connections (no SNI) are rejected"
end=$(echo | openssl s_client -connect "$PROXY_IP:443" -servername "$HOST" 2>/dev/null \
      | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
if [ -z "$end" ]; then bad "could not read the certificate"
else d=$(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
  [ "$d" -gt 30 ] && ok "certificate expires in $d days" || bad "certificate expires in $d days"; fi

echo; echo "== Real client IP (login rate limiting) =="
# 203.0.113.0/24 is TEST-NET-3: reserved for documentation, never a real client.
m="203.0.113.$((RANDOM%250+1))"
curl -sk -m 8 $R -H "X-Forwarded-For: $m" "https://$HOST/api/health" >/dev/null; sleep 2
lg=$(in_ct "docker logs --since 30s $CONTAINER 2>&1")
if echo "$lg" | grep -q "$m"; then bad "the app trusted a forged IP ($m): rate limiting can be bypassed"
elif echo "$lg" | grep -qF "$HYPERVISOR_IP"; then ok "the app sees the real client IP even when lied to"
else warn "could not verify: the request was not logged"; fi

echo; echo "== Secrets =="
[ "$(in_ct "stat -c %a $APP_DIR/.env")" = "600" ] && ok ".env is mode 600" || bad ".env is readable by others"
pw=$(in_ct "grep -E '^APP_PASSWORD=' $APP_DIR/.env | cut -d= -f2-")
if [ -z "$pw" ] || [ "$pw" = "$PLACEHOLDER" ]; then bad "APP_PASSWORD is the example value"
elif [ ${#pw} -lt 12 ]; then warn "APP_PASSWORD is shorter than 12 characters"
else ok "APP_PASSWORD changed (${#pw} characters)"; fi; unset pw
ss=$(in_ct "grep -E '^SESSION_SECRET=' $APP_DIR/.env | cut -d= -f2-")
[ ${#ss} -ge 32 ] && ok "SESSION_SECRET is ${#ss} characters" || bad "SESSION_SECRET too short"; unset ss
in_ct "grep -qE '^COOKIE_SECURE=true' $APP_DIR/.env" && ok "COOKIE_SECURE=true" || bad "COOKIE_SECURE is not true"
k=$(in_ct "stat -c %a $APP_DIR/deploy/certs/ca.key")
if [ -z "$k" ]; then warn "no ca.key found"
elif [ "$k" = "600" ] || [ "$k" = "400" ]; then ok "CA private key is private ($k)"
else bad "CA private key is readable by others ($k)"; fi

echo; echo "== Backups =="
if grep -qE '^\s*all 1' /etc/pve/jobs.cfg 2>/dev/null \
   || grep -E '^\s*vmid' /etc/pve/jobs.cfg 2>/dev/null | grep -qw "$CT"
then ok "CT $CT is in a Proxmox backup job"; else bad "CT $CT is in no backup job"; fi
in_ct "crontab -l" | grep -q backup.sh && ok "nightly database backup scheduled" || warn "no nightly database backup"
echo
