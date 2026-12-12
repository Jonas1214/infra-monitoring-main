# Monitoring Prototype - Web Exporter Failure-Scenario Test Protocols

## GitLab Application-Layer Validation

**Structured by Google's Four Golden Signals (Latency, Traffic, Errors, Saturation)**

Bachelor Thesis - Jonas Konzett | OMICRON / GitLab ALM Monitoring

Test execution period: 27.04.2026-05.05.2026

---

# Purpose & Scope

This document provides structured test protocols for validating the GitLab Web Exporter failure-detection capability of the monitoring prototype. It is the application-layer counterpart to the Node Exporter protocols P0–P8.

The Node Exporter series used Brendan Gregg's **USE Method**, which naturally fits physical resources. The Web Exporter series uses **Google's Four Golden Signals** (Beyer et al., *Site Reliability Engineering*, Ch. 6), which naturally fits a request-driven service.

At this layer, the main argument claims: the Web Exporter emits **counts** (how many 5xx, p99 latency, pool capacity), while the logs carry **identity, intent, and causality** (which user, which path, which stack trace, which correlation ID). Each protocol therefore includes a dedicated Log Analysis section. The goal is to show under which conditions which log surface is useful and under which it silently fails.

> **Prerequisite:** Protocol W0 (Web Exporter Pipeline Baseline) must pass before any other protocol provides valid evidence. Run W0 first.

---

# Four Golden Signals Coverage Matrix

This matrix shows which Golden Signal each protocol validates.

| Signal | Latency | Traffic | Errors | Saturation |
|--------|---------|---------|--------|------------|
| **W1 - Baseline load** | ✓ | ✓ | - | - |
| **W2 - 404 client-error burst** | - | - | ✓ | - |
| **W3 - 401 authentication failure** | - | - | ✓ | - |
| **W4 - 5xx server error (Gitaly stop)** | - | - | ✓ | - |
| **W5 - Puma thread-pool saturation** | ✓ | - | - | ✓ |
| **W6 - DB connection-pool saturation** | ✓ | - | - | ✓ |


---

# Documented Coverage Gaps

Conscious design decisions documented for thesis purposes, not oversights.

| Gap | Rationale |
|-----|-----------|
| Memory-watchdog Puma kill | P5 (Node Exporter OOM) already validates the memory-kill path. At the application layer, `gitlab_memwd_violations_handled_total` is observable during W5 if it triggers incidentally - no dedicated protocol. |
| Workhorse upload failure | Requires large-file workflows not present in the prototype. |
| Sidekiq job failure | Covered by Sidekiq exporter. The Web Exporter does not expose background-job metrics. |
| Rate-limit triggering via Rack::Attack | Disabled by default in Omnibus since 11.2 and not enabled on Prototype |

---

# Prerequisites - must all be satisfied before any W-protocol is valid

| # | Task | Verification |
|---|------|--------------|
| Pre-1 | Web Exporter enabled (`puma['exporter_enabled'] = true`, port 8083) | `curl http://127.0.0.1:8083/metrics` returns text/plain with `puma_*` and `http_request_duration_seconds_*` families |
| Pre-2 | Prometheus scrape target for `job="gitlab-web-exporter"` | `up{job="gitlab-web-exporter"} == 1` |
| Pre-3 | Promtail scrapes `/var/log/gitlab/gitlab-rails/*_json.log` with `json` pipeline stage, labels `job="gitlab-rails-json"` | `{job="gitlab-rails-json"} \| json \| status=200` returns entries |
| Pre-4 | Promtail scrapes `/var/log/gitlab/*/current` as `job="gitlab-svlogs"` | `{job="gitlab-svlogs", service="gitaly"}` returns entries |
| Pre-5 | Promtail scrapes `/var/log/gitlab/gitlab-rails/web_exporter.log` as `job="gitlab-web-exporter"` | Entries appear every 15 s (scrape interval) |
| Pre-6 | Grafana Four-Golden-Signals dashboard exists with metric panels + paired Loki panels per signal row | Visual check |
| Pre-7 | `siege` installed on VM3 (load generator) | `siege --version` |
| Pre-8 | Valid personal access token (PAT) with `read_api` scope for W5 load generation | `curl -H "PRIVATE-TOKEN: $PAT" http://gitlab-server/api/v4/projects` returns 200 |
| Pre-9 | Baseline snapshot recorded: `puma_workers`, `puma_running_workers`, `puma_max_threads`, `gitlab_database_connection_pool_size` | Document values - W5 and W6 concurrency targets depend on them |
| Pre-10 | Clocks synchronized (`timedatectl status` on VM1 and VM4) | Both report "System clock synchronized: yes" |

> **If Pre-3 or Pre-4 fail, log correlation evidence in W2–W6 will be incomplete.** This was the root cause of the P6 Gitaly log-gap finding. Fixing Promtail is the single highest-priority prerequisite.

The tests in April and May ran on GitLab CE 18.11.1

---

# Web Exporter Pipeline Validation

## W0: Web Exporter Pipeline Baseline

| Field | Value |
|-------|-------|
| **Golden Signal** | Meta / Pipeline Validation - validates that the Web Exporter pipeline itself works before any signal can be tested. Must pass first. |
| **VM / Host** | GitLab Server (VM 1), Monitoring Host (VM 4) |
| **Alert Under Test** | `GitLabWebExporterDown` (`up{job="gitlab-web-exporter"} == 0` for 2 min) |
| **Date** | 27.04.2026 |
| **Tester** | Jonas Konzett |

### Summary

Pipeline validated. Key finding: Rails cannot log its own unavailability. Workhorse was the only active error surface. Alertmanager feedback loop discovered.

### Preconditions

