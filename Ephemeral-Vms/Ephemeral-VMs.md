# Ephemeral Runner Fleet Monitoring
## Test Protocol - OMICRON / GitLab ALM

Bachelor Thesis – Jonas Konzett | OMICRON

---

## The Core Problem

Static VM monitoring assumes stable targets. We deploy Node Exporter on a VM, point Prometheus at it, and watch it indefinitely. Alerts fire when something breaks, silence means health.

Ephemeral GitLab runners are different. Each runner is a VM that lives for the duration of a single CI job, then shuts down. The fleet is a constantly changing set of short-lived VMs. This creates three core challenges:

**The target set is always changing.** Every `vmrun clone` + `vmrun start` adds a new target to Prometheus. Every teardown removes one. No individual runner has a persistent identity worth trending.

**The pull model creates a visibility floor.** Prometheus scrapes targets every 15 seconds. A runner that lives 20 seconds may receive ~ one scrape. Prometheus metrics are unreliable for runners shorter than ~60 seconds. Loki is less affected, because Promtail pushes the logs as soon as it runs. The runner still has to live long enough to start Promtail, which takes about 11 seconds (see M5).

**Two systems track the fleet independently.** GitLab knows about runners via its registration API. Prometheus knows about runners via `file_sd_configs` updated manually by `runner-lifecycle.sh`, which each clone calls over SSH at first boot. These lists are never guaranteed to match. A runner can exist in one system but not the other.

---

## What Monitoring Needs to Answer

| # | Operational question | Current answer without monitoring |
|---|---------------------|----------------------------------|
| Q1 | How many runners are available right now? | Unknown - check GitLab UI manually |
| Q2 | Is the fleet about to cause CI backlogs? | Unknown until jobs start queuing |
| Q3 | A job failed - what happened on that runner? | Unknown - runner may already be gone |
| Q4 | A runner is registered but not working - is it stuck or cleanly dead? | Unknown - both look like silence |

The five test scenarios below (M1–M5) check whether the monitoring setup answers these questions:

| Test | Scenario | Questions |
|------|----------|-----------|
| M1 | Runners join and leave the fleet | Q1 |
| M2 | Runner crash | Q1, Q2, Q4 |
| M3 | All job slots occupied | Q2 |
| M4 | Failed CI job | Q3 |
| M5 | Minimum runner lifetime | Limits for Q1 and Q3 |

---

## Monitoring Setup

### Prometheus Scrape Job

All ephemeral runner VMs are scraped under a dedicated job name so they can be queried as a group:

```yaml
# In prometheus.yml
scrape_configs:
  - job_name: 'node-runner-ephemeral'
    file_sd_configs:
      - files:
          - '/etc/prometheus/file_sd/*.json'
        refresh_interval: 15s
```

### Dashboard: Fleet Overview


**Panel 1 - Active fleet size** (Stat, green/red threshold at 1)
```promql
count(up{job="node-runner-ephemeral"} == 1)
```
The most important single number. Zero means no runners. CI jobs will queue immediately.

**Panel 2 - Zombie runners** (Stat, always red if > 0)
```promql
count(up{job="node-runner-ephemeral"} == 0)
```
A zombie is a runner registered in Prometheus (`file_sd` entry exists) but not responding to scrapes. This is distinct from a clean teardown (where the `file_sd` entry is removed first). Either the runner crashed and was not deregistered, or the deregister step is missing from the teardown workflow.

**Panel 3 - Per-runner CPU** (Time series, one line per `runner_name`)
```promql
1 - rate(node_cpu_seconds_total{job="node-runner-ephemeral", mode="idle"}[2m])
```
Shows which runners are executing jobs (CPU spike) and which are idle. Better to use `[2m]` than `[5m]`. For short-lived runners, a 5-minute window averages over most of the runner's lifetime, flattening any spike.

**Panel 4 - Runner state timeline** (State timeline panel, one row per `runner_name`)
```promql
up{job="node-runner-ephemeral"}
```
Maps `1` to green (alive and scraping), `0` to red (registered but not responding). Shows the fleet's recent history at a glance: when runners appeared, how long they lived, whether any died unexpectedly. This panel gives a visual overview of the fleets dynamics over the past hour or so.

**Panel 5 - Fleet age** (Time series)
```promql
max(time() - node_boot_time_seconds{job="node-runner-ephemeral"})
```
Shows how long the oldest active runner has been alive. Useful for identifying runners that have outlived their expected lifetime, either a long job is running, or the teardown automation failed.

### Dashboard: Per-Runner

Variable definition:
```promql
query_result(count_over_time(node_boot_time_seconds{job="node-runner-ephemeral"}[30d]))
```

This fills a dropdown with all runners that were scraped in the last 30 days, or as far back as Prometheus keeps its data (15 days by default). Runners that no longer exist are included. A runner that was never scraped (see M5) does not appear and has to be searched in Loki.

Panels on this dashboard: CPU detail (`node_cpu_seconds_total` by mode), memory (`node_memory_MemAvailable_bytes`), disk I/O (`rate(node_disk_read_bytes_total[2m])` + write), and a Loki logs panel:

```logql
{host="$runner_name"} | __error__ = ""
```

Because `runner_name` in Prometheus and `host` in Loki both carry the same `ephemeral-<mac>` value, switching from metrics to logs is a single click.

### Alert Rules

Four rules cover the fleet-level failure modes. Per-runner `NodeExporterDown`
is excluded by a job filter (`up{job!~".*-ephemeral"}`), added after M2
revealed that the unfiltered rule fired on every torn-down clone.

