#!/usr/bin/env bash
# runner-lifecycle.sh — manage ephemeral runner targets in Prometheus file_sd
#
# Usage:
#   runner-lifecycle.sh register   <name> <host:port>
#   runner-lifecycle.sh deregister <name>
#
# The <name> becomes the filename (name.json) inside FILE_SD_DIR.
# Prometheus polls that directory every 15 s and picks up changes automatically.
#
# Run on the monitoring host as root or with sudo.

set -euo pipefail

FILE_SD_DIR="/opt/monitoring/prometheus/file_sd"
FILE_SD_RUNNER_DIR="/opt/monitoring/prometheus/file_sd/runner_metrics"

usage() {
    cat <<EOF
Usage:
  $(basename "$0") register   <name> <host:port>
  $(basename "$0") deregister <name>

Examples:
  $(basename "$0") register   sim-runner-01 192.168.133.150:9100
  $(basename "$0") deregister sim-runner-01
EOF
    exit 1
}

cmd="${1:-}"

case "$cmd" in
  register)
    [[ $# -eq 3 ]] || usage
    NAME="$2"
    TARGET="$3"
    OUTFILE="${FILE_SD_DIR}/${NAME}.json"

    mkdir -p "$FILE_SD_DIR"
    cat > "$OUTFILE" <<JSONEOF
[
  {
    "targets": ["${TARGET}"],
    "labels": {
      "instance": "${NAME}",
      "runner_name": "${NAME}"
    }
  }
]
JSONEOF
    echo "[$(date -Iseconds)] REGISTERED   ${NAME} → ${TARGET}  (${OUTFILE})"

    RUNNER_IP="${TARGET%:*}"
    RUNNER_METRICS_OUTFILE="${FILE_SD_RUNNER_DIR}/${NAME}.json"
    mkdir -p "$FILE_SD_RUNNER_DIR"
    cat > "$RUNNER_METRICS_OUTFILE" <<JSONEOF
[
  {
    "targets": ["${RUNNER_IP}:9252"],
    "labels": {
      "runner_name": "${NAME}"
    }
  }
]
JSONEOF
    echo "[$(date -Iseconds)] REGISTERED   ${NAME} → ${RUNNER_IP}:9252  (${RUNNER_METRICS_OUTFILE})"
    ;;

  deregister)
    [[ $# -eq 2 ]] || usage
    NAME="$2"
    FILE="${FILE_SD_DIR}/${NAME}.json"

    if [[ -f "$FILE" ]]; then
      rm -f "$FILE"
      echo "[$(date -Iseconds)] DEREGISTERED ${NAME}  (${FILE} removed)"
    else
      echo "[$(date -Iseconds)] WARNING: no registration file found for '${NAME}' — nothing to remove"
    fi

    RUNNER_METRICS_FILE="${FILE_SD_RUNNER_DIR}/${NAME}.json"
    if [[ -f "$RUNNER_METRICS_FILE" ]]; then
      rm -f "$RUNNER_METRICS_FILE"
      echo "[$(date -Iseconds)] DEREGISTERED ${NAME}  (${RUNNER_METRICS_FILE} removed)"
    else
      echo "[$(date -Iseconds)] WARNING: no runner-metrics file found for '${NAME}' — nothing to remove"
    fi
    ;;

  *)
    usage
    ;;
esac