- All Pre-1 to Pre-10 prerequisites satisfied.
- Document GitLab version: `gitlab-rake gitlab:env:info | grep Version`. Metric availability varies by version.
- Document Puma topology: `curl -s 127.0.0.1:8083/metrics | grep -E '^puma_(workers|running_workers|max_threads)'`.

### Procedure

```bash
# 1. Confirm Web Exporter is scraping and emitting expected metric families
curl -s http://127.0.0.1:8083/metrics | grep -cE '^(puma|http_request|gitlab_rails|gitlab_sql|gitlab_transaction)_'
# Expected: a non-zero count
# Outcome: 265

# 2. Confirm Prometheus sees the target as UP
# In Prometheus UI: /targets → job="gitlab-web-exporter" → state=UP

# 3. Verify all five essential logs are scraped by Loki
# Run each of the following LogQL queries in Grafana Explore → Loki:
#   {job="gitlab-rails-json", filename=~".*production_json[.]log"}
#   {job="gitlab-rails-json", filename=~".*api_json[.]log"}
#   {job="gitlab-rails-json", filename=~".*exceptions_json[.]log"} (may show nothing as the file does not exist before any exceptions occur)
#   {job="gitlab-svlogs", service="gitlab-workhorse"}
#   {job="gitlab-web-exporter-access"}
# Each query must return at least one entry from the last 1h.

# 4. Simulate Web Exporter failure to validate the alert
sudo gitlab-ctl stop puma
# Wait 3 minutes (scrape interval + for: duration)
# Confirm GitLabWebExporterDown fires in Alertmanager
sudo gitlab-ctl start puma
# Confirm alert auto-resolves within 2-3 minutes

```

### Expected Outcome

- All five log streams visible in Loki.
- `GitLabWebExporterDown` alert fires during puma stop and resolves during start.
- Baseline metrics recorded for later comparison.

### Observed Outcome
Incident timeline (cross-surface)

|Time (CEST)| Event | Source surface | 
|-----------|----|------------------------------------|
|14:13:00| Last healthy scrape (HTTP 200, 81415 B) | web_exporter.log
|14:13:07| TERM (graceful shutdown) received from runit | puma/current
|14:13:07| WEBrick shutdown complete | web_exporter.log
|14:13:12| First 502 - dial unix .../gitlab.socket: no such file or directory | workhorse/current
|14:13:12–14:16:12| Repeated 502s at 15 s intervals (/-/metrics, Prometheus) | workhorse/current
|14:13:10–14:16:15| Repeated 502s, rapid-fire (alert webhook, Alertmanager) | workhorse/current
|14:15:50| Puma cluster start (4 workers, 4×4 threads) | puma/current
|14:16:15| Application boot finished (26.37 s) | application_json.log
|14:16:17| WEBrick starts on port 8083 | web_exporter.log
|14:16:30| First successful scrape after recovery (HTTP 200, 75606 B) | web_exporter.log

Finding 1: Rails cannot log its own unavailability. During the outage, `production_json.log`, `api_json.log` and `exceptions_json.log` were silent. The only evidence of the failure was in `workhorse/current` (502s). 

Finding 2: Alertmanager feedback loop. The `GitlabWebExporterDown`alert fired, but the notication target was the system that was down. This created a circular dependency resulting in no Alert notifications during the outage. This happened, because the alert webhook was configured to Gitlab's endpoint. Could be mitigated by using a separate notification channel that does not depend on the Web Exporter, e.g., email or Slack/Teams.

Finding 3: `web_exporter.log`silience as a signal. The Webexporter produced one line per 15 s scrape interval. When the logs went silent, it was a strong signal that the scraper was down. Very strong simple health indicator.

### Log Analysis

| What happened| workhorse/current | web_exporter.log | puma/current | production_json.log  |
|--------------|-----------------|-----------------|--------------|-------------------|
| Puma stop (cause) |  - | TERM received | TERM received | - |
| Request failures during outage | 502 with error detail | Silence (no process) | - | Silence (no process) |
| Alertmanager delivery failure | 502 + URI + user-agent | - | - | - |
| Puma restart (recovery) | - | WEBrick start msg | Boot sequence | Boot finished msg |
| Scrape recovery | - | First 200 after gap | - | - |

Workhorse was the only surface with active error evidence during the outage. Three surfaces contributed through silence.

### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | |

---

# Latency and Traffic

## W1: Normal Load (L + T Reference)

| Field | Value |
|-------|-------|
| **Golden Signal** | Latency + Traffic - establishes the healthy four-signal reference and tests whether metric and log request counts agree at rest. |
| **VM / Host** | GitLab Server (VM 1), Load gen from VM 3 |
| **Alert Under Test** | None - baseline measurement only |
| **Date** | 30.04.2026 |
| **Tester** | Jonas Konzett |

### Summary
Baseline established. Metric-log RPS agreement confirmed at 32 req/s. p99 = 229ms.

### Preconditions

- W0 passed.
- Baseline metric values from W0 recorded.
- Grafana time range set to include the test window.

### Procedure

```bash
# Generate 5 minutes of moderate, realistic traffic
# Concurrency 4 is well below saturation (typical 4 workers × 4 threads = 16)
siege -c 4 -t 5m -b --delay=0 \
  -H "PRIVATE-TOKEN: $PAT" \
  'http://gitlab-server/api/v4/projects?per_page=20' \
  'http://gitlab-server/api/v4/users/root' \
  'http://gitlab-server/explore' \
  'http://gitlab-server/help'
```

### Key Metrics to Observe

- `sum(rate(http_requests_total[1m])) by (status)` - traffic shape.
- `histogram_quantile(0.99, sum(rate(http_request_duration_seconds_bucket[5m])) by (le))` - p99 latency.
- `puma_pool_capacity` - must not drop to 0 at this load.

### Key LogQL Queries

