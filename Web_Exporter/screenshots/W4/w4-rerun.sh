#!/usr/bin/env bash
# Written with the help of Claude (Anthropic); reviewed, adapted and run by the author.
# w4-rerun.sh - W4 rerun: Gitaly outage against the GitLab API
#
#   Phase A  single-request probes: control (Gitaly up) -> stop -> cache flush
#            -> two probe rounds -> restart -> recovery polling
#   Phase B  sustained siege load across one Gitaly outage per value in OUTAGES
#            (default 120 s = the May design, and 30 s = test of the
#            reconnect-backoff hypothesis for the post-restart error tail)
#
# Everything lands in ./w4-rerun-<timestamp>/ :
#   preflight.txt, timeline.txt, probes.csv, siege-*.txt, siege-urls.txt,
#   prometheus-config.json, prometheus-rules.json, prom-*.json, loki-*.json,
#   api_json-repository.log, gitaly-current.log, workhorse-current.log,
#   exceptions_json.log,
#   exporter-after.txt
#
# Run on VM3 (load generator). VM1 is reached over SSH and needs
# passwordless sudo for the SSH user.
#
#   export PAT=<personal access token, read_api scope>
#   ./w4-rerun.sh                     # phase A + phase B (120 s, 30 s)
#   RUN_B=0 ./w4-rerun.sh             # phase A only (~10 min incl. cooldown)
#   OUTAGES="120" ./w4-rerun.sh       # phase B with the May outage length only
#   FLUSH=flushall ./w4-rerun.sh      # if rake cache:clear proves insufficient
#
# If the script is interrupted while Gitaly is down, the EXIT trap restarts it.

set -uo pipefail

: "${PAT:?export PAT=<token with read_api scope> first}"

GITLAB="${GITLAB:-http://gitlab-server}"
VM1="${VM1:-gitlab-server}"                    # ssh target for the GitLab server
PROM="${PROM:-http://192.168.133.140:9090}"
LOKI="${LOKI:-http://192.168.133.140:3100}"
PROJECT="${PROJECT:-1}"
FILE="${FILE:-README.md}"
REF="${REF:-}"                                 # empty = project default branch
FLUSH="${FLUSH:-rake}"                         # rake | flushall | none (phase A)
OUTAGES="${OUTAGES:-120 30}"                   # phase B outage lengths (s)
PRE="${PRE:-50}"                               # healthy load before the stop
POST="${POST:-120}"                            # load after the restart
COOLDOWN="${COOLDOWN:-420}"                    # lets the 5 min alert window empty
RUN_A="${RUN_A:-1}"
RUN_B="${RUN_B:-1}"

OUT="w4-rerun-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
CSV="$OUT/probes.csv"
TIMELINE="$OUT/timeline.txt"
API="$GITLAB/api/v4/projects/$PROJECT"
SIEGE_PID=""
GITALY_DOWN=0
BAD=0

ts()   { date --iso-8601=seconds; }
mark() { printf '%s  %s\n' "$(ts)" "$1" | tee -a "$TIMELINE"; }
vm1()  { ssh -o BatchMode=yes "$VM1" "$@"; }

gitaly_stop() {
  GITALY_DOWN=1
  mark "gitaly STOP issued"
  vm1 "sudo gitlab-ctl stop gitaly" >/dev/null
  mark "gitaly STOP done"
}
gitaly_start() {
  mark "gitaly START issued"
  vm1 "sudo gitlab-ctl start gitaly" >/dev/null
  GITALY_DOWN=0
  mark "gitaly START done"
}