```yaml
groups:
  - name: ephemeral-runner-fleet
    rules:

      - alert: EphemeralRunnerFleetSaturated
        expr: >
          count(gitlab_runner_jobs{job="runner-ephemeral", state="running"} >= 1)
          == count(up{job="runner-ephemeral"} == 1)
          and count(up{job="runner-ephemeral"} == 1) > 0
        for: 2m
        labels:
          severity: warning
        annotations:
          summary: "All {{ $value }} ephemeral runners are executing jobs"
          description: >
            Every healthy runner holds a job. With concurrent = 1, the fleet
            is at capacity and further pipelines queue.

      # Fires when the job produces no series at all (no file_sd entries),
      # or when every registered target is unreachable (up == 0).
      # absent() on a filtered expression is the correct pattern: if
      # up{...} == 1 matches nothing (empty set), absent() returns 1.
      # count(up{...} == 1) == 0 does NOT work — count() over an empty set
      # returns empty rather than 0, so the == 0 comparison never matches.
      - alert: EphemeralRunnerFleetEmpty
        expr: absent(up{job="node-runner-ephemeral"} == 1)
        for: 2m
        labels:
          severity: critical
        annotations:
          summary: "No ephemeral runners visible to Prometheus"
          description: >
            Either no runners are registered in file_sd, or all registered
            runners are unreachable. CI jobs requiring ephemeral runners
            will queue immediately.

      # Only fires when some runners are registered but none are healthy.
      # 'unless' avoids the empty-set problem: count(== 1) over no healthy
      # runners returns empty, so count(== 1) == 0 would never match.
      # Instead: give me any registered runner (count > 0) UNLESS at least
      # one is healthy (count(== 1) >= 1). When the right side is empty
      # (no healthy runners), unless returns the left side — alert fires.
      - alert: EphemeralRunnerFleetBelowMinimum
        expr: >
          count(up{job="node-runner-ephemeral"}) > 0
          unless count(up{job="node-runner-ephemeral"} == 1) >= 1
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "Ephemeral runners registered but none healthy"
          description: >
            Every runner registered in file_sd is unreachable. Distinguishes a
            fleet that died from one that was never provisioned.

      # A runner is registered in file_sd but not responding.
      # Indicates the VM died without the deregister step running.
      # Resolves when the file_sd entry is removed via runner-lifecycle.sh deregister.
      - alert: EphemeralRunnerZombie
        expr: up{job="node-runner-ephemeral"} == 0
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "Zombie runner: {{ $labels.runner_name }}"
          description: >
            Runner is registered in Prometheus but not scraping.
            The VM likely crashed or was hard-stopped without deregistration.
            Investigate, then run: runner-lifecycle.sh deregister {{ $labels.runner_name }}
```

The `EphemeralRunnerFleetSaturated` rule depends on the second ephemeral
scrape job, which collects the GitLab Runner exporter on port 9252:

```yaml
  - job_name: 'runner-ephemeral'
    file_sd_configs:
      - files:
          - '/etc/prometheus/file_sd/runner_metrics/*.json'
        refresh_interval: 15s
```

**Rule revision note.** The saturation rule was originally built on
`rate(gitlab_runner_request_concurrency_exceeded_total[2m]) > 0` across all
healthy runners. M3 showed this metric counts rejected job *requests* against
the runner's request-concurrency limit, API poll backpressure, and does not
measure slot occupancy. A runner can be fully saturated (every `concurrent`
slot held by a running job) without the counter moving. The rule was
revised to compare `gitlab_runner_jobs{state="running"}` against the healthy
runner count, the direct gauge identified in M3-F1. The version above is the
deployed rule.

---

## Test Protocol M1: Fleet Visibility

| Field | Value |
|-------|-------|
| **Signal** | Fleet Visibility - the dashboard accurately reflects the number of active runners as the fleet changes size |
| **VM / Host** | 3 ephemeral runner VMs |
| **Alert Under Test** | `EphemeralRunnerFleetEmpty` |
| **Date** | 20.05.2026 |
| **Tester** | Jonas Konzett |

**Operational question answered:** Q1 - How many runners are available right now?

### Preconditions

- Fleet dashboard open in Grafana.
- Three runners cloned and started, all three registered with Prometheus.
- All three showing `up == 1` in Prometheus `/targets`.
- Panel 1 shows `3`. Panel 4 shows three green rows.

```powershell
Setup:
$vmrun  = "C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe"
$golden = ".\vmx-ansible\builds\gitlab-runner-ephemeral\gitlab-runner-ephemeral.vmx"   # run from Prototype\

# The VM must be powered off before cloning
& $vmrun -T ws stop $golden soft   # skip if already off

# Clone (choose unique destination paths for each instance)
& $vmrun -T ws clone $golden C:\tmp\ephemeral-1\ephemeral-1.vmx full
& $vmrun -T ws clone $golden C:\tmp\ephemeral-2\ephemeral-2.vmx full
& $vmrun -T ws clone $golden C:\tmp\ephemeral-3\ephemeral-3.vmx full

# Start all three - they run headless (no VMware window)
& $vmrun -T ws start C:\tmp\ephemeral-1\ephemeral-1.vmx nogui
& $vmrun -T ws start C:\tmp\ephemeral-2\ephemeral-2.vmx nogui
& $vmrun -T ws start C:\tmp\ephemeral-3\ephemeral-3.vmx nogui

# Derive the MAC-based instance name from each clone's VMX file
$mac1  = ((Select-String -Path C:\tmp\ephemeral-1\ephemeral-1.vmx `
             -Pattern 'ethernet0\.generatedAddress\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value) -replace ':',''
$name1 = "ephemeral-$mac1"