```logql
# Rate of request-log entries over the same window
sum(rate({job="gitlab-rails-json", filename=~".*(production|api)_json\.log"} | json [1m]))
```

### Expected Outcome

- p99 latency stays below 1 s for these lightweight endpoints.
- `puma_pool_capacity` remains > 0 throughout.
- Metric–log agreement: log-derived RPS within +-10% of metric-derived RPS

### Observed Outcome

- RPS (metric): 32 req/s
- RPS (log): 32 req/s (agreement confirmed)
- p99 latency: 229 ms
- puma_pool_capacity min: 3 (per worker)
- 5xx count (metric): 0

### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | Record Baseline for later comparison|

---

# Errors

## W2: 404 Client-Error Burst

| Field | Value |
|-------|-------|
| **Golden Signal** | Errors - validates that 4xx and 5xx are kept separate in monitoring (4xx is not a server failure)|
| **VM / Host** | GitLab Server (VM 1), Load gen from VM 3 |
| **Alert Under Test** | None - a 4xx-only burst must not fire the 5xx alert. `GitLabHighErrorRate` stays silent. |
| **Date** | 30.04.2026 |
| **Tester** | Jonas Konzett |

### Summary
4xx/5xx separation validated. Unplanned finding: GitLab rate limiter converted 404s to 429s after ~1000 requests. Invisible in metrics without log decomposition.

### Preconditions

- W0 and W1 passed.
- `GitLabHighErrorRate` rule configured only on `status=~"5.."`

### Procedure

```bash
# Hammer non-existent resources for 2 minutes
siege -c 10 -t 2m -b --delay=0 \
  -H "PRIVATE-TOKEN: $PAT" \
  'http://gitlab-server/api/v4/projects/9999999' \
  'http://gitlab-server/api/v4/projects/9999999/repository/tree' \
  'http://gitlab-server/api/v4/users/99999' \
  'http://gitlab-server/api/v4/groups/nonexistent'
```

### Expected Outcome

- `rate(http_requests_total{status=~"4.."}[5m])` spikes noticeably.
- `rate(http_requests_total{status=~"5.."}[5m])` remains ≈ 0.
- `GitLabHighErrorRate` does not fire

### Observed Outcome

- 4xx rate peak: 175 req/s
- 5xx rate peak: 0 (expected ≈ 0)
- GitLabHighErrorRate fired? (Y/N): No

### Log Analysis

The metric answers "how many 4xxs per second." It cannot answer which path or which IP.

Query and record:

```logql
# Top 10 4xx-returning paths
topk(10,
  sum by (path) (
    count_over_time(
      {job="gitlab-rails-json", filename=~".*(production|api)_json\.log"}
      | json
      | status >= 400 [5m]
    )
  )
)

# Top 10 source IPs generating 4xxs
topk(10,
  sum by (remote_ip) (
    count_over_time(
      {job="gitlab-rails-json", filename=~".*(production|api)_json\.log"}
      | json
      | status >= 400 [5m]
    )
  )
)
```

| Dimension | Metric can answer? | Log can answer? |
|-----------|-------------------|------------------|
| How many 4xxs? | ✓ (`http_requests_total{status=~"4.."}`) | ✓ (via `count_over_time`) |
| Which paths? | X (no path label) | ✓ (`path` field in JSON) |
| Which user or IP? | X | ✓ (`remote_ip`, `user_id`) |

### Findings

Rate limiting as a hidden error surface. We assumed that 10 concurrent clients hitting non-existent API endpoints would produce a sustained 404 stream. Instead, a GitLab rate limiter engaged after ca 1000 requests, converting subsequent 404s into 429s (See WE-W2-Top-Paths-404.png) The metric cannnot show this change, because both count as 4xx.

With the logs we can see which path and IP reached the Controller with a 404.

### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | |

---

## W3: 401 Authentication-Failure Burst

| Field | Value |
|-------|-------|
| **Golden Signal** | Errors - A metric can never tell us whose token expired. |
| **VM / Host** | GitLab Server (VM 1), Load gen from VM 3 |
| **Alert Under Test** | None |
| **Date** | 04.05.2026 |
| **Tester** | Jonas Konzett |

### Summary
401 burst validated. Revoked and fabricated tokens produce identical log signatures. Operational and security incidents are indistinguishable without IP correlation.

### Preconditions

- W0 passed.
- A valid test PAT exists that can be revoked during the test.

### Procedure

```bash
# 1. Create a disposable PAT in the GitLab UI → record the token as $BAD_PAT
# 2. Revoke it immediately
# 3. Generate authentication failures
siege -c 4 -t 90s -b --delay=0 \
  -H "PRIVATE-TOKEN: $BAD_PAT" \
  'http://gitlab-server/api/v4/projects' \
  'http://gitlab-server/api/v4/user'

# 4. Also try invalid credentials
for i in {1..50}; do
  curl -s -o /dev/null -w "%{http_code}\n" \
    -H "PRIVATE-TOKEN: invalid-token-${i}" \
    http://gitlab-server/api/v4/user
done
```

### Expected Outcome

- `rate(http_requests_total{status="4.."}[5m])` spikes.
- `api_json.log` records each 401 with `user_id: null` (authentication failed, so no user context).
- `audit_json.log` and `auth.log` are empty, because we use the Community Edition.

### Observed Outcome

- 401 rate peak: 240 req/s
- 5xx rate peak: 0 

### Log Analysis
{job="gitlab-rails-json", filename=~".*api_json\\.log"}
  | json
  | status = 401
  | line_format "user_id={{.user_id}} remote_ip={{.remote_ip}} path={{.path}}"

026-05-04 08:36:14.998 info user_id= remote_ip=192.168.133.133, 127.0.0.1 path=/api/v4/user

Proxy chain in remote_ip, field contains the full proxy chain (client_ip, 127.0.0.1) 

