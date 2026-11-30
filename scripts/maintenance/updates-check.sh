#!/bin/bash
# Count pending package updates on the host and in every running container.
# Prints one JSON line, consumed by the n8n "update report" workflow over SSH
# (see n8n/updates-report.js). Read-only: it refreshes package lists, never upgrades.

apt-get update -qq >/dev/null 2>&1
HOST=$(apt list --upgradable 2>/dev/null | grep -v "^Listing" | grep -c .)
REBOOT="no"; [ -f /var/run/reboot-required ] && REBOOT="yes"

OUT=""
for id in $(pct list | awk 'NR>1 && $2=="running" {print $1}'); do
  NAME=$(pct config "$id" | awk -F': ' '/^hostname/{print $2}')
  N=$(pct exec "$id" -- bash -c "apt-get update -qq >/dev/null 2>&1; \
      apt list --upgradable 2>/dev/null | grep -v '^Listing' | grep -c ." 2>/dev/null)
  OUT="$OUT$NAME:${N:-0}|"
done

echo "{\"host\":$HOST,\"reboot\":\"$REBOOT\",\"containers\":\"${OUT%|}\"}"
