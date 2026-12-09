#!/usr/bin/env bash
set -euo pipefail

# lan_inventory_status.sh — publish LAN inventory counts as a status file.
# Runs ON the Firewalla (pi user), hourly from cron/user_crontab, straight from
# the gitops clone, so a merge to main is the deploy (#167).
#
# Reads the same redis device inventory as device_inventory_publish.sh and
# writes COUNTS ONLY (no names, MACs, IPs) to
#   http://pub.lan/status/lan-inventory.json
# which is NAS /volume1/lentago/web/status/lan-inventory.json. epigaea#674's
# Lab Status "Networks" lens reads it. Fields are documented in
# docs/lan-inventory-status.md.
#
# Delivery route: the NAS already exports /volume1/lentago to the LAN over NFS
# (sec=sys, all_squash), so no credential is needed on either side. The script
# mounts the export transiently (sudo, NFSv3, nolock, soft), writes a temp file
# and renames it into place, then unmounts. Nothing stays mounted on the
# appliance between runs, and a dead NAS fails the run instead of hanging it.
#
# Env knobs (optionally from /home/pi/.firewalla/config/lan_inventory.env):
#   SEGMENT_MAP      "intf=Label,…" (default "br0=LAN-1,br1=IoT"); an interface
#                    not listed is reported under its own name
#   ONLINE_WINDOW    seconds since lastActiveTimestamp that count as online (900)
#   NEW_WINDOW       seconds since firstFoundTimestamp that count as new (86400)
#   REDIS_CLI        redis-cli invocation (default "redis-cli")
#   NAS_HOST         NFS server (default 192.168.139.6)
#   NAS_EXPORT       exported path (default /volume1/lentago/web)
#   DRY_RUN          if non-empty, print the JSON to stdout and write nothing

ENV_FILE="/home/pi/.firewalla/config/lan_inventory.env"
if [ -f "${ENV_FILE}" ]; then
  # shellcheck source=/dev/null
  . "${ENV_FILE}"
fi

SEGMENT_MAP="${SEGMENT_MAP:-br0=LAN-1,br1=IoT}"
ONLINE_WINDOW="${ONLINE_WINDOW:-900}"
NEW_WINDOW="${NEW_WINDOW:-86400}"
REDIS_CLI="${REDIS_CLI:-redis-cli}"
NAS_HOST="${NAS_HOST:-192.168.139.6}"
NAS_EXPORT="${NAS_EXPORT:-/volume1/lentago/web}"
OUT_NAME="lan-inventory.json"

# One run at a time: a hung NAS must not stack hourly runs on the appliance.
exec 9>"/home/pi/.firewalla/config/.lan-inventory.lock"
flock -n 9 || { echo "[lan-inventory] previous run still active — skipping" >&2; exit 0; }

command -v jq >/dev/null 2>&1 || { echo "[lan-inventory] FATAL: jq not found" >&2; exit 1; }
command -v "${REDIS_CLI%% *}" >/dev/null 2>&1 || { echo "[lan-inventory] FATAL: redis-cli not found" >&2; exit 1; }

# ── Map interface uuid → interface name (br0, br1, …) ──
IFACES="$(mktemp)"
ROWS="$(mktemp)"
JSON_OUT="$(mktemp)"
MNT=""
cleanup() {
  if [ -n "${MNT}" ] && mountpoint -q "${MNT}" 2>/dev/null; then
    sudo umount "${MNT}" 2>/dev/null || sudo umount -l "${MNT}" 2>/dev/null || true
  fi
  [ -z "${MNT}" ] || sudo rmdir "${MNT}" 2>/dev/null || true
  rm -f "${IFACES}" "${ROWS}" "${JSON_OUT}"
}
trap cleanup EXIT

while IFS= read -r nk; do
  [ -n "$nk" ] || continue
  # shellcheck disable=SC2086
  nname="$($REDIS_CLI hget "$nk" intf 2>/dev/null || true)"
  printf '%s\t%s\n' "${nk#network:uuid:}" "$nname" >> "${IFACES}"
done < <($REDIS_CLI --scan --pattern 'network:uuid:*' 2>/dev/null || true)