|Scenario | user_id| remote_ip| Can identify affected user? |
|---------|--------|----------|-----------------------------|
| Valid PAT, 200 | Token owner | Client IP | Yes |
| Revoked/invalid PAT, 401 | empty | Client IP | No |

From W1: 
2026-05-04 10:06:16.199 info user_id=1 remote_ip=192.168.133.133, 127.0.0.1 path=/api/v4/user 

Finding: 
- Revoked and fabricated tokens are indistinguishable in logs. The test generated 401 responses using both a revoked PAT (previously valid) and 50 fabricated token strings (never valid). 
- In the fields printed by the query, all entries look the same: user_id empty, remote_ip  

GitLab does not log the token value itself (good, reduces risk), but the consequence is that an **operational incident** (expired CI token) and a **security incident** (brute-force probe) produce the same log signature. To distinguish them we could, for example, compare the remote_ip against known CI runner IPs.

### Assessment

| Field | Value |
|-------|-------|
| **Result** | X Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | |

---

## W4: 5xx via Gitaly Stop - The Exception Chain

| Field | Value |
|-------|-------|
| **Golden Signal** | Errors: when a GitLab backend component fails, can we tell what broke, why and how to fix it? |
| **VM / Host** | GitLab Server (VM 1), load generation from VM 3 |
| **Alert Under Test** | `GitLabHighErrorRate` (5xx share of all requests > 1% for 3 min) |
| **Date** | 04.05.2026 |
| **Tester** | Jonas Konzett |

When Gitaly fails:
- Developers can't browse repositories, view file contents, or create merge requests
- CI pipelines that need to clone repositories fail
- The GitLab web UI shows error pages on any page that touches Git data

### Summary

The same Gitaly outage was answered with 500, 503 or 404, depending on the endpoint and on the cache. Under load, 48 of 217 failed requests were 404s, which the 5xx rule does not count. `api_json.log` showed the failed Gitaly call for every failure. `exceptions_json.log` had only 13 of 233 server errors. After a 2 min outage the alert fired 50 s after the last error. After a 30 s outage it did not fire.

### Preconditions

- W0-W3 passed.
- A test project exists with at least one file, so that repository browse returns real data at baseline.
- **Reversibility confirmed**: how to restart Gitaly.

### Rationale for induction method

**Options considered:**

| Method | Pros | Cons | Verdict |
|--------|------|------|---------|
| `gitlab-ctl stop gitaly` | Clean, reversible, produces real gRPC failures | Affects all Git operations | **Chosen** |
| `systemctl stop postgresql` | Comprehensive and revealing | Too aggressive - kills Sidekiq, crashes workers, non-reversible cleanly | Rejected |

Stopping Gitaly produces a well-defined error condition. The Rails Gitaly client raises `Gitlab::Git::CommandError` wrapping a `GRPC::Unavailable` cause, gRPC status 14, with the socket path named in the message. It is reversible with `gitlab-ctl start gitaly`.

### Procedure

The run was automated with `w4-rerun.sh`, started on VM 3. These are the steps it executed:

```bash
# Endpoints (all below /api/v4/projects/1/)
#   repository/branches
#   repository/tags
#   repository/commits
#   repository/tree?ref=master
#   repository/files/README.md?ref=master

# Phase A - single requests, cache cleared
# 1. One request per endpoint while Gitaly is running. All must return 200.
# 2. Stop Gitaly first, then clear the cache, so that nothing can refill it.
sudo gitlab-ctl stop gitaly        # VM 1, 18:11:58
sudo gitlab-rake cache:clear       # VM 1, took about 11 min
# 3. Two rounds with one request per endpoint
# 4. Restart Gitaly, repeat the requests every 2 s until five rounds in a row succeed
sudo gitlab-ctl start gitaly       # VM 1, 18:24:08

# Phase B - load, once with a 120 s outage and once with a 30 s outage
# siege-urls.txt contains the five URLs from above
siege -c 4 -b -t 290S -f siege-urls.txt -H "PRIVATE-TOKEN: $PAT"   # 200S for the 30 s outage
# after 50 s of load:  sudo gitlab-ctl stop gitaly
# after the outage:    sudo gitlab-ctl start gitaly
# 7 min pause after each step, so that the 5 min window of the alert is empty again
```

### Expected Outcome

- 5xx share climbs above 1% soon after Gitaly stop.
- `GitLabHighErrorRate` fires.
- `exceptions_json.log` receives one entry per failed request.
- **Three-signal divergence:**
  - `gitlab_transaction_event_rails_exception_total` increments.
  - `rack_uncaught_errors_total` increments only if the exception escaped all middleware.
  - `exceptions_json.log` entries count >= `rack_uncaught_errors_total` delta.
- On restart, the 5xx rate falls to zero within one scrape interval; the alert resolves.


### Observed Outcome

**Gitaly down**

| Step | Stop | Start | Load |
|------|------|-------|------|
| Phase A | 18:11:58 | 18:24:08 | Single requests |
| Phase B, 120 s | 18:33:36 | 18:35:38 | siege, 4 clients, 290 s |
| Phase B, 30 s | 18:45:54 | 18:46:27 | siege, 4 clients, 200 s |

**Status codes while Gitaly was down**

| Endpoint | Cache cleared (phase A) | Under load (phase B, 120 s) |
|----------|-------------------------|-----------------------------|
| `/repository/branches` | 500 | 500 |
| `/repository/tags` | **404** | 503 |
| `/repository/commits` | 500 | 500 |
| `/repository/tree` | 500 | **404** |
| `/repository/files/README.md` | 500 | 503 |

With Gitaly running, all five endpoints returned 200. A complete run earlier on the same day gave the same codes.

**Failed requests under load**

