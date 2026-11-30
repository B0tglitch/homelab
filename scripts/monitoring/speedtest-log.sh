#!/bin/bash
# Run a speed test against a fixed server and append the result to a CSV.
# Prints a JSON line for the n8n workflow that alerts on degradation.
#
# Requires the official Ookla CLI (`speedtest`), not the Debian `speedtest-cli`
# package: they conflict over /usr/bin/speedtest and the Debian one picks
# servers by geography badly from small islands.
#
# Pin a server with SERVER_ID (`speedtest -L` lists nearby ones). Letting the
# CLI choose makes day-to-day results incomparable.

SERVER_ID="${SERVER_ID:?set SERVER_ID to a nearby Ookla server id}"
LOG="${LOG:-/var/log/speedtest.csv}"

R=$(speedtest -s "$SERVER_ID" -f json --accept-license --accept-gdpr 2>/dev/null)
[ -z "$R" ] && echo '{"error":"no result"}' && exit 0

DL=$(echo "$R"   | jq -r '.download.bandwidth * 8 / 1000000 | floor')
UL=$(echo "$R"   | jq -r '.upload.bandwidth * 8 / 1000000 | floor')
PING=$(echo "$R" | jq -r '.ping.latency | floor')
LOSS=$(echo "$R" | jq -r '.packetLoss // 0')
DATE=$(date '+%Y-%m-%d %H:%M')

echo "$DATE,$DL,$UL,$PING,$LOSS" >> "$LOG"
echo "{\"date\":\"$DATE\",\"download\":$DL,\"upload\":$UL,\"ping\":$PING,\"loss\":$LOSS}"
