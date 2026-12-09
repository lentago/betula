#!/bin/bash
# =============================================================================
# Fluent Bit Health Check
#
# Runs every 5 minutes via cron. Inspects recent Fluent Bit output and, if it's
# only producing errors (or the container is stopped), restarts it to clear
# wedged state.
#
# Also runs a delivery-based liveness check (#86): if Zeek is producing logs
# but Fluent Bit has touched none of the Zeek tail DBs under fluent-bit-data/
# (incl. *.db-wal) for DELIVERY_STALL_MIN minutes, the Zeek inputs are wedged
# silently (no errors logged, so the log-based checks below can't see it). The
# container is then recreated through the start script, which clears the tail
# DBs; a plain restart would keep the stale positions (#171). A container
# started less than DELIVERY_STALL_MIN minutes ago is never touched by this check.
#
# Catches all known failure modes:
#   - DNS resolution failures wedging the connection pool
#   - Upstream outage recovery (errors resolved but flushes stuck)
#   - Stale connections after network changes
#   - Boot race: tail inputs wedged because Zeek logs weren't ready (#86)
#   - Zeek tail inputs stuck after a restart while ACL keeps flowing (#171)
#
# Install location: /home/pi/.firewalla/config/fluent_bit_healthcheck.sh
# =============================================================================

set -euo pipefail

CONTAINER_NAME="betula-fluent-bit"
# The container was named fluent-bit-axiom until #89. While that rename rolls
# out, a running legacy container counts as the pipeline, so this check never
# starts a second Fluent Bit next to it.
LEGACY_CONTAINER_NAME="fluent-bit-axiom"
readonly START_SCRIPT="/home/pi/.firewalla/config/post_main.d/start_log_shipping.sh"
LOGFILE="/home/pi/.firewalla/config/fluent-bit-healthcheck.log"
CHECK_WINDOW="5m"
readonly DATA_DIR="/home/pi/.firewalla/config/fluent-bit-data"
readonly ZEEK_DIR="/bspool/manager"
readonly ZEEK_FRESH_MIN=2
readonly DELIVERY_STALL_MIN=15
readonly LOG_MAX_BYTES=1048576

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') [healthcheck] $1" >> "$LOGFILE"
}

rotate_log() {
    if [[ -f "$LOGFILE" ]]; then
        local size
        size=$(stat -c%s "$LOGFILE")
        if (( size >= LOG_MAX_BYTES )); then
            mv "$LOGFILE" "${LOGFILE}.1"
        fi
    fi
}

rotate_log

# --- Is the container even running? ------------------------------------------
# A docker failure reads as "nothing running", which hands off to the start
# script (it waits for the daemon), as before.
RUNNING=$(sudo docker ps --format '{{.Names}}' 2>/dev/null || true)
if grep -qx "$CONTAINER_NAME" <<< "$RUNNING" \
    && grep -qx "$LEGACY_CONTAINER_NAME" <<< "$RUNNING"; then
    # Two Fluent Bits would ship every line twice and share the tail DBs. The
    # start script removes both names and starts one.
    log "WARNING: both ${CONTAINER_NAME} and ${LEGACY_CONTAINER_NAME} are running — restarting as one via post_main.d script"
    sudo "$START_SCRIPT" 2>&1 | tee -a "$LOGFILE" >/dev/null
    exit 0
fi
if ! grep -qx "$CONTAINER_NAME" <<< "$RUNNING"; then
    if grep -qx "$LEGACY_CONTAINER_NAME" <<< "$RUNNING"; then
        CONTAINER_NAME="$LEGACY_CONTAINER_NAME"  # check the running legacy container (#89)
    else
        log "Container not running — starting via post_main.d script"
        sudo "$START_SCRIPT" 2>&1 | tee -a "$LOGFILE" >/dev/null
        exit 0
    fi
fi

# --- Delivery-based liveness (#86) -------------------------------------------
# Must run before the "silence is healthy" exit below: a wedged Fluent Bit logs
# nothing at all. Zeek producing + no Fluent Bit state writes = not delivering.
# Only the Zeek tail DBs count as delivery. The ACL input keeps acl.db in the
# same directory and goes on writing it while every Zeek input is stuck, which
# hid a three-day Zeek outage from this check (#171).
zeek_state_recent() {  # zeek_state_recent <minutes>
    [ -n "$(find "$DATA_DIR" -maxdepth 1 -type f -name '*.db*' ! -name 'acl.db*' -mmin "-$1" -print -quit 2>/dev/null)" ]
}
# Freshness counts only the logs Fluent Bit tails (fluent-bit.conf), so a Zeek
# file nothing reads, such as stats.log, can't make a quiet network look stuck.
zeek_tailed_fresh() {  # zeek_tailed_fresh <minutes>
    [ -n "$(find "$ZEEK_DIR" -maxdepth 1 -type f \( -name dns.log -o -name conn.log \
        -o -name ssl.log -o -name http.log -o -name files.log -o -name notice.log \
        -o -name weird.log \) -mmin "-$1" -print -quit 2>/dev/null)" ]
}