| | 120 s outage | 30 s outage |
|---|---|---|
| Failed requests | 217 | 48 |
| of these 404 | 48 (22%) | 10 (21%) |
| Failed after Gitaly was running again | 82 | 11 |
| Last failure after the restart, per Puma worker | 43-76 s | 6-8 s |
| Failed transactions reported by siege | 169 | 38 |

siege counted the 404s as successful, so its number equals the 5xx responses.

**Alert `GitLabHighErrorRate`**

| Step | Errors | Pending | Firing | Resolved |
|------|--------|---------|--------|----------|
| Phase A | 18:23:24 - 18:25:28 | 18:23:44 | 18:26:44 | ca 18:30:44 |
| Phase B, 120 s | 18:33:38 - 18:36:54 | 18:34:44 | 18:37:44 | ca 18:41:44 |
| Phase B, 30 s | 18:45:56 - 18:46:34 | 18:46:44 and again 18:50:44 | never | - |

**Other metrics**

- `http_request_duration_seconds` p99: 0.25 s before, about 5 s during both outages
- `rack_uncaught_errors_total`: no series
- `gitlab_transaction_event_rails_exception_total`: series appeared during the run, `increase()` over the run is 0

### Log Analysis

```logql
{job="gitlab-rails-json", filename=~".*api_json[.]log"}
  | json
  | status >= 400
  | line_format "status={{.status}} duration_s={{.duration_s}} gitaly_calls={{.gitaly_calls}} gitaly_duration_s={{.gitaly_duration_s}} path={{.path}}"
```

Where the time of a failed request goes (phase B, median):

| Component | Median |
|-----------|--------|
| Total (`duration_s`) | 2.77 s |
| Gitaly call (`gitaly_duration_s`) | 2.73 s |
| Database (`db_duration_s`) | 5 ms |
| Queue (`queue_duration_s`) | 4 ms |

One request followed through all logs (phase A, `/repository/branches`, correlation ID `01M5Z66NSZGX1SNKJKEK5MTWTE`):

| Log | What it contains |
|-----|------------------|
| `api_json.log` | 500, `Gitlab::Git::CommandError` caused by `GRPC::Unavailable`, path of the missing Gitaly socket, 1 Gitaly call, 2.77 s |
| `workhorse/current` | 500, 3723 ms, client `curl/8.5.0` |
| `exceptions_json.log` | Nothing |
| `gitaly/current` | Nothing, Gitaly was stopped |

### Findings 

**Finding 1 - One fault, three status codes.**  `/tags` returned 404 with the cleared cache and 503 under load. `/tree` returned 500 with the cleared cache and 404 under load. `/branches` was answered with 200 from the cache during the first 13 s of the 120 s outage.

**Finding 2 - Only the log can tell a masked 404 from a real one.** A 404 caused by the outage spent 2.5-2.7 s in one failed Gitaly call. A real 404 needed about 0.01 s there. The metric has no such field, and the 5xx alert does not count 404s.

**Finding 3 - `exceptions_json.log` missed most errors.** It had 13 of the 233 server errors of both phases. These were the 500s with the plain `GRPC::Unavailable` exception. 500s wrapped in `Gitlab::Git::CommandError`, all 503s and the masked 404s were not in it.

**Finding 4 - Error rate and latency each show one half.** GitLab records the request duration only for status 200 to 499. The p99 rose because of the slow 404s, the 5xx responses are not in it. The error rate counts the 5xx and misses the 404s.

**Finding 5 - The alert came after the fault.** In the 120 s step it fired 2 min 6 s after Gitaly was running again and 50 s after the last error. The 30 s outage only made it pending, twice, and the pending state was dropped both times.

**Finding 6 - Errors continued after the restart.** In the 120 s step, 82 of 217 failures happened when Gitaly was already running. Each Puma worker recovered on its own, the last one after 76 s. gRPC waits longer after each failed attempt. 

**Finding 7 - Gitaly logged its stop and its start, but nothing in between.** Checked for the 30 s step. This is the same pattern as in W0.

### Assessment

| Field | Value |
|-------|-------|
| **Result** | ☐ Pass x Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | Partial, because part of the failures is not in the error metric and the alert fired only after the fault. Two expectations were wrong: `exceptions_json.log` did not get one entry per failure, and errors did not stop within one scrape interval. |

Limits of this run:
- Each outage length was tested once.
- In phase A the cache flush slowed VM 1 down for about 11 min. Phase B is the main evidence.
- The log figures come from the log files on VM 1. The Loki export of the script was empty.
---

# Saturation

## W5: Puma Thread-Pool Saturation

| Field | Value |
|-------|-------|
| **Golden Signal** | Saturation |
| **VM / Host** | GitLab Server (VM 1), Load gen from VM 3 |
| **Alert Under Test** | `GitLabHighQueueDuration` (p99 `gitlab_rails_queue_duration_seconds` > 1 s for 2 min) |
| **Date** | 04.05.2026 & 05.05.2026 |
| **Tester** | Jonas Konzett |

### Summary
Saturation confirmed at 1.5× capacity. Per-worker puma_queued_connections reads 0 in 31% of samples during proven saturation. Time-budget decomposition (48% queue, 33% DB, 7% Gitaly) is log-only.

### Preconditions

- W0–W4 passed.
- Baseline values recorded:
  - `puma_workers` = 4
  - `puma_running_workers` = 4
  - `puma_max_threads` = 4
  - Capacity = workers × max_threads = 16
- Target concurrency for the test: **1.5× capacity** (e.g., 4 workers × 4 threads = 16 → target 24 clients).
- Verify `sudo gitlab-ctl status`.

### Procedure

