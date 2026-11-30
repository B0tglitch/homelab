#!/bin/bash
# Patch the hypervisor and every running LXC container from the host.
#
#   1. Snapshot every container first, so any update is reversible
#   2. full-upgrade the Proxmox host (plain `upgrade` holds back Proxmox packages)
#   3. apt upgrade inside each running container via `pct exec`
#   4. Pull and recreate Docker Compose services inside each container
#   5. Report whether the host needs a reboot
#
# Containers listed in SKIP_DOCKER are excluded from step 4: they run projects
# with locally built images (`build: .`), which `docker compose pull` cannot fetch.
# Those are updated from source instead (see scripts/apps/update-app.sh).

set -u
SKIP_DOCKER="${SKIP_DOCKER:-114}"
STAMP="preupdate-$(date +%Y%m%d)"

echo "== 1. Snapshots ($STAMP)"
for id in $(pct list | awk 'NR>1 {print $1}'); do
  pct snapshot "$id" "$STAMP" -description "before updating" \
    && echo "  CT $id: ok" || echo "  CT $id: snapshot FAILED"
done

echo; echo "== 2. Host"
apt-get update && apt-get -y full-upgrade
pveversion

echo; echo "== 3. Container packages"
for id in $(pct list | awk 'NR>1 && $2=="running" {print $1}'); do
  echo "----- CT $id"
  pct exec "$id" -- bash -c "apt-get update -qq && DEBIAN_FRONTEND=noninteractive \
    apt-get -y -o Dpkg::Options::=--force-confold upgrade"
done

echo; echo "== 4. Docker images"
for id in $(pct list | awk 'NR>1 && $2=="running" {print $1}'); do
  case " $SKIP_DOCKER " in *" $id "*) echo "----- CT $id (skipped)"; continue;; esac
  echo "----- CT $id"
  pct exec "$id" -- bash -c '
    command -v docker >/dev/null || exit 0
    find /opt /root /srv -maxdepth 3 \
      \( -name "docker-compose.y*ml" -o -name "compose.y*ml" \) 2>/dev/null |
    while read -r f; do
      d=$(dirname "$f"); echo "--> $d"
      cd "$d" && docker compose pull && docker compose up -d
    done'
done

echo; echo "== 5. Pending"
for id in $(pct list | awk 'NR>1 && $2=="running" {print $1}'); do
  n=$(pct exec "$id" -- bash -c "apt list --upgradable 2>/dev/null | grep -vc '^Listing'" 2>/dev/null)
  echo "  CT $id: ${n:-?} packages still pending"
done
[ -f /var/run/reboot-required ] && echo "  HOST NEEDS A REBOOT" || echo "  no reboot required"

echo
echo "Snapshots can be removed once everything is confirmed healthy:"
echo "  for id in \$(pct list | awk 'NR>1 {print \$1}'); do pct delsnapshot \$id $STAMP; done"
