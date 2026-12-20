#!/usr/bin/env bash
set -euo pipefail

# interface_stats_publish.sh — the Firewalla port-counter collector.
# Runs ON the Firewalla (pi user), every minute from cron/user_crontab, straight
# from the gitops clone (like device_inventory_publish.sh) so a merge to main is
# the deploy. Reads the kernel's per-port counters, link state and negotiated
# speed from sysfs and pushes them to Grafana Cloud Loki as the
# log_source="firewalla_interfaces" stream, with the same HTTPS endpoint and
# credentials Fluent Bit uses for the Zeek/ACL streams.
#
# Why logs and not Prometheus metrics: the box holds a logs credential only, and
# Loki is this client's sole destination (ADR-0004). drosera turns the counters
# into rates at query time with LogQL rate_counter(), so nothing here computes a
# rate and a reboot (counters back to zero) needs no handling.
#
# Stream contract (one stream, one line per port per run):
#   labels  { log_source="firewalla_interfaces", cluster="lentago-lab" }
#   line    {"iface":"eth0","rx_bytes":N,"tx_bytes":N,"rx_packets":N,
#            "tx_packets":N,"rx_errors":N,"tx_errors":N,"rx_dropped":N,
#            "tx_dropped":N,"speed_mbps":N,"carrier":0|1,"operstate":"up"}
#   The port name stays in the line, never a label (ADR-0006). There is no
#   job label, as on the device-inventory stream: job="firewalla" marks what
#   Fluent Bit ships, and a cron push carrying it would keep a "Firewalla logs
#   stopped" check quiet while Fluent Bit is down. rx_* is what the Firewalla received on that
#   port, tx_* what it sent. speed_mbps is 0 when the port has no link. drosera's
#   network map reads iface, rx_bytes, tx_bytes, speed_mbps and carrier, so
#   change those only with a matching drosera change.
#
# Deps: jq, curl (both present on the box). No sudo.
#
# Credentials: GRAFANA_CLOUD_LOGS_HOST / _USER / _TOKEN, read (not sourced)
# from Fluent Bit's 0600 /home/pi/.firewalla/config/log_shipping.env. The
# token goes to curl on stdin, never on the command line where `ps` shows it.
#
# Env knobs (optionally from /home/pi/.firewalla/config/interface_stats.env):
#   CLUSTER     cluster label (default lentago-lab, matching Fluent Bit)
#   IFACES      space-separated ports to report (default: every interface with
#               a hardware device behind it, which is eth0-eth3 on a Gold SE;
#               bridges, VLANs, tunnels and docker interfaces are left out)
#   SYSFS_NET   sysfs network directory (default /sys/class/net; for tests)
#   DRY_RUN     if non-empty, print the payload to stdout instead of pushing
#   VERBOSE     if non-empty, log a line on success (silent otherwise: this
#               runs 1,440 times a day)

# ── Config ──────────────────────────────────────────────────────────────────
ENV_FILE="/home/pi/.firewalla/config/interface_stats.env"
if [ -f "${ENV_FILE}" ]; then
  # shellcheck source=/dev/null
  . "${ENV_FILE}"
fi

CLUSTER="${CLUSTER:-lentago-lab}"
SYSFS_NET="${SYSFS_NET:-/sys/class/net}"

# Read only the three Loki keys from Fluent Bit's env file rather than sourcing
# it: it is a docker-style KEY=value file, not a script we own line by line.
LOG_SHIPPING_ENV="/home/pi/.firewalla/config/log_shipping.env"
env_value() {
  # Last KEY=value line; strip a trailing CR and one layer of surrounding quotes.
  # A missing file must yield an empty value, not end the script here (sed's
  # exit 2 under pipefail would), so the FATAL below can say what is wrong.
  { sed -n "s/^${1}=//p" "${LOG_SHIPPING_ENV}" 2>/dev/null || true; } | tail -1 \
    | tr -d '\r' | sed -e 's/^["'"'"']//' -e 's/["'"'"']$//'
}
LOKI_HOST="${GRAFANA_CLOUD_LOGS_HOST:-$(env_value GRAFANA_CLOUD_LOGS_HOST)}"
LOKI_USER="${GRAFANA_CLOUD_LOGS_USER:-$(env_value GRAFANA_CLOUD_LOGS_USER)}"
LOKI_TOKEN="${GRAFANA_CLOUD_LOGS_TOKEN:-$(env_value GRAFANA_CLOUD_LOGS_TOKEN)}"
PUSH_URL="https://${LOKI_HOST}/loki/api/v1/push"

# ── Prerequisites ───────────────────────────────────────────────────────────
for dep in jq curl; do
  command -v "$dep" >/dev/null 2>&1 || { echo "[interface-stats] FATAL: '$dep' not found in PATH" >&2; exit 1; }
done
[ -d "${SYSFS_NET}" ] || { echo "[interface-stats] FATAL: ${SYSFS_NET} is not a directory" >&2; exit 1; }

# ── Which ports ─────────────────────────────────────────────────────────────
if [ -z "${IFACES:-}" ]; then
  IFACES=""
  for dir in "${SYSFS_NET}"/*; do
    # A `device` entry means a hardware port; virtual interfaces have none.
    [ -e "${dir}/device" ] && IFACES="${IFACES} ${dir##*/}"
  done
