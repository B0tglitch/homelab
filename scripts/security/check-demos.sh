#!/bin/bash
# Posture check for the demo environment. Runs INSIDE the demo container.
#
# Run it once with every site stopped and once with sites running: the
# difference between the two outputs is exactly the attack surface.

HYPERVISOR="${HYPERVISOR:?set HYPERVISOR to the Proxmox host IP}"
LAN_HOST="${LAN_HOST:?set LAN_HOST to any other internal service IP}"
LAN_PORT="${LAN_PORT:-80}"
PANEL_PORT="${PANEL_PORT:-8080}"
BASE="${BASE:-/opt/demos}"

ok(){  printf "  \033[32mOK\033[0m     %s\n" "$1"; }
bad(){ printf "  \033[31mFAIL\033[0m   %s\n" "$1"; }
warn(){ printf "  \033[33mWARN\033[0m   %s\n" "$1"; }
reach(){ timeout 3 bash -c "echo > /dev/tcp/$1/$2" 2>/dev/null; }

echo; echo "== Network isolation =="
reach "$HYPERVISOR" 8006 && bad "can reach the hypervisor" || ok "cannot reach the hypervisor"
reach "$LAN_HOST" "$LAN_PORT" && bad "can reach the LAN" || ok "cannot reach the rest of the LAN"
curl -s -m 8 -o /dev/null https://cloudflare.com \
  && ok "outbound internet works (tunnels can connect)" \
  || bad "no outbound internet"
iptables -S INPUT 2>/dev/null | grep -q -- "--dport $PANEL_PORT -j REJECT" \
  && ok "control panel restricted to the admin hosts" \
  || warn "control panel port $PANEL_PORT is open to the whole LAN"

echo; echo "== Docker published ports =="
P=$(docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null | grep -E '0\.0\.0\.0|\[::\]')
if [ -z "$P" ]; then ok "no container publishes a host port"
else bad "published ports:"; echo "$P" | sed 's/^/         /'; fi

echo; echo "== Projects =="
for d in "$BASE"/*/; do
  s=$(basename "$d"); [ -f "$d/.env" ] || continue
  if [ -n "$(cd "$d" && docker compose ps -q 2>/dev/null)" ]; then st="RUNNING"; else st="stopped"; fi
  echo "  --- $s [$st]"
  [ "$(stat -c %a "$d/.env")" = "600" ] && ok "  .env is mode 600" || bad "  .env is readable by others"
  pw=$(grep -E '^DEMO_PASSWORD=' "$d/.env" | cut -d= -f2-)
  if [ -n "$pw" ]; then ok "  demo password set"
  elif [ "$st" = "RUNNING" ]; then bad "  RUNNING WITHOUT A PASSWORD: anyone with the link can see it"
  else warn "  no DEMO_PASSWORD (set one before starting it)"; fi
  unset pw
  grep -qE '^ENVIRONMENT=production' "$d/.env" \
    && warn "  running in production mode" \
    || ok "  demo mode (noindex, not crawlable)"
  if [ "$st" = "RUNNING" ]; then
    u=$(cd "$d" && docker compose logs --tail=300 cloudflared 2>&1 \
        | grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' | tail -1)
    [ -n "$u" ] && echo "         exposed at: $u"
  fi
done
echo