$mac2  = ((Select-String -Path C:\tmp\ephemeral-2\ephemeral-2.vmx `
             -Pattern 'ethernet0\.generatedAddress\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value) -replace ':',''
$name2 = "ephemeral-$mac2"

$mac3  = ((Select-String -Path C:\tmp\ephemeral-3\ephemeral-3.vmx `
             -Pattern 'ethernet0\.generatedAddress\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value) -replace ':',''
$name3 = "ephemeral-$mac3"

# Get IPs (waits for VMware Tools to report them)
$ip1 = & $vmrun -T ws getGuestIPAddress C:\tmp\ephemeral-1\ephemeral-1.vmx -wait
$ip2 = & $vmrun -T ws getGuestIPAddress C:\tmp\ephemeral-2\ephemeral-2.vmx -wait
$ip3 = & $vmrun -T ws getGuestIPAddress C:\tmp\ephemeral-3\ephemeral-3.vmx -wait

# Register with Prometheus using the same MAC-derived name
ssh -t packer@192.168.133.140 "sudo runner-lifecycle.sh register $name1 ${ip1}:9100"
ssh -t packer@192.168.133.140 "sudo runner-lifecycle.sh register $name2 ${ip2}:9100"
ssh -t packer@192.168.133.140 "sudo runner-lifecycle.sh register $name3 ${ip3}:9100"
```

### Procedure

```bash
# Record baseline
date --iso-8601=seconds   # T0: fleet size = 3

# Gracefully stop runner A (simulates normal teardown after job completes)
ssh -t packer@192.168.133.140 "sudo runner-lifecycle.sh deregister $name1"
& $vmrun -T ws stop "C:\tmp\ephemeral-1\ephemeral-1.vmx" soft

date --iso-8601=seconds   # T1: runner A stopped and deregistered

# In Grafana - observe:
# Panel 1: 3 → 2 within one refresh interval (~15s after deregister)
# Panel 4: runner A row turns grey/ends (no red - clean exit)
# Panel 2: Unhealthy runners count stays 0

# Wait 2 minutes, then stop runner B
ssh -t packer@192.168.133.140 "sudo runner-lifecycle.sh deregister $name2"
& $vmrun -T ws stop "C:\tmp\ephemeral-2\ephemeral-2.vmx" soft
date --iso-8601=seconds   # T2: runner B stopped and deregistered

# Panel 1: 2 → 1
# Panel 4: runner B row ends cleanly

# Start a new runner D (different clone)
& $vmrun -T ws clone $golden "C:\tmp\ephemeral-4\ephemeral-4.vmx" full
& $vmrun -T ws start "C:\tmp\ephemeral-4\ephemeral-4.vmx" nogui
# Wait ~30 s for first-boot service, then register:
$mac4  = ((Select-String -Path C:\tmp\ephemeral-4\ephemeral-4.vmx `
             -Pattern 'ethernet0\.generatedAddress\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value) -replace ':',''
$name4 = "ephemeral-$mac4"
$ip4 = & $vmrun -T ws getGuestIPAddress C:\tmp\ephemeral-4\ephemeral-4.vmx -wait
ssh -t packer@192.168.133.140 "sudo runner-lifecycle.sh register $name4 ${ip4}:9100"
date --iso-8601=seconds   # T3: runner D registered

# Panel 1: 1 → 2
# Panel 4: new row appears for runner D
```

### Observed Outcome

- runner A: ephemeral-000c29dccc5f
- runner B: ephemeral-000c2975dda0
- runner C: ephemeral-000c2921b8c8
- runner D: ephemeral-000c294a21fc


| Event | Expected dashboard response | Observed |
|-------|---------------------------|----------|
| T1: runner A deregistered | <= 15 s | 15 s |
| T1: runner A state timeline | Yes | Yes |
| T2: runner B deregistered | <= 15 s | 15 s |
| T3: runner D registered | <= 15 s | 15 s |
| T3: runner D state timeline | New green row appears | Yes |
| Panel 2 Unhealthy Runners count (zombies) throughout | 0 | 0 |

### Key Finding - M1

A clean teardown (deregister-before-stop) produces no red, instead the row simply ends. Visual distinction between "runner finished its job" and "runner crashed." Only unexpected red rows require attention.

---

# Test Protocol M2: Fleet Health Alert

| Field | Value |
|-------|-------|
| **Signal** | Fleet Health - `EphemeralRunnerFleetEmpty` and `EphemeralRunnerFleetBelowMinimum` fire correctly when the fleet cannot serve CI demand.  |
| **VM / Host** | Two ephemeral runner VMs, GitLab Server (VM1), Monitoring Stack (VM4) |
| **Alert Under Test** | `EphemeralRunnerFleetEmpty`, `EphemeralRunnerFleetBelowMinimum`, `EphemeralRunnerZombie` |
| **Date** | 20.05.2026 |
| **Tester** | Jonas Konzett |

**Operational questions answered:** Q1 - How many runners are available right now? Q2 - Is the fleet about to cause CI backlogs? Q4 - Is a registered runner stuck or cleanly dead?

### Preconditions

- M1 completed. One runner active (runner C).
- All alerts in Normal state.

### Procedure

```bash
# ── PHASE 1: Trigger BelowMinimum ────────────────────────────────────────
# Current state: 1 runner active, threshold is 1.
# BelowMinimum fires when count < 1
# Confirm the alert is in Normal state at count = 1.

# Hard kill runner C (no deregister, crash simulation)
& $vmrun -T ws stop "C:\tmp\ephemeral-3\ephemeral-3.vmx" hard
date --iso-8601=seconds   # T_crash

# Within 15 s: runner C flips to up=0 in Prometheus.
# Panel 2 (zombies): 0 → 1.
# Panel 4: runner C row turns red.
date --iso-8601=seconds   # T_down: first up=0 observed

# After 2 min: EphemeralRunnerFleetEmpty fires (count == 0 for 2m).
date --iso-8601=seconds   # T_alert_empty

# After 5 min: EphemeralRunnerZombie fires (up==0 for 5m).
date --iso-8601=seconds   # T_alert_zombie

# ── PHASE 2: Deregister the zombie, observe resolution ────────────────────
ssh -t packer@192.168.133.140 "sudo runner-lifecycle.sh deregister ephemeral-$mac3"
date --iso-8601=seconds   # T_deregister

# EphemeralRunnerZombie resolves immediately (no more up==0 series).
# EphemeralRunnerFleetEmpty stays Firing (still no healthy runners).
date --iso-8601=seconds   # T_zombie_resolved

# ── PHASE 3: Provision a new runner, confirm fleet recovery ──────────────
& $vmrun -T ws clone $golden "C:\tmp\ephemeral-2\ephemeral-2.vmx" full
& $vmrun -T ws start "C:\tmp\ephemeral-2\ephemeral-2.vmx" nogui
# Wait for first-boot, register:
ssh -t packer@192.168.133.140 "sudo runner-lifecycle.sh register ephemeral-$mac5 ${IP2}:9100"
date --iso-8601=seconds   # T_recovery

# EphemeralRunnerFleetEmpty resolves within 15 s.
# EphemeralRunnerFleetBelowMinimum resolves at same time (count ≥ 1).
date --iso-8601=seconds   # T_resolved
```

### Timeline reconstruction


| Event | Timestamp | Source |
|-------|-----------|--------|
| T_crash | ≈ 12:44:52 | kill happened between last UP (12:44:45) and first DOWN (12:45:00) |
| T_down | 12:45:00 | CSV - first DOWN scrape for ephemeral-000c29dccc5f |
| T_alert_empty | 12:47:09 | Alert: EphemeralRunnerFleetEmpty firing |
| T_alert_zombie | 12:50:09 | Alert: EphemeralRunnerZombie firing |
| T_alert_belowmin | 12:50:09 | Alert: EphemeralRunnerFleetBelowMinimum firing |
| T_deregister | ≈ 12:51:45–12:52:09 | last DOWN scrape 12:51:30, zombie resolved 12:52:09 |
| T_zombie_resolved | 12:52:09 | Alert: EphemeralRunnerZombie resolved |
| T_belowmin_resolved | 12:52:09 | Alert: EphemeralRunnerFleetBelowMinimum resolved |
| T_recovery | 12:54:00 | CSV - first UP scrape for ephemeral- (recovery runner) |
| T_resolved | 12:54:09 | Alert: EphemeralRunnerFleetEmpty resolved |

### Observed Outcome

| Measurement | Expected | Observed |
|-------------|----------|----------|
| T_crash → T_down (crash to first up=0) | <= 15 s | 15 s |
| T_down → T_alert_empty (for: 2m) | ~2 min 15 s | 2 min 9 s |
| T_down → T_alert_zombie (for: 5m) | ~5 min 15 s | 5 min 9 s |
| T_deregister → EphemeralRunnerZombie resolves | <= 15 s | 39 s (last DOWN 12:51:30 → resolved 12:52:09) |
| EphemeralRunnerFleetEmpty stays Firing after deregister? | Yes | Yes |
| T_recovery → EphemeralRunnerFleetEmpty resolves | <= 15 s | 9 s |
| Panel 1 after T_recovery | 1 | 1 |
| Panel 2 after T_deregister | 0 | 0 |

### Key Findings - M2

- Dead Runner deregistration resolves the `EphemeralRunnerZombie` alert immediately, but `EphemeralRunnerFleetEmpty` stays Firing because the fleet is still empty. 

- The `absent()` guard in `EphemeralRunnerFleetEmpty` is needed for correct alerting. Without it, when every `file_sd` entry is removed (all runners deregistered), there are no `up{job="node-runner-ephemeral"}` series at all and `count() == 0` would return no data instead of `0`, and the alert never fires. 

- Total time-to-alert from crash: 2 min 9 s for FleetEmpty, 5 min 9 s for Zombie. For CI/CD, this means approximately two minutes of job queuing before the monitoring system sends a page.

# M3: Fleet Saturation Under Concurrent Demand
 
| Field | Value |
|-------|-------|
| **Signal** | Saturation - CI-layer job-slot saturation, invisible to infrastructure metrics |
| **VM / Host** | Two ephemeral runner VMs, GitLab Server (VM1), Monitoring Stack (VM4) |
| **Alert Under Test** | `EphemeralRunnerFleetSaturated` |
| **Date** | 20.05.2026 |
| **Tester** | Jonas Konzett |
 
**Operational question answered:** Q2 - Is the fleet about to cause CI backlogs?

## Preconditions
 
- Two ephemeral runners active, both showing `up == 1` in Prometheus.
- `.gitlab-ci.yml` updated with a job that holds the runner for a predictable duration:
```yaml
saturation-test:
  script:
    - echo "START $(date --iso-8601=seconds) runner=$CI_RUNNER_DESCRIPTION"
    - stress-ng --cpu 1 --timeout 120s
    - echo "END $(date --iso-8601=seconds)"
  timeout: 5 minutes
```

### Procedure
 
```bash
date --iso-8601=seconds   # T0
 
# Trigger 4 pipelines simultaneously:

# Use the GitLab API to trigger 4 pipelines in rapid succession.
# Each pipeline contains the saturation-test job (sleeps 120s).
 
for i in 1 2 3 4; do
  curl --request POST \
    "http://192.168.133.135/api/v4/projects/1/pipeline?ref=master" \
    --header "PRIVATE-TOKEN: glpat-..." \
    --header "Content-Type: application/json" \
    --data '{"ref": "master"}' &
done
wait
date --iso-8601=seconds   # T_trigger: all 4 pipelines requested
 
# ── Observe saturation window in Grafana ─────────────────────────────────
# Panel 22 (Jobs running): 0 → 2 at first scrape after T_trigger.
# Panel 21 (Fleet job capacity): 2 (unchanged).
# Panel 1  (Active runners): 2, green (unchanged).
# Panel 2  (Unhealthy runners): 0 (unchanged).
 
# ── Wait for all 4 jobs to complete ─────────────────────────────────────
# Wave 1 (pipelines 1+2): stress-ng runs 120 s on each runner.
# Wave 2 (pipelines 3+4): picked up immediately when wave 1 ends.
# Total saturation window: ~4 minutes (2 waves × 120 s).
```
 
### Observed Outcome
 
### Timeline Reconstruction
 
| Event | Timestamp | Source |
|-------|-----------|--------|
| T_trigger | 14:04:01 | API response (`created_at`) |
| Wave 1 jobs accepted | 14:04:03–14:04:04 | PAM `su` session opened on both runners |
| First scrape: jobs_running = 2 | 14:04:15 | Prometheus CSV |
| Wave 1 stress-ng CPU peak (dda0) | 14:06:00 | Node Exporter CPU: 99.9% |
| Wave 1 stress-ng CPU peak (cc5f) | 14:06:15 | Node Exporter CPU: 99.5% |
| Wave 1 ends / Wave 2 starts | 14:06:04–14:06:05 | PAM session close (wave 1) + open (wave 2) |
| Wave 2 stress-ng CPU peak (cc5f) | 14:08:00 | Node Exporter CPU: 99.9% |
| Wave 2 stress-ng CPU peak (dda0) | 14:08:15 | Node Exporter CPU: 91.2% |
| Wave 2 ends | 14:08:04–14:08:05 | PAM session closed on both runners |
| jobs_running → 1 | 14:08:15 | Prometheus CSV |
| jobs_running → 0 | 14:08:30 | Prometheus CSV |


### Metric Comparison - Infrastructure vs. CI Layer
 
| Panel | What it reports during saturation | Interpretation |
|-------|-----------------------------------|----------------|
| Panel 1 - Active runners | **2 (green)** throughout | Fleet is alive. Says nothing about capacity. |
| Panel 2 - Unhealthy runners | **0** throughout | No crashed runners. |
| Panel 4 - Fleet avg CPU | Ramps from 1.3% → 99.9%, then back | Confirms load, but the 2 min rate window smears the signal. CPU takes ~2 min to visually reach 100%. |
| Panel 21 - Fleet job capacity | **2** throughout | The ceiling. Does not change with load. |
| **Panel 22 - Jobs running** | **2 (red)** for 240 s continuously | **The saturation signal.** 2/2 = every slot occupied. Only panel that directly answers Q2. |
| Panel 23 - Jobs running per runner | Both lines at 1 for 240 s | Per-runner breakdown. Shows each runner holding exactly 1 job. |
 
### Blind Spot
 
During the saturation window (14:04:15–14:08:15), every Node Exporter panel reported a healthy fleet. `Active runners = 2`, `Unhealthy = 0`, state timeline all green. An operator monitoring only the infrastructure layer would see no indication that CI pipelines were queuing. Only the Jobs running panel revealed that both runners were at their `concurrent` limit.

---
### Three-Surface Correlation Table
 
| Question | `gitlab_runner_jobs` (`:9252`) | Node Exporter CPU (`:9100`) | Logs (PAM/Loki) |
|----------|-------------------------------|----------------------------|------------------|
| Is the fleet saturated? | Yes - 2/2 slots occupied | Cannot answer - CPU shows load, not job count | Cannot answer directly |
| Which runner is busy? | Yes - per-runner breakdown | Yes - CPU spike identifies active runner | Yes - `su` session identifies active user |
| When did a job start? | Within 1 scrape (≤ 15 s) | Within 1 rate window (~2 min to reach peak) | Exact second |
| When did the wave boundary occur? | Invisible (stayed at 2) | Visible as rate-window dip/rise (~30 s smear) | Exact second (session close + open) |
| Would an I/O-bound job be detected? | Yes - job slot is occupied regardless of CPU profile | No - near-zero CPU looks like idle | Yes - session would still appear |

## Key Findings
  
### F1: `gitlab_runner_jobs{state="running"}` Is the Direct Saturation Signal
 
Unlike CPU (which requires a rate window and is load-type-dependent), `gitlab_runner_jobs{state="running"}` is a direct gauge of job-slot occupancy. It transitions instantly from 0 to 1 when a job starts, with no rate-window warmup delay. The saturation condition is:
 
```promql
sum(gitlab_runner_jobs{state="running"}) >= sum(gitlab_runner_concurrent)
```

# Test Protocol M4: Job-to-Runner Trace

| Field | Value |
|-------|-------|
| **Signal** | Cross-surface correlation - validates the end-to-end investigation workflow from a GitLab job failure to runner metrics and logs |
| **VM / Host** | Ephemeral runner, GitLab Server (VM1), Monitoring Stack (VM4) |
| **Alert Under Test** | None |
| **Date** | 21.05.2026 |
| **Tester** | Jonas Konzett |

## Operational Question
 
**Q3: A job failed - what happened on the runner that ran it?**
 
A failed pipeline in GitLab: was the failure caused by the job script itself or by a runner-level problem (resource exhaustion, crash, network issue)? The runner may still be alive or already torn down.

## Preconditions
 
- One ephemeral runner active, registered in GitLab and Prometheus.
- Loki receiving system logs via Promtail with `host` label set to the MAC-derived hostname.
- Test job `.gitlab-ci.yml`:
```yaml
trace-test-job:
  script:
    - echo "START $(date --iso-8601=seconds) runner=$CI_RUNNER_DESCRIPTION"
    - stress-ng --cpu 1 --timeout 60s
    - echo "FAIL $(date --iso-8601=seconds)"
    - exit 1
  timeout: 5 minutes
```
 
The job produces a 60 s CPU signature and then fails deliberately.

### Procedure

```bash
# STEP 1: update the .gitlab-ci.yml with the test job 
$content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((Get-Content .\.gitlab-ci-fail.yml -Raw)))  

# And then trigger the pipeline
curl --request PUT `                                                                
>>   "http://192.168.133.135/api/v4/projects/1/repository/files/.gitlab-ci.yml" `
>>   --header "PRIVATE-TOKEN: glpat-..." `
>>   --header "Content-Type: application/json" `
>>   --data "{`"branch`": `"master`", `"content`": `"$content`", `"encoding`": `"base64`", `"commit_message`": `"replace ci with failing trace test job`"}"


# Project → Pipelines → Run pipeline)

# ── STEP 2: Watch the fleet dashboard during the job 
# Panel 3 (per-runner CPU): the runner executing the job should show a CPU spike

# This identifies which runner picked up the job by CPU signature

# ── STEP 3: Job fails - find it in GitLab ────────────────────────────────
# GitLab UI → Project → Pipelines → the failed job
# In the job detail page, the runner description is shown.
# It reads: ephemeral-000c29a1d87a

# ── STEP 4: Open the per-runner dashboard ──────────────────────
# In Grafana:
# → select runner_name = ephemeral-000c29a1d87a from the dropdown
# → set time range to cover
# We should see:
# - CPU panel: clear spike matching the stress-ng window
# - Memory panel: stable (stress-ng CPU method doesn't consume memory)

```

## Observed Outcome
 
### Timeline
 
| Time | Source | Event |
|------|--------|-------|
| 12:32:51.266 | Runner log (Loki) | `Checking for jobs... received` - job=16, correlation\_id=`01KS51GPVXCMDW4XEPVHXJRDZV` |
| 12:32:51.306 | Runner log | `Added job to processing list` - builds=1, max\_builds=1, time\_in\_queue\_seconds=1 |
| 12:32:51.312 | PAM log | `su` session opened for user gitlab-runner (uid=995) |
| 12:32:51 | GitLab job trace | `START 2026-05-21T12:32:51+02:00` |
| 12:33:00 | Prometheus | `gitlab_runner_jobs{state="running"}` still **0** - scrape missed the job |
| 12:33:15 | Prometheus | `gitlab_runner_jobs{state="running"}` = **1** - first detection |
| 12:33:51.958 | Runner log | `WARNING: Job failed: exit status 1` - duration\_s=60.651, exit\_code=1 |
| 12:33:52.066 | Runner log | `Submitting job to coordinator... job failed` - job-status=failed |
| 12:33:52.066 | Runner log | `Removed job from processing list` - builds=0 |
| 12:34:00 | Prometheus | `gitlab_runner_jobs{state="running"}` still **1** - scrape lag |
| 12:34:02.137 | Systemd | `user-995.slice: Consumed 1min 325ms CPU time` |
| 12:34:15 | Prometheus | `gitlab_runner_jobs{state="running"}` = **0** - failure reflected |


### Outcome Table
 
| Measurement | Expected | Observed |
|-------------|----------|----------|
| CPU spike visible on fleet dashboard | Yes | Yes - 2.7% to 59.3% |
| Correct runner identified from CPU alone | Yes | Yes |
| Loki: job accepted entry | Yes | Yes - with job=16 at 12:32:51.266 |
| Loki: job failed entry | Yes | Yes - with duration\_s=60.651 and exit\_code=1 |
| `jobs_running` start detection latency | ≤ 15 s | **24 s** (12:32:51 → 12:33:15) |
| `jobs_running` end detection latency | ≤ 15 s | **23 s** (12:33:52 → 12:34:15) |
| CPU [2m] time to baseline after job end | ~2 min | 128 s |
| CPU [1m] time to baseline after job end | ~1 min | 68 s |


## Log Correlation
 
### What the logs contain that metrics cannot
 
The runner log carries structured fields that no Prometheus metric exposes:
 
| Field | Value | Why it matters |
|-------|-------|----------------|
| `job` | 16 | Links directly to the GitLab job ID |
| `correlation_id` | `01KS51GPVXCMDW4XEPVHXJRDZV` | Cross-system trace from runner log to GitLab UI to Gitaly |
| `exit_code` | 1 | The metric shows a job ended; only the log says *how* |
| `duration_s` | 60.651418154 | Exact to microseconds - metric resolution is 15 s at best |
| `failure_reason` | (empty) | Empty means script failure, not runner crash or timeout. |
| `time_in_queue_seconds` | 1 | How long the job waited before pickup; invisible in every metric |
| `project_full_path` | root/demo-app | Which project; invisible in runner metrics |
 
## M4-F1: Consistent Hostname Is Critical for Correlation
A consistent naming scheme of the ephemeral runners across all systems is critical for cross-surface correlation. The MAC-derived hostname is a stable identifier that appears in GitLab, Prometheus, and Loki, enabling end-to-end traceability. 

### M4-F2: Detection Latency Can Reach 2× the Scrape Interval
The jobs_running gauge took 24 s to detect the job start, despite the 15 s scrape interval. The scrape at 12:33:00, nine seconds after the job was already in the processing list, still read 0. 
This means we should budget up to 30 seconds (2× scrape interval) for gauge-based detection, not 15 s. For very short-lived jobs (under ~30 seconds) the metric may not capture the job.

---

# Test Protocol M5: Minimum Viable Runner Lifetime

| Field | Value |
|-------|-------|
| **Signal** | Observability floor - the minimum runner lifetime at which Prometheus and Loki produce usable data |
| **VM / Host** | Ephemeral runner clones from golden image, Monitoring Stack (VM4) |
| **Date** | 21.05.2026 |
| **Tester** | Jonas Konzett |

**Limits for Q1 and Q3:** If a runner was very short-lived, is any monitoring data available at all?
 
Prometheus pulls metrics every 15 seconds. Promtail pushes logs immediately. These two models have fundamentally different minimum-lifetime requirements. This test determines where each one breaks down.
 
## Background
 
Every previous test used runners that lived long enough for both Prometheus and Loki to capture data. But in a production ephemeral fleet, runners may exist for only seconds. A fast job, a failed boot, an immediate teardown. The monitoring system must degrade gracefully: an operator needs to know whether "no data" means "nothing happened" or "something happened too fast to observe."
 

### Procedure

A PowerShell script (lifecycle-test.ps1) automates each trial: clone the golden image, boot the VM, wait for the target lifetime, then hard-stop it without deregistering. After each hard-stop, the script queries both Prometheus and Loki for any data collected during the runner's life. Then after a few seconds, deregister for a clean slate before the next trial.

```powershell
# Dot-source to load the helper functions
. .\lifecycle-test.ps1

# Run a single trial
Invoke-Trial -LifetimeSeconds 60
# Do for multiple lifetimes: 10s, 30s, 60s, 120s, 300s

# Re-query the last trial's results without running a new one
Invoke-Query

# Keep the clone directory for post-mortem inspection
Invoke-Trial -LifetimeSeconds 120 -KeepClone
```
 
## Results - Primary Trials
 
| Lifetime | Runner | Prometheus scrapes | First UP scrape | Loki data? | 
|----------|--------|-------------------|----------------|------------|
| **300 s** | 000c2939cec5 | 20 UP, 1 DOWN | 16:27:45 (+25 s) | Yes |
| **120 s** | 000c29943c73 | 7 UP, 2 DOWN | 16:34:45 (+29 s) | Yes |
| **60 s** | 000c29421a4b | 4 UP, 1 DOWN | 16:37:30 (+18 s) | Yes |
| **30 s** | 000c2918fcdf | 1 UP, 2 DOWN | 16:39:15 (+25 s) | Yes |
| **10 s** | 000c299d4f2e | 0 | never | No | - |
 
## Results - Boundary Trials (15 s and 20 s)
 
Repeated trials to test whether the results are deterministic at the boundary.
 
### 15 s (ephemeral-000c293d5618) - 3 runs
 
| Run | Prometheus UP? | `node_boot_time` found? | Loki lines (per-stream) |
|-----|---------------|------------------------|------------------------|
| 1 (17:11:41) | No - DOWN at 17:12:15 | No | 128 |
| 2 (17:13:32) | **Yes** - UP at 17:14:00 | Yes | 114 |
| 3 (17:15:08) | No - DOWN at 17:15:30 | No | 115 |
 
Prometheus caught the runner alive in **1 of 3 runs**. purely a matter of scrape alignment.
 
### 20 s (ephemeral-000c2927690b) - 4 runs
 
| Run | Prometheus UP? | `node_boot_time` found? | Loki lines (per-stream) |
|-----|---------------|------------------------|------------------------|
| 1 (17:16:00) | No - DOWN at 17:16:30 | No | 36,052 |
| 2 (17:17:43) | No - DOWN at 17:18:15 | No | ~36,150 |
| 3 (17:19:14) | No - DOWN at 17:19:45 | No | ~36,150 |
| 4 (17:21:06) | **Yes** - UP at 17:21:30 | Yes | ~36,140 |
 
Prometheus caught the runner alive in **1 of 4 runs**.
 
### Loki Log Rate (from Grafana export)
 
| Runner | First log data | Boot-to-first-log |
|--------|---------------|-------------------|
| 300 s - cec5 | 16:27:32 | **12 s** |
| 120 s - 3c73 | 16:34:27 | **11 s** | 
| 60 s - 1a4b | 16:37:23 | **11 s** |
| 30 s - fcdf | 16:39:01 | **11 s** | 
| 10 s - 4f2e | - | never |

### M5-F1: Prometheus at Short Lifetimes Is Non-Deterministic
 
For runners that live 15–30 seconds, whether Prometheus captures a single UP scrape depends entirely on timing. The firstboot self-registration completes at ~15–25 s after boot, and the runner dies shortly after. Whether a scrape happens to land in that narrow window is random:
 
- 15 s lifetime: 1 of 3 runs caught UP
- 20 s lifetime: 1 of 4 runs caught UP  
- 30 s lifetime: 1 of 1 runs caught UP 

A single UP scrape is enough to prove the runner existed but not enough to compute any rate-based metric (`rate()` needs at least two points). For CPU utilization, disk I/O, or network throughput, **the minimum useful lifetime is ~60 s** (4+ scrapes, enough for a `[1m]` rate window).

### M5-F2: MAC Reuse Across Runs Causes Data Accumulation
 
When the same clone path is used, VMware generates the same MAC address. Since the hostname is MAC-derived, repeated trials share the same `host` label in Loki. The `count_over_time[30m]` query accumulates lines across all runs within the window. The 20 s runner's 4th run reported 144,488 lines (4 × ~36,050). In a production fleet, two runners that happen to receive the same MAC would have their log data co-mingled under the same label.


### VM Alive time 
- **Below 11 s:** No observability.  
- **11–17 s:** Journal logs only - confirms boot, no application data.  
- **17–30 s:** Full logs, Prometheus non-deterministic.  
- **30–60 s:** Full logs, Prometheus present but too sparse for rates.  
- **Above 60 s:** Both systems fully operational.

---

## Monitoring Blind Spots (Documented Gaps)

| Gap | What is invisible | Impact | Mitigation | Validated by |
|-----|-------------------|--------|------------|-------------|
| GitLab runner count vs. Prometheus target count | When the two registries diverge, neither system reports the discrepancy | An engineer relying on one system has an incomplete picture | Manual cross-check via GitLab API | self-registration creates targets the script does not expect |
| Runners shorter than ~60 s | Prometheus has too few scrapes for rate-based metrics; CPU, disk I/O, and network throughput are unavailable | Fleet dashboard shows the runner existed but provides no resource utilization data | Use Loki as the primary investigation surface for short-lived runners; lower scrape interval to ~5 s for some improvement | M5-F1 (minimum useful lifetime is ~60 s for rate metrics) |
| Runners shorter than ~11 s | Neither Prometheus nor Loki has data - the VM never boots far enough for any logging or scraping infrastructure to start | Runner is completely invisible to monitoring; indistinguishable from "never existed" | Not mitigable within the current architecture - the VM boot sequence is the hard floor | M5 (10 s trial: zero data in both systems) |
| Non-deterministic Prometheus at 15–30 s lifetimes | Whether a scrape lands during the brief alive window is random (observed: 1/3 at 15 s, 1/4 at 20 s) | "No Prometheus data" for a runner in this range does not mean it never existed - only that the scrape missed it | Loki confirms existence; do not treat absent Prometheus data as evidence of non-existence for runners under 30 s | M5-F1 (repeated trials at same lifetime produced different Prometheus outcomes) |
| MAC reuse across clone paths | Same clone directory produces the same VMware MAC, causing multiple runner lifetimes to share a single `host` label in Loki | Log queries return co-mingled data from different runner instances; `count_over_time` accumulates across runs | Use unique clone directories per instance, or include a unique identifier beyond MAC in the runner name | M5-F2 (20 s trial: 4th run reported 144,488 cumulative lines) |
| `runner-firstboot.service` failure | VM boots but runner never registers in GitLab; Loki may carry the wrong label | VM consumes host resources silently; CI workload not processed | Textfile collector metric: `runner_firstboot_success` (0/1); alert on 0 | Not directly tested |
| Runner stuck executing a hung job | `up=1`, runner is alive; no metric indicates the job is stuck | Long-lived runner making no progress is indistinguishable from a healthy runner running a long job | Set job-level `timeout` in `.gitlab-ci.yml`; alert on `time() - node_boot_time_seconds > expected_max_lifetime` | Not directly tested |
| Unfiltered availability rules and expected churn | An expected teardown is indistinguishable from a crash to a rule without a job filter | `NodeExporterDown` (critical, 2m) fired on every clone teardown, 3 min ahead of the purpose-built `EphemeralRunnerZombie` (warning, 5m), inverting the intended severity. A clean teardown does not trigger it, because the target is removed first | Exclude fleet jobs by job-name filter | M2 (observed during crash test) |

---

## Summary

| Capability | Metric | Log | Alert | Validated |
|------------|--------|-----|-------|-----------|
| Know fleet size at any moment | Panel 1 - `count(up == 1)` | - | - | M1 |
| Spot a crashed runner immediately | Panel 4 - red row in state timeline | - | `EphemeralRunnerZombie` after 5 m | M1, M2 |
| Know when CI throughput is at risk | Panel 22 - `gitlab_runner_jobs` at capacity | - | `EphemeralRunnerFleetEmpty` after 2 m | M2, M3 |
| Detect CI-layer saturation (all slots full) | Panel 22 - `sum(jobs_running) >= sum(concurrent)` | - | `EphemeralRunnerFleetSaturated` | M3 |
| See which runner is busy | Panel 3 - per-runner CPU | PAM `su` session in Loki | - | M3, M4 |
| Find a specific failed job's runner | Match `runner_name` from GitLab job UI | `{host="ephemeral-<mac>"}` in Loki | - | M4 |
| Understand why the job failed | CPU / memory context | `exit_code`, `failure_reason`, `duration_s`, `correlation_id` | - | M4 |
| Trace a job across GitLab, Prometheus, and Loki | - | `correlation_id` from runner log matches Gitaly ID in GitLab UI | - | M4 |
| Determine if a short-lived runner left any trace | Prometheus: non-deterministic below 30 s, unusable below 60 s | Loki: reliable above 11 s (journal) / 17 s (full syslog) | - | M5 |
| Distinguish "never booted" from "booted but died fast" | No data = never booted (< 11 s) | Journal-only data = booted but died before file scraper (11–17 s) | - | M5 |
| Detect a runner stuck on a job | Panel 5 - runner age outlier | Last log entry timestamp | No alert - documented gap | Not directly tested |
| Detect first-boot failures | No metric - gap | `runner-firstboot` error in journald | No alert - documented gap | Not directly tested |


# Runner Identity and Naming Strategy

## The Problem

**M5-F2:** VMware Workstation generates the MAC address as a hash of the host ID and the VM file path. Cloning to the same directory path produces the same MAC every time, causing log data from separate runner lifetimes to converge under a single `host` label in Loki.

The naming strategy must satisfy three requirements simultaneously: cross-system consistency (the same identifier in GitLab, Prometheus, and Loki), uniqueness per runner lifetime, and operational readability (we can extract useful context from the name alone).

## Strategy 1: MAC-Derived Hostname (Current)

**Format:** `ephemeral-000c29dccc5f`

The MAC address is read from the VMX file after VMware writes `ethernet0.generatedAddress` at power-on. The `runner-lifecycle.sh` script strips colons and prepends `ephemeral-`. This value becomes the Linux hostname (set by `runner-firstboot.sh`), the Prometheus `runner_name` label (via `file_sd`), and the Loki `host` label (via Promtail).

**Strengths:** No external coordination needed. The MAC is unique per clone path without any central registry or counter service. The identifier is deterministic. The same clone always produces the same name, which simplifies debugging during development.

**Weaknesses:** The name is opaque (an operator cannot tell when the runner was created, what template it came from, or which pool it belongs to). MAC reuse across same-path clones violates uniqueness per lifetime (M5-F2).

**Verdict:** Sufficient for the thesis prototype where clone paths are manually varied. Insufficient for a production fleet where automated provisioning may reuse paths.

## Strategy 2: Timestamp + Random Suffix

**Format:** `runner-20260521T1232-a3f7`

Creation timestamp (to the minute) plus a 4-character random hex suffix for collision avoidance. Generated at clone time by the provisioning script and injected into the VM via a seed file or cloud-init user-data before first boot.

**Strengths:** Unique per runner lifetime without any external coordination. The timestamp is immediately readable. An operator looking at `runner-20260521T1232-a3f7` in Grafana knows it was created on May 21st at 12:32. This is directly useful for the fleet age panel (Panel 5) and for incident timelines.

**Weaknesses:** Template version and pool membership are invisible. The minute-resolution timestamp means runners created within the same minute need the random suffix to distinguish them.

**Verdict:** Good general-purpose strategy. Solves the uniqueness and readability problems.

## Strategy 3: Structured Name with Template Version

**Format:** `runner-pool01-v3.2-0047`

Encodes the pool name, template version (from the Packer build), and a sequential instance number. An operator seeing this name in Grafana immediately knows: pool `01`, template `v3.2`, instance `47`.

**Strengths:** Highest information density. Two runners from the same pool showing different metric baselines can be compared by version. If `runner-pool01-v3.2-0047` and `runner-pool01-v3.1-0048` diverge, the version difference is visible in the name itself. 

**Weaknesses:** Requires a coordination service to maintain the sequence counter. That counter becomes a single point of failure for provisioning. If it is unavailable, no runners can be named, and therefore no runners can be provisioned. 

**Verdict:** Introduces more operational complexity.

## Strategy 4: Hostname + Info Metric

**Format:** Simple unique hostname + Prometheus info metric carrying structured metadata.

The hostname remains simple and unique - either MAC-derived with `uuid.action="create"` forced in the VMX (guaranteeing a fresh MAC per clone regardless of path), or timestamp-based as in Strategy 2. The metadata moves into a textfile collector metric written by `runner-firstboot.sh` during boot:

```
# HELP runner_info Ephemeral runner metadata
# TYPE runner_info gauge
runner_info{template_version="3.2.1",pool="pool01",packer_build_id="abc123",boot_time="2026-05-21T12:32:00Z"} 1
```

This file is placed in the Node Exporter's textfile collector directory (`/var/lib/node_exporter/textfile_collector/runner_info.prom`) and is scraped automatically alongside all other Node Exporter metrics. The Grafana Labs documentation describes this as the standard approach for exposing machine-level metadata via Node Exporter.

At query time, PromQL's `group_left` join attaches the metadata to any metric:

```promql
# CPU utilization annotated with template version
(1 - rate(node_cpu_seconds_total{mode="idle"}[2m]))
* on(instance) group_left(template_version, pool)
runner_info
```

**Strengths:** No coordination service needed (the hostname is self-generated). Pool membership and template version are queryable without overloading the hostname. Adding new metadata fields (e.g., `hypervisor_host`, `packer_build_date`) requires only changing the textfile, no hostname format migration.

**Weaknesses:** The info metric is only available while the runner is being scraped. For runners shorter than ~60 s (M5-F1), the metadata may never be collected. In that case, the operator must fall back to Loki, where the same metadata could be logged as structured fields in the firstboot log entry.

**Verdict:** Good separation of concerns.

## Summary

| Strategy | Uniqueness | Readability | Coordination needed | Complexity |
|----------|-----------|-------------|--------------------|----|
| MAC-derived (current) | Fails on path reuse | complex | None | Low |
| Timestamp + suffix | Yes | Time visible | None | Low |
| Structured name | Yes | Full context  | Sequence counter | High |
| Hostname + info metric | Yes | Time visible | None | Medium |