STARTED_AT=$(sudo docker inspect -f '{{.State.StartedAt}}' "$CONTAINER_NAME" 2>/dev/null || true)
STARTED_EPOCH=$(date -d "$STARTED_AT" +%s 2>/dev/null || true)
# Unparseable start time → skip the check rather than risk a restart loop.
if [[ "$STARTED_EPOCH" =~ ^[0-9]+$ ]] \
    && (( $(date +%s) - STARTED_EPOCH >= DELIVERY_STALL_MIN * 60 )) \
    && zeek_tailed_fresh "$ZEEK_FRESH_MIN" \
    && ! zeek_state_recent "$DELIVERY_STALL_MIN"; then
    log "WARNING: Zeek logs are fresh but no Zeek tail DB in ${DATA_DIR} changed in ${DELIVERY_STALL_MIN} min — recreating via post_main.d script"
    # The start script clears the tail DBs before it starts the container; a
    # docker restart would resume from the same stale positions (#171). Zeek is
    # fresh here, so the script's Zeek wait returns at once (cf. #164).
    if ! sudo "$START_SCRIPT" 2>&1 | tee -a "$LOGFILE" >/dev/null; then
        log "ERROR: start script failed while recreating for a delivery stall"
        exit 1
    fi
    log "Container recreated (reason: delivery stalled)"
    exit 0
fi

# --- Get recent logs ---------------------------------------------------------
RECENT_LOGS=$(sudo docker logs --since "$CHECK_WINDOW" "$CONTAINER_NAME" 2>&1)

# Silence is healthy — a steady-state Fluent Bit logs nothing between the
# startup banner and any errors. Exit before the counting pipelines below,
# which cannot handle empty input under pipefail.
if [ -z "$RECENT_LOGS" ]; then
    exit 0
fi

# --- Check for successful activity -------------------------------------------
# Silence is healthy: Fluent Bit logs nothing when flushes succeed quietly.
# No-data detection (extended gap with zero events reaching Loki) is handled
# by external Grafana Cloud alerting, not this script.
# Fluent Bit doesn't log successful flushes at "warn" level, but it DOES
# stay quiet when things are working. Errors are loud. So the logic is:
#   - If we see errors AND nothing else → stuck
#   - If we see only the startup banner → just restarted, give it time
#   - If we see errors mixed with normal operation → recovering, leave it

# grep -c prints "0" itself on no match (exiting 1) — `|| true` satisfies
# set -e without appending a second "0" line, which breaks the arithmetic
# and integer comparisons below.
ERROR_COUNT=$(echo "$RECENT_LOGS" | grep -c '\[error\]' 2>/dev/null || true)
WARN_COUNT=$(echo "$RECENT_LOGS" | grep -c '\[ warn\]' 2>/dev/null || true)
# shellcheck disable=SC2034  # tracked for future use
RETRY_COUNT=$(echo "$RECENT_LOGS" | grep -c 'retry in' 2>/dev/null || true)

# If there are retries happening, Fluent Bit is actively trying but failing
# Check if ALL recent lines are errors/warnings (no successful flushes)
# `|| true`: grep -c exits 1 if every line is blank, which pipefail would
# otherwise turn into a script-killing failure; it still prints 0.
TOTAL_LINES=$(echo "$RECENT_LOGS" | grep -vc '^\s*$' || true)
ERROR_LINES=$((ERROR_COUNT + WARN_COUNT))

# --- Decision logic ----------------------------------------------------------

# If the only output is the startup banner, it just restarted — skip
if echo "$RECENT_LOGS" | grep -q "Fluent Bit v" && [ "$ERROR_COUNT" -eq 0 ]; then
    # Healthy or just started — no action needed
    exit 0
fi

# If there are zero errors, everything is fine
if [ "$ERROR_COUNT" -eq 0 ]; then
    exit 0
fi

# If errors make up more than 80% of all output lines, it's stuck
if [ "$TOTAL_LINES" -gt 0 ]; then
    ERROR_RATIO=$((ERROR_LINES * 100 / TOTAL_LINES))
    if [ "$ERROR_RATIO" -gt 80 ]; then
        log "WARNING: ${ERROR_RATIO}% error rate (${ERROR_LINES}/${TOTAL_LINES} lines) — restarting"
        log "Last errors: $(echo "$RECENT_LOGS" | grep '\[error\]' | tail -3)"
        # shellcheck disable=SC2024  # redirect runs as the invoking (pi) user, which
        # already owns LOGFILE — only the docker command itself needs sudo (#48).
        sudo docker restart "$CONTAINER_NAME" >> "$LOGFILE" 2>&1
        log "Container restarted (reason: high error rate)"
        exit 0
    fi
fi

# Errors present but not dominant — Fluent Bit is probably recovering on its own
log "INFO: ${ERROR_COUNT} errors in last ${CHECK_WINDOW} but container appears to be recovering"