```bash
# Step 1: Record baseline saturation state (must all be healthy)
curl -s 127.0.0.1:8083/metrics | grep -E \
  '^(puma_pool_capacity|puma_queued_connections|puma_running|puma_running_workers|puma_max_threads) '

# Step 2: Generate sustained saturating load
# Concurrency = 1.5 × puma_workers × puma_max_threads
# Choose an endpoint that holds a thread long enough to queue others
# Adjust -c based on Pre-9 values
siege -c 24 -t 5m -b --delay=0 \
  -H "PRIVATE-TOKEN: $PAT" \
  'http://gitlab-server/api/v4/projects?per_page=100' \
  'http://gitlab-server/api/v4/projects/2/repository/commits?per_page=100'

# Step 3: During the test, capture puma_queued_connections every 5s
for i in {1..60}; do
  date +%s
  curl -s 127.0.0.1:8083/metrics | grep '^puma_queued_connections '
  sleep 5
done > /tmp/w5_queued_connections.log

# Step 4: Observe
# Puma shows "no queue" while Rails shows "requests waiting"
```

### Expected Outcome

This is the most important expected-outcome block in the document. Stated explicitly so the result can be compared line-by-line:

1. **`puma_pool_capacity` drops to 0** on at least one worker during the test.
3. **`puma_busy_threads` reaches `puma_max_threads`** (workers fully occupied).
4. **`gitlab_rails_queue_duration_seconds` p99 rises from < 100 ms to > 1 s** (guess).
5. `http_request_duration_seconds` p99 rises roughly in lockstep.
6. `GitLabHighQueueDuration` alert fires after the `for: 2m` duration.
7. 5xx rate remains at 0 (queueing, not failure).
8. On test end, queue drains within 30 s and the alert resolves.

### Observed Outcome

| Field | Value |
|-------|-------|
| puma_pool_capacity min (total) | 0 (sustained, 7 of 20 Grafana scrapes at exactly 0) |
| puma_queued_connections max (single worker) | 10 (worker_3 at 15:16:00) |
| puma_queued_connections mean (sum) | 8.5 |
| puma_queued_connections sum = 0 samples | 0 of 59 (0%) - metric works |
| puma_idle_threads min | 0 (sustained across multiple scrapes) |
| Actual busy threads max | 16/16 |

- Time to drain after test end≤15s (capacity recovered by 15:21:00)
- Siege: transactions 27,677
- Siege: availability 100%
- Siege: concurrency 23.97
- Siege: avg response time 0.26s
- Siege: longest transaction 1.22s
- DB pool busy 4 (steady), waiting = 0

**Finding 1 - Per-worker vs. aggregate divergence.** An individual worker's puma_queued_connections reads 0 in 31% of samples during saturation. An operator who dashboards or alerts on a single worker, or even on max(puma_queued_connections) rather than sum, will sometimes miss saturation. The correct query is sum(puma_queued_connections{job="gitlab-web-exporter"}), which in this test never dropped below 5 and averaged 8.5 against a theoretical expectation of 8.

**Finding 2 - Time budget decomposition is log-only.** The metric gitlab_rails_queue_duration_seconds tells us how long requests waited. The log field queue_duration_s tells us that same value, but the log also carries duration_s, db_duration_s, gitaly_duration_s, and worker_id in a single row. The metric can tell us that saturation exists; the log can tell us where the time goes per request.
### Log Analysis
```
{job="gitlab-rails-json", filename=~".*api_json\\.log"}
  | json
  | line_format "queue_duration_s={{.queue_duration_s}} duration_s={{.duration_s}} path={{.path}}"
  ```

Log Analysis
Time budget decomposition - log-only evidence.
During the saturation window, the Rails logs record both queue_duration_s and duration_s for every request. Across 1,000 sampled requests:

Component| Mean | Share of wall-clock
---|---|---
Queue wait (queue_duration_s) | 106ms | 48%
DB queries (db_duration_s) | 73ms | 33%
Gitaly RPC (gitaly_duration_s) | 17ms | 7%
Application overhead | 26ms | 12%
Total wall-clock (queue_duration_s + duration_s) | 221ms | 100%

During saturation, nearly half of every request's wall-clock time is spent waiting for a Puma thread. For the user this is "slowness." The metric gitlab_rails_queue_duration_seconds captures the queue component as a histogram bucket distribution; the log captures it as an exact per-request value alongside the full processing breakdown. An operator who sees the queue duration histogram spike can switch to the logs to determine whether the bottleneck is DB-bound, Gitaly-bound, or application-bound.

Per-worker queue imbalance. The four Puma workers received requests in near-equal proportions (25/22/26/26%) but experienced dramatically different queue waits: puma_0 had a p50 queue of 20ms while puma_1 had 105ms. This confirms the metric-side observation that puma_queued_connections per individual worker is unreliable as a saturation indicator.

Alert threshold finding. GitLabHighQueueDuration (p99 > 1s for 2min) did not fire despite sustained saturation. The log-derived p99 of 366ms confirms the requests are too lightweight to trigger the threshold. 

### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | |

---

## W6: DB Connection-Pool Saturation

| Field | Value |
|-------|-------|
| **Golden Signal** | Saturation - validates that database saturation is a distinct, upstream-of-Puma signal. Shows that `gitlab_database_connection_pool_waiting` can cross into alarm territory while Puma gauges remain healthy. |
| **VM / Host** | GitLab Server (VM 1), Load gen from VM 3 |
| **Alert Under Test** | `GitLabDBPoolWaiting` (`gitlab_database_connection_pool_waiting > 0` for 2 min) |
| **Date** | 05.05.2026 |
| **Tester** | Jonas Konzett |

### Summary
Induction failed, Rails connection pool is architecturally independent from PostgreSQL connection table. Pool's 4.75× oversizing makes synthetic exhaustion impossible. Pipeline validated; production-only signal.

### Preconditions