cleanup() {
  [[ -n $SIEGE_PID ]] && kill "$SIEGE_PID" 2>/dev/null
  if (( GITALY_DOWN )); then echo "abort: restarting Gitaly"; gitaly_start; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ------------------------------------------------------------- preflight ---
preflight() {
  mark "preflight"
  command -v siege >/dev/null || { echo "siege is not installed on this host"; exit 1; }
  vm1 true             || { echo "cannot ssh to $VM1"; exit 1; }
  vm1 "sudo -n true"   || { echo "passwordless sudo on $VM1 is required"; exit 1; }

  # Clock check: VM1 log timestamps and VM4 sample timestamps must match VM3.
  # Loki rejects lines more than 10 min in the future (creation_grace_period).
  local off_vm1 off_prom
  off_vm1=$(( $(vm1 date +%s) - $(date +%s) ))
  off_prom=$(( $(curl -s "$PROM/api/v1/query?query=time()" | grep -oE '\[[0-9]+' | tr -d '[') - $(date +%s) ))
  echo "clock offset VM1-VM3: ${off_vm1}s, Prometheus(VM4)-VM3: ${off_prom}s" | tee -a "$TIMELINE"
  if (( off_vm1 > 2 || off_vm1 < -2 || off_prom > 2 || off_prom < -2 )); then
    echo "ABORT: clocks differ by more than 2 s - fix NTP first"; exit 1
  fi

  local branch
  branch=$(curl -s -H "PRIVATE-TOKEN: $PAT" "$API" \
           | grep -oE '"default_branch":"[^"]*"' | cut -d'"' -f4)
  [[ -n $branch ]] || { echo "cannot read project $PROJECT - check PAT and PROJECT"; exit 1; }
  REF="${REF:-$branch}"

  {
    echo "### GitLab version (VM1)";           vm1 "head -1 /opt/gitlab/version-manifest.txt"
    echo "### gitlab-ce installs/upgrades";    vm1 "zgrep -h -E 'Start-Date|gitlab-ce' /var/log/apt/history.log* | grep -B1 gitlab-ce"
    echo "### apt holds (VM1)";                vm1 "apt-mark showhold"
    echo "### NTP synchronized VM1 / VM3";     vm1 "timedatectl show -p NTPSynchronized --value"; timedatectl show -p NTPSynchronized --value
    echo "### http_requests_total label form"; vm1 "curl -s 127.0.0.1:8083/metrics | grep -m6 '^http_requests_total'"
    echo "### exception series present (count of lines)"
    vm1 "curl -s 127.0.0.1:8083/metrics | grep -cE '^(gitlab_transaction_event_rails_exception_total|rack_uncaught_errors_total)'"
    echo "### gitaly status";                  vm1 "sudo gitlab-ctl status gitaly"
    echo "### project";                        curl -s -H "PRIVATE-TOKEN: $PAT" "$API" | grep -oE '"(path_with_namespace|default_branch)":"[^"]*"'
    echo "### probe ref: $REF"
    echo "### siege";                          siege -V 2>&1 | head -1
  } 2>&1 | tee "$OUT/preflight.txt"

  curl -s "$PROM/api/v1/status/config" > "$OUT/prometheus-config.json"
  curl -s "$PROM/api/v1/rules"         > "$OUT/prometheus-rules.json"

  ENDPOINTS=(
    "repository/branches"
    "repository/tags"
    "repository/commits"
    "repository/tree?ref=$REF"
    "repository/files/$FILE?ref=$REF"
  )
  # The exact May URL. If the default branch is not "main", this request
  # tells you whether the May 404 was masking or simply a missing ref.
  MAY_EP="repository/files/$FILE?ref=main"
  [[ $REF != main ]] && ENDPOINTS+=("$MAY_EP")

  echo 'timestamp,phase,endpoint,status,seconds,correlation_id,body_start' > "$CSV"
}

# One request per endpoint; sets BAD = number of non-2xx (May URL excluded
# from BAD when the default branch is not main, because 404 is legitimate).
probe() {
  local ep line code t rid msg hdr body
  hdr=$(mktemp); body=$(mktemp); BAD=0
  for ep in "${ENDPOINTS[@]}"; do
    line=$(curl -sS -o "$body" -D "$hdr" -H "PRIVATE-TOKEN: $PAT" \
                -w '%{http_code} %{time_total}' "$API/$ep" 2>/dev/null)
    code=${line%% *}; t=${line##* }
    rid=$(tr -d '\r' < "$hdr" | awk 'tolower($1)=="x-request-id:" {print $2}')
    msg=$(head -c 80 "$body" | tr ',\n\r' ';  ')
    printf '%s,%s,%s,%s,%s,%s,%s\n' "$(ts)" "$1" "$ep" "$code" "$t" "${rid:-none}" "$msg" \
      | tee -a "$CSV"
    if ! [[ $ep == "$MAY_EP" && $REF != main ]]; then
      [[ $code == 2* ]] || BAD=$((BAD + 1))
    fi
  done
  rm -f "$hdr" "$body"
}

# --------------------------------------------------------------- phase A ---
phase_a() {
  mark "PHASE A: control probe, Gitaly up"
  probe control
  if (( BAD > 0 )); then
    mark "ABORT: $BAD endpoint(s) not 2xx with Gitaly up; nothing can be attributed to Gitaly"
    exit 1
  fi

  gitaly_stop
  sleep 5
  # Flush AFTER the stop: with Gitaly down nothing can refill the repository cache.
  case $FLUSH in
    rake)     mark "cache flush: gitlab-rake cache:clear"
              vm1 "sudo gitlab-rake cache:clear" >/dev/null ;;
    flushall) mark "cache flush: gitlab-redis-cli FLUSHALL (drops sessions and Sidekiq queues too)"
              vm1 "sudo gitlab-redis-cli flushall" >/dev/null ;;
    none)     mark "no cache flush" ;;
  esac

  mark "probe round 1, Gitaly down"; probe outage-1
  mark "probe round 2, Gitaly down"; probe outage-2

  gitaly_start
  local t0 ok=0 rounds=0 last_bad="none"
  t0=$(date +%s)
  mark "recovery: probe every 2 s until 5 clean rounds in a row (max 240 s)"
  while (( $(date +%s) - t0 < 240 )); do
    probe recovery; rounds=$((rounds + 1))
    if (( BAD == 0 )); then ok=$((ok + 1)); else ok=0; last_bad=$(ts); fi
    (( ok >= 5 )) && break
    sleep 2
  done
  mark "phase A recovery: last failing round at $last_bad ($rounds rounds)"
}