fi

# read_int <file> — print the integer in <file>, or 0 when it is missing,
# unreadable or not a non-negative integer. `speed` fails with EINVAL on a port
# without link and reads -1 on some drivers.
read_int() {
  local value=""
  value="$(cat "$1" 2>/dev/null || true)"
  case "$value" in
    ''|*[!0-9]*) echo 0 ;;
    *) echo "$value" ;;
  esac
}

# ── Collect one JSON line per port ──────────────────────────────────────────
LINES_FILE="$(mktemp)"
PAYLOAD_FILE="$(mktemp)"
trap 'rm -f "${LINES_FILE}" "${PAYLOAD_FILE}"' EXIT

port_count=0
for iface in ${IFACES}; do
  dir="${SYSFS_NET}/${iface}"
  [ -d "${dir}/statistics" ] || { echo "[interface-stats] WARN: no counters for ${iface}, skipped" >&2; continue; }
  operstate="$(cat "${dir}/operstate" 2>/dev/null || echo unknown)"
  jq -cn \
    --arg iface "$iface" --arg operstate "$operstate" \
    --argjson rx_bytes "$(read_int "${dir}/statistics/rx_bytes")" \
    --argjson tx_bytes "$(read_int "${dir}/statistics/tx_bytes")" \
    --argjson rx_packets "$(read_int "${dir}/statistics/rx_packets")" \
    --argjson tx_packets "$(read_int "${dir}/statistics/tx_packets")" \
    --argjson rx_errors "$(read_int "${dir}/statistics/rx_errors")" \
    --argjson tx_errors "$(read_int "${dir}/statistics/tx_errors")" \
    --argjson rx_dropped "$(read_int "${dir}/statistics/rx_dropped")" \
    --argjson tx_dropped "$(read_int "${dir}/statistics/tx_dropped")" \
    --argjson speed_mbps "$(read_int "${dir}/speed")" \
    --argjson carrier "$(read_int "${dir}/carrier")" '
    { iface: $iface, rx_bytes: $rx_bytes, tx_bytes: $tx_bytes,
      rx_packets: $rx_packets, tx_packets: $tx_packets,
      rx_errors: $rx_errors, tx_errors: $tx_errors,
      rx_dropped: $rx_dropped, tx_dropped: $tx_dropped,
      speed_mbps: $speed_mbps, carrier: $carrier, operstate: $operstate }' >> "${LINES_FILE}"
  port_count=$((port_count + 1))
done

if [ "$port_count" -eq 0 ]; then
  echo "[interface-stats] FATAL: no ports found under ${SYSFS_NET} (IFACES='${IFACES}')" >&2
  exit 1
fi

# ── Assemble the payload and push once ──────────────────────────────────────
# One timestamp for the whole run: the ports are read within a few
# milliseconds of each other, and Loki keeps entries that share a timestamp as
# long as their lines differ (each line names a different port). The timestamp
# stays a string end to end, because jq 1.6 rounds integers above 2^53.
TS_NS="$(date +%s%N)"
jq -cs --arg ts "$TS_NS" --arg cluster "$CLUSTER" '
  { streams: [ {
      stream: { log_source: "firewalla_interfaces", cluster: $cluster },
      values: map([ $ts, tojson ])
  } ] }' "${LINES_FILE}" > "${PAYLOAD_FILE}"

if [ -n "${DRY_RUN:-}" ]; then
  echo "[interface-stats] DRY_RUN: ${port_count} port(s); payload for ${PUSH_URL}:" >&2
  cat "${PAYLOAD_FILE}"
  exit 0
fi

if [ -z "${LOKI_HOST}" ] || [ -z "${LOKI_USER}" ] || [ -z "${LOKI_TOKEN}" ]; then
  echo "[interface-stats] FATAL: GRAFANA_CLOUD_LOGS_HOST/_USER/_TOKEN not set and not found in ${LOG_SHIPPING_ENV}" >&2
  exit 1
fi

# Basic auth via a curl config on stdin (-K -), so the token never appears in
# the process list. The time limit stays well under the one-minute cron period
# so a slow push never overlaps the next run; a missed minute only widens one
# rate window.
http_code="$(printf 'user = "%s:%s"\n' "${LOKI_USER}" "${LOKI_TOKEN}" \
  | curl -sS -K - -o /dev/null -w '%{http_code}' \
      --max-time 20 --retry 1 --retry-delay 3 \
      -X POST "${PUSH_URL}" \
      -H 'Content-Type: application/json' \
      --data-binary "@${PAYLOAD_FILE}")" \
  || { echo "[interface-stats] $(date -u +%FT%TZ) FATAL: push to ${PUSH_URL} failed (curl error)" >&2; exit 1; }

# Loki returns 204 No Content on a successful push.
case "$http_code" in
  204|200)
    if [ -n "${VERBOSE:-}" ]; then
      echo "[interface-stats] pushed ${port_count} port(s) to ${PUSH_URL} (HTTP ${http_code})"
    fi
    ;;
  *)
    echo "[interface-stats] $(date -u +%FT%TZ) FATAL: push to ${PUSH_URL} returned HTTP ${http_code}" >&2
    exit 1
    ;;
esac