- W0–W5 passed.
- Access to the GitLab-bundled Postgres via `sudo gitlab-psql`.
- Baseline: `gitlab_database_connection_pool_size` = ____, `gitlab_database_connection_pool_busy` ≈ 0.

### Induction reasoning

Hold DB connections open with `pg_sleep` sessions, consuming the pool from below. When Rails workers exceed the remaining capacity, they block on `gitlab_database_connection_pool_waiting > 0`. This is a less aggressive induction than W4 because it is Postgres-internal and does not break Git operations.

### Procedure

```bash
# Step 1: Note pool size (from /metrics)
curl -s 127.0.0.1:8083/metrics | grep '^gitlab_database_connection_pool_size'

# Step 2: Open N-2 long-lived sessions where N = pool size
# Run each in its own terminal or background with &
# Example for pool_size = 10: open 8 sessions
for i in {1..8}; do
  sudo gitlab-psql -c "SELECT pg_sleep(300);" &
done

# Step 3: Generate modest API traffic that requires DB
siege -c 4 -t 4m -b --delay=0.5 \
  -H "PRIVATE-TOKEN: $PAT" \
  'http://gitlab-server/api/v4/projects' \
  'http://gitlab-server/api/v4/projects' \
  'http://gitlab-server/api/v4/projects/1/issues' \
  'http://gitlab-server/api/v4/projects/1/merge_requests'

# Step 4: Observe `gitlab_database_connection_pool_waiting > 0`
# Step 5: Cleanup - kill all pg_sleep sessions
kill %1 %2 %3 %4 %5 %6 %7 %8
wait
```

### Expected Outcome

- `gitlab_database_connection_pool_busy` climbs to near pool_size.
- `gitlab_database_connection_pool_waiting > 0` for sustained periods.
- `GitLabDBPoolWaiting` fires.
- `db_duration_s` p99 in `api_json.log` rises dramatically (requests are blocking on pool acquisition, not on query execution itself).
- `puma_pool_capacity` stays healthy - Puma is not the bottleneck.

### Observed Outcome

- pool_busy peak: 2 (of 19 pool_size)
- pool_waiting peak: 0 (30/30 samples at zero)
- Alert fired: No
- Puma pool_capacity min: 2 per worker (healthy)
- Queue duration p99: 20-22ms (flat)
- Request latency p99: 80-87ms (flat)
- pg_stat_activity count during test: ~390 (345 pg_sleep + 43 system)
- Siege: 26,404 transactions, 100% availability, 110 req/s, all 2xx
- 5xx count: 0

### Log Analysis

three `context canceled` errors at siege termination 
(11:24:58 CEST) caused by siege closing its connections at the end.

No DB-related errors, no connection pool warnings, no slow-query entries. 
The `db_duration_s` field in api_json.log remained at sub-millisecond 
levels throughout.

### Findings

**Finding 1 - External connection consumption does not affect the 
Rails connection pool.**
With 345 of 400 PostgreSQL connections consumed by pg_sleep sessions, 
Rails processed 26,404 requests at 110 req/s without any degradation. 
pool_busy never exceeded 2 of 19 available slots. pool_waiting remained 
at 0 across all 30 metric samples. Request latency (p99 = 87ms) and 
queue duration (p99 = 22ms) stayed at baseline levels (W1). The Rails ActiveRecord connection pool and the PostgreSQL 
connection table are architecturally independent: Rails maintains 
its own pool of pre-established connections and does not compete 
with external sessions for pool slots.

**Finding 2 - The pool is deliberately oversized.**
GitLab configures a connection pool of 19 slots per worker per database, 
but each worker runs only 4 threads. With 4 threads competing for 19 
slots, pool_waiting can only occur if threads hold connections for 
overlapping durations that exceed the pool's capacity - which requires 
at least 20 concurrent long-running transactions within a single worker 
process. Under normal API workloads where db_duration_s is sub-millisecond, 
threads release connections before the next thread needs one. The 4.75× 
oversizing ratio is a safety margin that makes synthetic pool exhaustion 
impossible through normal traffic patterns.


### Notes

If pool_waiting > 0 ever appears in production, it signals a real 
application-level problem and should be treated as a high-priority investigation trigger, because the safety margins that prevent it are substantial.

### Assessment

| Field | Value |
|-------|-------|
| **Result** | ☐ Pass x Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | |

---

# Cross-Protocol Findings Summary

## Findings Matrix