# --------------------------------------------------------------- phase B ---
phase_b() {
  local d dur urls="$OUT/siege-urls.txt"
  # siege takes ONE url on the command line; several urls need a file.
  printf '%s\n' "$API/repository/commits" "$API/repository/branches" \
                "$API/repository/tags" "$API/repository/tree?ref=$REF" \
                "$API/repository/files/$FILE?ref=$REF" > "$urls"

  for d in $OUTAGES; do
    dur=$((PRE + d + POST))
    mark "PHASE B outage ${d}s: siege -c 4 -b -f siege-urls.txt for ${dur}s"
    siege -c 4 -b -t "${dur}S" -f "$urls" -H "PRIVATE-TOKEN: $PAT" \
      > "$OUT/siege-outage${d}.txt" 2>&1 &
    SIEGE_PID=$!
    sleep "$PRE"
    gitaly_stop
    sleep "$d"
    gitaly_start
    wait "$SIEGE_PID"; SIEGE_PID=""
    mark "siege finished (outage ${d}s)"
    mark "cooldown ${COOLDOWN}s so GitLabHighErrorRate resolves before the next step"
    sleep "$COOLDOWN"
  done
}

# -------------------------------------------------------------- evidence ---
export_evidence() {
  local s=$1 e=$2 k
  mark "exporting Prometheus range data"
  local -A Q=(
    [status]='sum by (job, status) (increase(http_requests_total[1m]))'
    [latency_p99]='histogram_quantile(0.99, sum by (le) (rate(http_request_duration_seconds_bucket{job="gitlab-web-exporter"}[1m])))'
    [queue_p99]='histogram_quantile(0.99, sum by (le) (rate(gitlab_rails_queue_duration_seconds_bucket{job="gitlab-web-exporter"}[1m])))'
    [sli_errors]='sum by (job) (increase(gitlab_sli_rails_request_error_total[1m]))'
    [rails_exceptions]='sum by (job) (increase(gitlab_transaction_event_rails_exception_total[1m]))'
    [rack_uncaught]='sum by (job) (increase(rack_uncaught_errors_total[1m]))'
    [alerts]='ALERTS{alertname="GitLabHighErrorRate"}'
    [up_web_exporter]='up{job="gitlab-web-exporter"}'
  )
  for k in "${!Q[@]}"; do
    curl -sG "$PROM/api/v1/query_range" --data-urlencode "query=${Q[$k]}" \
         --data-urlencode "start=$s" --data-urlencode "end=$e" \
         --data-urlencode "step=15" > "$OUT/prom-$k.json"
  done

  mark "exporting Loki lines with status >= 400"
  curl -sG "$LOKI/loki/api/v1/query_range" \
       --data-urlencode 'query={job="gitlab-rails-json", filename=~".*api_json.log"} | json | status >= 400' \
       --data-urlencode "start=${s}000000000" --data-urlencode "end=${e}000000000" \
       --data-urlencode "limit=5000" --data-urlencode "direction=forward" \
       > "$OUT/loki-api-4xx5xx.json"

  mark "copying raw log lines from VM1"
  vm1 "sudo tail -n 400000 /var/log/gitlab/gitlab-rails/api_json.log" | grep '/repository/' \
      > "$OUT/api_json-repository.log"
  vm1 "sudo tail -n 5000 /var/log/gitlab/gitaly/current" > "$OUT/gitaly-current.log"
  vm1 "sudo tail -n 100000 /var/log/gitlab/gitlab-workhorse/current" > "$OUT/workhorse-current.log"
  vm1 "sudo cat /var/log/gitlab/gitlab-rails/exceptions_json.log" > "$OUT/exceptions_json.log" 2>/dev/null
  {
    echo "### exceptions_json.log present?"
    vm1 "sudo ls -la /var/log/gitlab/gitlab-rails/ | grep -i exception || echo none"
    echo "### exception and request counters after the run"
    vm1 "curl -s 127.0.0.1:8083/metrics | grep -E '^(gitlab_transaction_event_rails_exception_total|rack_uncaught_errors_total|http_requests_total)'"
  } > "$OUT/exporter-after.txt" 2>&1
}

# ------------------------------------------------------------------ main ---
preflight
T_START=$(date +%s)
if (( RUN_A )); then
  phase_a
  mark "cooldown ${COOLDOWN}s after phase A (its errors must leave the 5 min window)"
  sleep "$COOLDOWN"
fi
(( RUN_B )) && phase_b
T_END=$(date +%s)
export_evidence "$((T_START - 300))" "$((T_END + 60))"
mark "done - evidence in $OUT/"