# ── One row per device: <intf-uuid> <lastActive> <firstFound> ──
count=0
failed=0
while IFS= read -r key; do
  [ -n "$key" ] || continue
  # shellcheck disable=SC2086
  if vals="$($REDIS_CLI hmget "$key" intf lastActiveTimestamp firstFoundTimestamp 2>/dev/null | tr '\n' '\t')" \
     && [ -n "${vals//[$'\t']/}" ]; then
    printf '%s\n' "$vals" >> "${ROWS}"
    count=$((count + 1))
  else
    failed=$((failed + 1))
  fi
done < <($REDIS_CLI --scan --pattern 'host:mac:*' 2>/dev/null || true)

if [ "$count" -eq 0 ]; then
  echo "[lan-inventory] no host:mac:* keys found — not publishing an empty inventory." >&2
  exit 0
fi

# A degraded redis must not publish a skewed file that looks healthy: refuse
# when more than 5% of device reads failed. The old file then goes stale.
if [ "$failed" -gt 0 ]; then
  echo "[lan-inventory] WARN: ${failed} device read(s) failed (${count} ok)" >&2
  if [ $((failed * 20)) -gt $((count + failed)) ]; then
    echo "[lan-inventory] FATAL: too many redis read failures — not publishing" >&2
    exit 1
  fi
fi

NOW="$(date +%s)"
GENERATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

jq -Rn \
  --arg map "$SEGMENT_MAP" --arg gen "$GENERATED_AT" --argjson now "$NOW" \
  --argjson ow "$ONLINE_WINDOW" --argjson nw "$NEW_WINDOW" \
  --rawfile ifaces "${IFACES}" --rawfile rows "${ROWS}" '
  def num: (tonumber? // 0);
  ($map | split(",") | map(select(contains("=")) | split("=") | {key: .[0], value: .[1]}) | from_entries) as $labels
  | ($ifaces | split("\n") | map(select(length>0) | split("\t") | {key: .[0], value: (.[1] // "")}) | from_entries) as $uuid2if
  | [ $rows | split("\n")[] | select(length>0) | split("\t")
      | { intf: (.[0] // ""), last: (.[1] | num), first: (.[2] | num) } ]
  | map(. + { seg: ( ($uuid2if[.intf] // "") as $n
                     | if $n == "" then "unknown" else ($labels[$n] // $n) end ) })
  | group_by(.seg)
  | map({ key: .[0].seg,
          value: { devices_total: length,
                   devices_online: (map(select($now - .last <= $ow and .last > 0)) | length),
                   new_24h: (map(select(.first > 0 and $now - .first <= $nw)) | length) } })
  | from_entries as $segs
  | { schema: 1, generated_at: $gen,
      online_window_seconds: $ow, new_window_seconds: $nw,
      segments: $segs,
      totals: { devices_total:  ([$segs[].devices_total]  | add // 0),
                devices_online: ([$segs[].devices_online] | add // 0),
                new_24h:        ([$segs[].new_24h]        | add // 0) } }
  ' > "${JSON_OUT}"

if [ -n "${DRY_RUN:-}" ]; then
  cat "${JSON_OUT}"
  exit 0
fi

# ── Deliver: transient NFS mount → temp file → rename → unmount ──
MNT="$(mktemp -d /tmp/lan-inventory-mnt.XXXXXX)"
sudo timeout 30 mount -t nfs -o "vers=3,nolock,soft,timeo=50,retrans=2,addr=${NAS_HOST},mountaddr=${NAS_HOST},mountproto=udp" \
  "${NAS_HOST}:${NAS_EXPORT}" "${MNT}" \
  || { echo "[lan-inventory] FATAL: NFS mount of ${NAS_HOST}:${NAS_EXPORT} failed" >&2; exit 1; }

sudo mkdir -p "${MNT}/status"
TMP_NAME=".${OUT_NAME}.tmp"
trap 'sudo rm -f "${MNT}/status/${TMP_NAME}" 2>/dev/null || true; cleanup' EXIT
sudo timeout 30 cp "${JSON_OUT}" "${MNT}/status/${TMP_NAME}"
sudo chmod 644 "${MNT}/status/${TMP_NAME}"
sudo timeout 30 mv -f "${MNT}/status/${TMP_NAME}" "${MNT}/status/${OUT_NAME}"
echo "[lan-inventory] published ${count} device(s) at ${GENERATED_AT} to ${NAS_HOST}:${NAS_EXPORT}/status/${OUT_NAME}"
