#!/bin/bash
# Restrict a Docker-published port to a single source address.
#
# Why DOCKER-USER and not INPUT: a port published by Docker is DNAT-ed in
# PREROUTING and then traverses FORWARD, never INPUT. A rule in INPUT looks
# correct, passes a casual review, and filters nothing. DOCKER-USER is the
# chain Docker guarantees to evaluate before its own rules.
#
# Idempotent: safe to run repeatedly. Docker rebuilds its chains on start,
# so this runs from a systemd unit ordered after docker.service
# (see systemd/docker-user-allowlist.service).

PORT="${PORT:?set PORT}"
ALLOW="${ALLOW:?set ALLOW to the only source IP that may connect (e.g. the reverse proxy)}"

# Insert DROP first, then RETURN above it: -I prepends, so the final order is
#   1. RETURN  traffic from $ALLOW   (continue to Docker's own rules)
#   2. DROP    everything else on $PORT
iptables -C DOCKER-USER -p tcp --dport "$PORT" -j DROP 2>/dev/null \
  || iptables -I DOCKER-USER -p tcp --dport "$PORT" -j DROP
iptables -C DOCKER-USER -p tcp --dport "$PORT" -s "$ALLOW" -j RETURN 2>/dev/null \
  || iptables -I DOCKER-USER -p tcp --dport "$PORT" -s "$ALLOW" -j RETURN

iptables -S DOCKER-USER | grep -- "--dport $PORT"