| Finding | Metric-only view | Log-only view | Cross-surface insight |
|---------|------------------|---------------|----------------------|
| Rails cannot log its own unavailability (W0) | `up{job="gitlab-web-exporter"} == 0` detects the outage | Workhorse logs 502s; Rails logs are silent | The metric detects; the upstream component (Workhorse) explains. The failing component cannot log. |
| Metric–log agreement at rest (W1) | RPS = 32 req/s | Log-derived RPS = 32 req/s | Baseline Record. |
| 4xx vs 5xx separation + rate limiting (W2) | 4xx spike at 175 req/s; 5xx = 0; alert silent | Log identifies path (`/api/v4/groups/nonexistent`) and source IP | Metric aggregates all 4xx; log distinguishes 404 (not found) from 429 (rate limited). Rate limiting was an unplanned finding. The metric cannot distinguish the two sub-classes. |
| Identity is conditional on authentication (W3) | 401 rate = 240 req/s | `user_id` = empty on all 401 entries; only `remote_ip` available | Metric counts failures; log carries partial identity (IP only). Revoked and fabricated tokens look the same. CE edition has no dedicated security log. |
| Same fault, three status codes (W4) | 5xx rate peaks at 1.56 req/s over a 1 min window. The 404-masked failure never enters the numerator | 500 carries class, cause_class and backtrace; 503 and 404 carry none. All three record `gitaly_calls: 1` and 2.5-2.9 s spent inside the failed RPC | Status code alone misidentifies the fault. `/repository/files` returned 404 after waiting 2.487 s for Gitaly, so the 5xx ratio cannot see it. `gitaly_calls` is what separates "resource not found" from "backend unavailable", and it exists only in the log. Single observation; `/repository/tree` was not tested |
| No exception surface fired (W4) | `rack_uncaught_errors_total` and `gitlab_transaction_event_rails_exception_total` both flat. Only `http_requests_total{status=~"5.."}` and `gitlab_sli_rails_request_error_total` move, and they count the same 269 events | The exception appears inline in `api_json.log` on the 500 path only. `exceptions_json.log` was never created | A handled 503 raises nothing: no Rack escape, no `track_exception` call, no exception file. Detection rested on status-code counters, explanation on one log file. The alert annotation directed the operator to `exceptions_json.log`, which does not exist on this installation |
| Correlation-ID trace, two surfaces of four (W4) | No metric carries a correlation identifier | `api_json.log` and `workhorse/current` both hold `01KQS419YMCNZHXTD006DTSGK9`; `exceptions_json.log` is absent; `gitaly/current` holds only wrapper shutdown and start events | The two surfaces that carried the request sit at opposite ends of the request path. The failing component wrote nothing itself, but its supervisor recorded the transition, so the outage was undescribed rather than invisible |
| Alert timing does not bound the fault (W4) | `GitLabHighErrorRate` fires 11:16:40, resolves 11:20:40 | Errors run 11:12:21 to 11:15:16, with 22 of 269 logged after Gitaly was already healthy | Firing window and error window do not intersect. Threshold crossing took 82 s against a denominator inflated by pre-fault traffic, then the `for` clause added 180 s. Faults shorter than that sum are detectable only in retrospect, and the observable outage outlasts the injected one by 58 s |
| Per-worker queue metric unreliability (W5) | `puma_queued_connections` per worker reads 0 in 31% of samples during proven saturation | `queue_duration_s` per request is exact and never missing | `sum(puma_queued_connections)` works (avg 8.5), but individual worker values are unreliable. The log field `queue_duration_s` is the definitive per-request signal. |
| Time-budget decomposition is log-only (W5) | Metric reports queue duration as a histogram distribution | Log carries `queue_duration_s`, `db_duration_s`, `gitaly_duration_s` per request | The metric says "saturation exists"; the log says "48% queue, 33% DB, 7% Gitaly, 12% overhead." Root-cause triage requires the log. |
| DB pool saturation is architecturally resistant to synthetic injection (W6) | `pool_busy` = 2/19, `pool_waiting` = 0 throughout | No DB-related errors; `db_duration_s` sub-millisecond | The monitoring pipeline is validated (metrics correctly reported the non-event), but the pool's 4.75× oversizing ratio makes synthetic exhaustion impossible. A production `pool_waiting > 0` should be treated as high-priority. |

## Recurring Patterns

Three patterns recur across protocols and form the structural 
argument of the chapter:

**Pattern 1 - "The failing component cannot log its own failure."**
Observed in W0 (Rails cannot log its own unavailability), W4 
(Gitaly writes nothing during its own outage), and P6 (disk 
exhaustion logging dead zone). In every case, the failure evidence 
shifts to a neighbouring component - Workhorse for W0, Rails for W4, 
metrics-only for P6. A stopped process has no mechanism to write logs. 
W4 qualifies the pattern rather than confirming it outright: the 
supervising wrapper recorded both the shutdown and the restart, so the 
transition into the dead state was logged even though the dead state 
itself was not.

**Pattern 2 - "Metrics detect, logs explain."**
Every test adds a dimension of explanation that only exists in the log. W2: which paths are 404ing. W3: which IPs are sending bad tokens. W4: which Gitaly RPC failed and how much of each 2,567 ms response was spent waiting on it; the exception class appears only on the one endpoint that raised. W5: the full time-budget decomposition per request.

**Pattern 3 - "Monitoring surfaces can silently mislead."**
W4 shows an endpoint that reported 404 after spending 2.487 s inside a failed Gitaly call, and an alert whose firing window fell entirely outside the outage. W5 shows 
per-worker queue metrics that read 0 during proven saturation. 
W6 shows a pool metric that can never reach its alarm threshold 
under synthetic conditions due to oversizing. In each case, the 
metric produces internally consistent data that an operator 
could reasonably trust, but the data does not reflect the 
system's actual state. The cross-surface correlation (checking 
the metric against the log, or one metric against another) is 
what reveals the discrepancy.

## Detection Path Summary

| Failure mode | Detected by metric? | Detected by log? | Investigation path |
|---|---|---|---|
| Puma down (W0) | `up == 0` | Workhorse 502 + error detail | Metric alerts; Workhorse log explains (socket missing) |
| 404 burst (W2) | `http_requests_total{status="404"}` | path + remote_ip in api_json.log | Metric counts; log identifies targets and source |
| Auth failure (W3) | `http_requests_total{status="401"}` | remote_ip only (user_id empty) | Metric counts; log gives partial identity |
| Gitaly failure (W4) | `http_requests_total{status=~"5.."}`, partial: the 404-masked failure never enters the numerator, and the alert fires only after the fault has ended | `gitaly_calls` and `gitaly_duration_s` on every failure; `exception.class`, `exception.cause_class` and `correlation_id` on the 500 path | Metric alerts after; log names the failed RPC and traces the request lifecycle |
| Puma saturation (W5) | `puma_pool_capacity == 0` + `sum(puma_queued_connections)` | queue_duration_s + time-budget fields | Metric detects; log decomposes the bottleneck |
| DB pool saturation (W6) | `pool_waiting > 0` (not triggered) | db_duration_s (not elevated) | Pipeline validated; organic conditions required |

---