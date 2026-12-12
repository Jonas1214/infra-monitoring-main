# Monitoring Prototype - Failure Scenario Test Protocols

## Node Exporter & Infrastructure Validation

**Structured by the USE Method (Utilization, Saturation, Errors)**

Bachelor Thesis - Jonas Konzett | OMICRON / GitLab ALM Monitoring

Test execution period: 07.04-13.04.2026 + 26.05.2026

Rules in this document exist at test time and may change throughout the next docs as the prototype evolved. 

---

# Purpose & Scope

This document provides structured test protocols for validating the Node Exporter-based failure detection capability of the GitLab ALM monitoring prototype. Each protocol is organized by the USE Method (Utilization, Saturation, Errors) applied to each infrastructure resource: CPU, Memory, Disk, and Network.

The USE Method structures each resource around three questions: 
- Utilization: How busy is it? 
- Saturation: Is work queuing? 
- Errors: Are there error events? 

This provides systematic coverage rather than just threshold testing.


> **Prerequisite:** Protocol P0 (Monitoring Pipeline Baseline) must pass before any other protocol provides valid evidence. Test P0 on all VMs.

---

# USE Coverage Matrix

This matrix shows which USE dimension each protocol validates per resource.

| Resource | Utilization | Saturation | Errors |
|----------|-------------|------------|--------|
| **CPU** | P1 - Alert tested | P2 - Metric validated | Documented gap (no metric exists) |
| **Memory** | P3 - Alert tested | P4 - Metric validated, P5 - Metric + Log correlated | Documented gap (not tested) |
| **Disk (Space)** | P6 - Alert tested | - | P8 - Log-only path |
| **Disk (I/O)** | P7 - Metric validated | P7 - Metric validated | P8 - Log-only path |
| **Network** | excluded | excluded | excluded |

---

# Protocol Overview

| # | Scenario | Resource | USE | Alert? | Result |
|---|----------|----------|-----|--------|--------|
| P0 | Monitoring Pipeline Baseline | Meta | - | NodeExporterDown | x Pass ☐ Fail |
| P1 | CPU Utilization | CPU | U | HighCPUUsage | x Pass ☐ Fail |
| P2 | CPU Saturation | CPU | S | None | x Pass ☐ Fail |
| P3 | Memory Utilization | Memory | U | HighMemoryUsage | x Pass ☐ Fail |
| P4 | Memory Saturation | Memory | S | None | x Pass ☐ Fail |
| P5 | Memory Saturation (OOM Kill) | Memory | S | None | x Pass ☐ Fail |
| P6 | Disk Space Exhaustion | Disk | U | DiskAlmostFull / Critical | x Pass ☐ Fail |
| P7 | Disk I/O Saturation | Disk | U+S | None | x Pass ☐ Fail |
| P8 | Disk Errors (Log-Only) | Disk | E | None | x Pass ☐ Fail |

---

# Documented Alert Coverage Gaps

The following USE dimensions have no alert rule defined.

| Gap | Rationale |
|-----|-----------|
| CPU Saturation (P2) | Load average thresholds depend on core count and workload profile, not generalizable as a static rule. |
| Memory Saturation (P4) | Swap rate thresholds are environment-specific. High swap on a system with fast SSD may be acceptable; on spinning disk, any swap is critical. |
| Disk I/O (P7) | I/O utilization thresholds depend on storage backend (SSD vs HDD, local vs network). No single threshold fits. |
| Network | VMware local network cannot be saturated. Network alerts require production baseline data. The Network failure scenarios are not tested in this prototype. |
| Disk Errors (P8) | Cannot be detected by Node Exporter metrics - log-based detection only via Promtail/Loki. |

---

# Monitoring Pipeline Validation

## P0: Monitoring Pipeline Baseline - Node Exporter Down

| Field | Value |
|-------|-------|
| **USE Dimension** | Pipeline Validation - Validates that the monitoring pipeline itself works before any USE dimension can be tested. Must pass first. |
| **VM / Host** | GitLab Server (VM 1) - then repeat on Runner (VM 2) and Application Host (VM 3) |
| **Alert Under Test** | NodeExporterDown - `up == 0` for 2 min (Critical) |
| **Date** | 07.04.2026 |
| **Tester** | Jonas Konzett |

### Preconditions (verify before starting)

- All Prometheus targets show UP at `http://localhost:9090/targets`
- All Prometheus alerts in Normal state
- Confirm Node Exporter running: `systemctl status node_exporter`

### Procedure (exact commands)

```bash
# Record baseline - note timestamp
date --iso-8601=seconds

# Stop Node Exporter
sudo systemctl stop node_exporter && date --iso-8601=seconds

# Watch Prometheus targets page - target should flip to DOWN
# Wait >2 minutes, observe Prometheus alert transition to Firing
# Record alert-fired timestamp

# Restart and verify recovery
sudo systemctl start node_exporter && date --iso-8601=seconds

# Verify target returns to UP and alert resolves to Normal
# Repeat on VM 2 and VM 3 sequentially
```

### Key Metrics to Observe in Grafana

- `up{job=~"node-.*"}` - drops to 0 when exporter stops  
- Data gap in all Node Exporter panels during outage window

### Expected Outcome (written before test)

- Prometheus target flips from UP to DOWN after the next scrape interval (~15s)
- NodeExporterDown alert transitions to Firing after 2 minutes
- Alert resolves to Normal after Node Exporter is restarted
- Data gap visible in metric panels exceeding ~2 min + scrape interval
- Identical behavior on all three VMs

### Observed Outcome

- VM 1 - Exporter stopped at: 15:34:20
- VM 1 - Target flipped DOWN at: 15:34:30
- VM 1 - Alert fired at: 15:36:45
- VM 1 - Exporter restarted at: 15:37:38
- VM 1 - Alert resolved at: 15:37:45


| Field | Value |
|-------|-------|
| **Alert fired at** | 15:36:45 |
| **Time-to-detection** | 10 seconds |
| **Screenshot ref.** | NE-DOWN-01- 01 to 06 |

### Log Correlation

| Field | Value |
|-------|-------|
| **Logs relevant?** | Minimal: systemd stop/start commands visible in journald |
| **Expected log signal** | journald: systemctl stop/start node_exporter commands |
| **Observed in Loki?** | - |



Gate check for all subsequent scenarios. Also validates that the monitoring pipeline produces identical detection behavior across VMs provisioned from the same Packer template

### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | Detection at the first DOWN scrape (10 s, bounded by the 15 s scrape interval). The rule entered Pending at the next 1-minute evaluation tick (15:34:45, +15 s alignment; evaluation_interval default of 1 m applies) and fired once Pending had held for the 2 m `for:` duration (15:36:45). Total: 10 s + 15 s + 2 m = 2 m 25 s.
|

---

# CPU Resource

## P1: CPU - Utilization

| Field | Value |
|-------|-------|
| **USE Dimension** | Utilization: Tests whether CPU busy percentage is correctly captured and whether the HighCPUUsage threshold alert fires within the expected window. |
| **VM / Host** | GitLab Server (VM 1) |
| **Alert Under Test** | HighCPUUsage - >90% for 5 min (Warning) |
| **Date** | 08.04.2026 |
| **Tester** | Jonas Konzett |

### Preconditions (verify before starting)

- stress-ng installed: `sudo apt install stress-ng -y`
- Baseline CPU usage below 20% (verify in Grafana)
- Note VM core count: `nproc` (needed to interpret load averages)
- GitLab web UI accessible
- All alerts in Normal state

### Procedure (exact commands)

```bash
# Record start time and core count
nproc && date --iso-8601=seconds

# Run CPU stress - 560s to ensure the 5m rate window warms up fully
# Use core count matching nproc output
stress-ng --cpu $(nproc) --timeout 560s --metrics-brief

# While stress runs:
# 1. Watch Grafana: CPU usage panel - should spike to ~100%
# 2. Record node_load5 value - compare to core count
# 3. Record node_procs_running value
# 4. Open GitLab web UI, note if page loads are slower

# After stress ends, verify CPU returns to baseline
# Record alert resolution timestamp
```

### Key Metrics to Observe in Grafana

- `1 - rate(node_cpu_seconds_total{mode="idle"}[5m])` - primary utilization metric, should approach 1.0; Tells us how busy the CPU is.
- `node_cpu_seconds_total` by mode - check user vs system vs iowait breakdown
- `node_load1` / `node_load5` - compare to nproc output to assess queue depth

### Expected Outcome (written before test)

- CPU usage starts to spike within the first scrape interval (15s) after stress-ng starts
- CPU metric spikes to ~100% in Grafana within a few scrape intervals
- HighCPUUsage alert fires - note: real time-to-alert is ~9–10 min (5m `for:` + 5m rate window warmup). Document this discrepancy.
- `node_load5` reaches approximately core count value (e.g., 4.0 on 4 cores = fully occupied)
- GitLab web UI may be noticeably slower during stress (cross-layer symptom)
- Alert resolves within 1–2 scrape intervals after stress ends

### Observed Outcome 

- Core count (nproc): 4
- Stress started at: 13:12:13
- CPU spike visible at: 13:12:15
- node_load5 peak value: 3.80
- Alert fired at: 13:21:44
- Alert resolved at: 13:22:44
- GitLab UI behavior during stress: no noticeable impact

| Field | Value |
|-------|-------|
| **Alert fired at** | 13:21:44 |
| **Time-to-detection** | 571 seconds (9min 31s)|
| **Screenshot ref.** | NE-DOWN-01- 01 to 06 |

### Log Correlation

| Field | Value |
|-------|-------|
| **Logs relevant?** | Only if GitLab services fail under load. CPU stress alone typically produces no application-level log output. |
| **Expected log signal** | - |
| **Observed in Loki?** | - |


### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | The 5m rate window calculates the CPU idle time as an average over the window, which can delay alert firing compared to the nominal `for:` duration. . This means that if we started the stress test 4 minutes ago, that 5min window still contains ~1 min of normal idle time, skewing the time the stress test needs to run before an alert gets fired |

---

## P2: CPU - Saturation

| Field | Value |
|-------|-------|
| **USE Dimension** | Saturation: Validates that load averages and process queue metrics correctly indicate CPU oversubscription. Demand exceeds available cores. |
| **VM / Host** | GitLab Server (VM 1) |
| **Alert Under Test** | Alert Under Test: None (HighCPUUsage fired incidentally due to oversubscription) |
| **Date** | 09.04.2026 |
| **Tester** | Jonas Konzett |

### Preconditions (verify before starting)

- stress-ng installed
- Note VM core count: `nproc`
- Baseline load average: `cat /proc/loadavg`
- Grafana Node Exporter Full dashboard open on System Load panel

### Procedure (exact commands)

```bash
# Record baseline
nproc && cat /proc/loadavg && date --iso-8601=seconds

# Oversubscribe CPU: use 2x core count to create saturation
stress-ng --cpu $(( $(nproc) * 2 )) --timeout 620s --metrics-brief

# While stress runs:
# 1. Watch node_load5 - should exceed nproc significantly
# 2. Record node_procs_running - should exceed core count
# 3. Record node_procs_blocked - indicates I/O-blocked processes

# After stress ends, watch load average decay pattern
# node_load1 recovers fastest, node_load15 slowest - document the lag
```

### Key Metrics to Observe in Grafana

- `node_load5` - should exceed nproc
- `node_procs_running` - processes actively running or waiting for CPU, saturated if exceeds core count
- `node_procs_blocked` - processes blocked on I/O (should be low for pure CPU test)

### Expected Outcome (written before test)

- `node_load5` reaches approximately 2x core count (e.g., ~8 on 4 cores)
- `node_procs_running` exceeds core count - direct evidence of queuing
- `node_procs_blocked` stays low (pure CPU test, no I/O contention)
- Context switch rate increases significantly compared to baseline
- No alert fires - saturation thresholds are environment-specific (documented gap)
- Load average decay: `node_load1` recovers within ~1 min, `node_load15` takes ~15 min

### Observed Outcome 

- Core count (nproc): 4
- Baseline load average: 1m: 0.14; 5m: 0.22;
- node_load5 peak: 7.47
- node_procs_running peak: 19
- node_procs_blocked value: 0


| Field | Value |
|-------|-------|
| **Alert fired at** | 10:01:44 (High CPU usage) |
| **Time-to-detection** | ~9.5 min |
| **Screenshot ref.** | - |

### Log Correlation

| Field | Value |
|-------|-------|
| **Logs relevant?** | No. Pure CPU saturation produces no log output. |
| **Expected log signal** | - |
| **Observed in Loki?** | - |

### Finding
`node_procs_running` is a more direct measure of CPU saturation than load averages, as it counts the number of processes actively running or waiting for CPU time. 19 processes running on a 4-core system indicates significant queuing.

### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | |

---

# Memory Resource

## P3: Memory - Utilization

| Field | Value |
|-------|-------|
| **USE Dimension** | Utilization: Tests whether MemAvailable correctly reflects real memory pressure and whether the HighMemoryUsage alert fires. Explicitly uses MemAvailable, not MemFree. |
| **VM / Host** | GitLab Server (VM 1) |
| **Alert Under Test** | HighMemoryUsage: MemAvailable < 10% of MemTotal for 5 min (Warning) |
| **Date** | 09.04.2026 |
| **Tester** | Jonas Konzett |

### Preconditions (verify before starting)

- Check baseline memory: `free -h` - record total, available, and swap
- Calculate target `--vm-bytes` value: aim to consume ~85% of MemTotal
- HighMemoryUsage alert rule configured in Prometheus `alert_rules.yml`
- All alerts in Normal state

### Procedure (exact commands)

```bash
# Record baseline
free -h && date --iso-8601=seconds

# Calculate fill: e.g., for 7.75 GB total; 10% = 775 MB (get below Alert threshold); Current MemAvailable: 2.604 GB
# Tested --vm-bytes: 2 × 2000M = 4000M total
# (theoretical minimum without swap: 2 × ~1330M = 2660M;
# empirically, 2 × 1300M was insufficient because the kernel
# offloaded a significant portion to swap (swappiness=60).
# 2000M/worker was determined experimentally.)

# Stress memory - adjust --vm-bytes based on your VM size
stress-ng --vm 2 --vm-bytes 2000M --vm-keep --timeout 600s

# Watch Grafana:
# 1. node_memory_MemAvailable_bytes dropping toward threshold
# 2. Compare MemAvailable vs MemFree - note the difference (cache reclamation)

# After stress ends, verify memory returns to baseline
```

### Key Metrics to Observe in Grafana

- `node_memory_MemAvailable_bytes` - PRIMARY utilization metric, should drop below 10% of MemTotal
- `node_memory_MemFree_bytes` - for comparison only, expected to be lower than MemAvailable (demonstrates why MemFree is misleading)
- `node_memory_Cached_bytes` - watch for cache reclamation as pressure increases
- `node_memory_Buffers_bytes` - should decrease under pressure as kernel reclaims

### Expected Outcome (written before test)

- `node_memory_MemAvailable_bytes` drops toward zero as stress consumes memory
- HighMemoryUsage alert fires when MemAvailable < 10% of MemTotal
- MemFree is lower than MemAvailable throughout.
- Cache/buffer metrics decrease as kernel reclaims them under pressure
- Memory returns to baseline after stress ends

### Observed Outcome 

- Baseline - MemTotal: 7.75 GB
- Baseline - MemAvailable: 33.6%
- Baseline - MemFree: 2.38 GB
- Baseline - Swap: 710 MB
- Tested --vm-bytes: 2000M per worker (2)
- Stress started at: 15:03:25
- MemAvailable low point: 4.78% 
- MemFree low point (for comparison): 155 MB
- Alert fired at: 15:08:44
- Alert resolved at: 15:13:44

| Field | Value |
|-------|-------|
| **Alert fired at** | 15:08:44 |
| **Time-to-detection** | 5:19 seconds |
| **Screenshot ref.** | - |

### Log Correlation

| Field | Value |
|-------|-------|
| **Logs relevant?** | No - utilization alone (without OOM) produces no log signal. |
| **Expected log signal** | - |
| **Observed in Loki?** | - |


### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | At the low point 95.2% of the memory was used, which is above the threshold of `MemoryCritical` (> 95% for 2 min). |

---

## P4: Memory - Saturation

| Field | Value |
|-------|-------|
| **USE Dimension** | Saturation: Validates that swap activity and page fault metrics correctly indicate memory saturation - the condition where processes must wait for pages from disk. |
| **VM / Host** | GitLab Server (VM 1) |
| **Alert Under Test** | None - metric validation only |
| **Date** | 10.04.2026 |
| **Tester** | Jonas Konzett |

### Preconditions (verify before starting)

- Swap is enabled: `swapon --show` (if no swap, saturation signals will be limited to pgmajfault)
- Baseline swap usage: `free -h`
- Grafana panels for swap and page fault metrics visible

### Procedure (exact commands)

```bash
# Record baseline
free -h && cat /proc/vmstat | grep -E 'pgmajfault|pswpin|pswpout' && date --iso-8601=seconds

# Stress memory past physical RAM to force swap
# Use ~110% of MemTotal to guarantee swap usage
# MemTotal: 7987 MiB
# 110% of MemTotal:  7987 × 1.10 = 8786 MiB
# Per worker (--vm 2):   8786 / 2 = 4393 → round to 4400M
stress-ng --vm 2 --vm-bytes 4400M --vm-keep --timeout 300s
# Watch Grafana:
# 1. node_vmstat_pswpin / pswpout rates - active swapping
# 2. node_vmstat_pgmajfault rate - pages fetched from disk
# 3. System responsiveness - SSH session may lag

# After stress ends, monitor swap drain time
```

### Key Metrics to Observe in Grafana

- `rate(node_vmstat_pswpin[1m])` - pages swapped in from disk (confirms RAM exhaustion)
- `rate(node_vmstat_pswpout[1m])` - pages swapped out to disk
- `rate(node_vmstat_pgmajfault[1m])` - major page faults requiring disk reads
- `node_memory_SwapFree_bytes` - decreasing indicates swap consumption

### Expected Outcome (written before test)

- `pswpin` and `pswpout` rates spike significantly during stress
- `pgmajfault` rate increases - processes waiting for pages from disk
- If swap enabled: SwapFree decreases, confirming active swap usage
- System becomes noticeably sluggish (SSH latency increases)
- No alert fires, as Saturation alerting would require environment-specific tuning.

``` bash
# to Test system responsiveness during swap saturation, run this in a separate terminal while stress-ng is running:
while true; do
  start=$(date +%s%N)
  echo "test" > /dev/null
  end=$(date +%s%N)
  echo "$(date +%H:%M:%S) latency: $(( (end - start) / 1000000 ))ms"
  sleep 2
done

# to monitor swap usage (for drain time) in real-time during the test, run this in another terminal:
while true; do
  echo "$(date +%H:%M:%S) Swap used: $(free -h | awk '/Swap/{print $3}')"
  sleep 5
done
```

### Observed Outcome 

- Swap enabled (yes/no): yes
- Baseline swap usage: 0 ops/s
- pswpin rate peak: 3.93k ops/s
- pswpout rate peak: 11.8k ops/s
- pgmajfault rate peak: 1.48k ops/s
- SwapFree low point: 1713 MB
- System responsiveness notes (SSH lag, command delay): 1ms baseline -> 31ms peak during stress
- Swap drain time after stress ended: Minimal passive drain.

| Field | Value |
|-------|-------|
| **Alert fired at** |  no alert defined |
| **Time-to-detection** | - |
| **Screenshot ref.** | - |

### Log Correlation

| Field | Value |
|-------|-------|
| **Logs relevant?** | No - swap activity is not logged by any component. |
| **Expected log signal** | - saturation is purely a metrics domain signal. |
| **Observed in Loki?** | - |

### Notes

 Key distinction: pgmajfault high + pswpin high = confirmed RAM exhaustion vs. pgmajfault high + pswpin zero = filesystem paging (different root cause, different fix).

 Swap dropped from 3.1 GiB peak to 2.8 GiB over ~8 min, 
  then plateaued. Thats because Linux does not proactively reclaim swap and
  evicted pages remain on disk until accessed.

### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | System responsiveness notes: Mild intermittent latency spikes (baseline 1ms → peaks of 26–31ms, ~30x increase). No sustained multi-second delays. System remained usable. VMWare likely handles swap I/O  efficiently.|

---

## P5: Memory - Errors (OOM Kill)

| Field | Value |
|-------|-------|
| **USE Dimension** | Saturation: OOM kill produces both a metric increment (`node_vmstat_oom_kill`) and a kernel log entry. Gregg's [Linux checklist](https://www.brendangregg.com/USEmethod/use-linux.html) lists the OOM killer under memory saturation: without swap, the kernel can only relieve the pressure by killing processes.|
| **VM / Host** | GitLab Server (VM 1) |
| **Alert Under Test** | HighMemoryUsage should already be firing (from P3). OOM kill is detected via `node_vmstat_oom_kill` counter, not a threshold alert. |
| **Date** | 10.04.2026 |
| **Tester** | Jonas Konzett |

### Preconditions (verify before starting)

- Promtail journal scrape configured (to capture OOM killer output from journald/dmesg)
- Check swap status: `swapon --show` - disable swap to force OOM: `sudo swapoff -a`
- Baseline: `cat /proc/vmstat | grep oom_kill`
- WARNING: OOM kill may terminate GitLab services. May need to restart them.

### Procedure (exact commands)

```bash
# Disable swap to force OOM kill (instead of indefinite swapping)
sudo swapoff -a && free -h

# Record baseline OOM counter
cat /proc/vmstat | grep oom_kill && date --iso-8601=seconds

# Consume all available memory - use >100% of MemTotal
stress-ng --vm 4 --vm-bytes 2500M --vm-keep --timeout 120s

# OOM killer should fire - stress-ng or a GitLab process will be killed

# Check which process was killed
sudo dmesg | grep -i 'oom\|killed process' | tail -10

# Check Loki for the same event
# Query: {job="systemd-journal"} |~ "(?i)oom|killed process"

# Re-enable swap and restart any killed services
sudo swapon -a
sudo gitlab-ctl restart  # if GitLab process was killed
```

### Key Metrics to Observe in Grafana

- `node_vmstat_oom_kill` - counter should increment by at least 1
- `node_memory_MemAvailable_bytes` - should hit near-zero before OOM fires
- Correlation: metric spike + log entry at the same timestamp

### Expected Outcome (written before test)

- OOM killer activates - dmesg shows `Out of memory: Kill process <n>`
- `node_vmstat_oom_kill` counter increments in Prometheus
- Same event visible in Loki via journald/syslog scrape, with process name and PID
- If a GitLab process is killed: specific service impact visible (e.g., 502 errors if Puma killed)
- Metric and log timestamps should correlate within scrape interval tolerance

### Observed Outcome 

- Swap disabled confirmed: yes (sudo swapoff -a before test)
- Stress started at: ~10:01:00
- First OOM kill fired at : 10:01:01.174 (PID 92175, stress-ng-vm)
- Last OOM kill at: 10:03:00.893 (PID 93432, stress-ng-vm, 
  triggered by gitlab-kas)
- OOM kills total: 414 (all stress-ng-vm workers, continuously 
  respawned by parent process over 120s)
- node_vmstat_oom_kill counter before: 0
- node_vmstat_oom_kill counter after: 414
- stress-ng exit status: passed: 4 (considers run successful despite OOM kills,
  because parent respawned workers continuously)
- Event visible in Loki (yes/no): yes /var/log/kern.log via Promtail system-logs job


| Field | Value |
|-------|-------|
| **Alert fired at** | - |
| **Time-to-detection** | - seconds |
| **Screenshot ref.** | - |

### Log Correlation

| Field | Value |
|-------|-------|
| **Logs relevant?** | yes - metrics+logs correlation scenario under /var/log/kern.log via Promtail system-logs job|
| **Loki query** | {job="system-logs", filename="/var/log/kern.log"} \|~ "(?i)oom-kill\|Out of memory\|invoked oom-killer" |
| **Total OOM-related log lines** | 882 |

### Blast Radius - OOM Invokers

The kernel logs the victim of every kill. The process whose allocation 
triggered the kill is logged at most 10 times in 5 s, so kern.log names it 
for 234 of the 414 kills. The numbers below are therefore lower bounds. 

| Component          | Invocations | Role                              |
|--------------------|-------------|-----------------------------------|
| stress-ng-vm       | 133         | Stress workers themselves         |
| Promtail           | 34          | Log shipper - monitoring at risk  |
| vmtoolsd           | 11          | VMware guest agent                |
| Alertmanager       | 9           | Alerting pipeline stalled         |
| gitlab-kas         | 8           | GitLab K8s Agent - CRASHED        |
| event_engine       | 8           | GitLab internal                   |
| gitlab-workhorse   | 4           | GitLab HTTP proxy                 |
| redis-server       | 3           | GitLab cache/queue                |
| prometheus         | 1           | Metrics collector                 |
| node_exporter      | 1           | Infrastructure metrics exporter   |
| postgres           | 1           | GitLab database                   |
| gitaly-wrapper     | 1           | Git storage service               |
| gitlab-exporter    | 1           | GitLab metrics                    |

### GitLab Service Impact

- gitlab-kas: DOWN - crash-looping via runit 
  ("down: gitlab-kas: 1s, normally up, want up")
- All other components survived but may have experienced allocation stalls
- It was not killed, but invoked oom-killer 8 times. Repeated allocation stalls caused it to crash internally 
- sudo gitlab-ctl restart gitlab-kas + sudo swapon -a

### Key Findings

1. Metric vs Log: node_vmstat_oom_kill counter shows ~414 kills. It
   tells us **what** happened. kern.log names the victim of every kill
   and, for 234 of them, the process that triggered it. It tells us 
   **who** was affected

2. Blast radius invisible to metrics: The counter alone cannot reveal 
   that Promtail (34×), Alertmanager (9×), Prometheus (1×), and 
   Node Exporter (1×) were all stalling.

3. dmesg vs Loki coverage: dmesg ring buffer only retained the last 
   ~3 OOM events. Loki captured all 414 kills with full context. 
   Centralized log aggregation is useful for post-incident analysis.

4. stress-ng respawn behavior created a sustained OOM storm.
   realistic simulation of a memory-leaking application that gets 
   restarted by a process manager (systemd, runit) and immediately 
   leaks again.

### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | I first tried the stress command with a single allocation of 8000M but that failed due to overcommit heristic. Split into 4 workers instead. |

---

# Disk Resource

## P6: Disk - Utilization (Space)

| Field | Value |
|-------|-------|
| **USE Dimension** | Utilization: Tests dual-threshold disk space alerting (Warning at 85%, Critical at 95%) and cross-layer log correlation when disk reaches 100% and GitLab cannot write. |
| **VM / Host** | GitLab Server (VM 1) |
| **Alert Under Test** | DiskAlmostFull - >85% (Warning), DiskCritical - >95% (Critical) |
| **Date** | 13.04.2026 |
| **Tester** | Jonas Konzett |

### Preconditions (verify before starting)

- Check baseline disk usage: `df -h /`
- Ensure enough free space to fill past both thresholds
- Calculate required fill sizes: note current % and target deltas
- Both alert rules confirmed in Normal state
- CLEANUP plan ready - always run `rm /tmp/diskfill*.img` after test

### Pre-test Finding:
The first test run failed because the original alert rule monitored only mountpoint="/", and we wrote to the /var volume. GitLab's default configuration uses /var for application data, so filling /var is more realistic. I updated the alert rules to monitor all relevant mountpoints to ensure the test can trigger alerts as intended.

``` 
CORRECTED (covers all real filesystems automatically)
100 - ((node_filesystem_avail_bytes{fstype=~"ext4|xfs", mountpoint!~"/boot.*"}
      / node_filesystem_size_bytes{fstype=~"ext4|xfs", mountpoint!~"/boot.*"}) * 100) > 85
```



### Procedure (exact commands)

```bash
# Record baseline
df -h / && df -h /var && date --iso-8601=seconds
# /     61% (11G used / 19G total, 7.0G avail)
# /var   7% (1.5G used / 23G total, 20G avail)

# Fill /var in steps using dd (not fallocate - see Pre-Test Finding)
dd if=/dev/zero of=/var/tmp/diskfill1.img bs=1M count=5120 status=progress   # +5G
dd if=/dev/zero of=/var/tmp/diskfill2.img bs=1M count=5120 status=progress   # +5G
dd if=/dev/zero of=/var/tmp/diskfill3.img bs=1M count=5120 status=progress   # +5G
dd if=/dev/zero of=/var/tmp/diskfill4.img bs=1M count=3096 status=progress   # +3G
dd if=/dev/zero of=/var/tmp/diskfill5.img bs=1M count=1024 status=progress   # +1G

# /var now at ~99% (259 MB remaining)
# DiskAlmostFull and DiskCritical alerts both firing at this point

# Fill remaining space
dd if=/dev/zero of=/var/tmp/diskfill_final.img bs=1M count=250 status=progress
# dd: error writing: No space left on device (dd itself hit the limit)
# df -h /var shows 0 avail, 100% used

cd /tmp && git clone http://gitlab-server/root/demo-app.git test-push
cd test-push
echo "disk test $(date)" >> README.md
git add . && git commit -m "disk fill test"
git push origin master
# Succeeded at 99% - 259 MB was sufficient for a small push

# After disk reached 100%:
echo "disk test 2 $(date)" >> README.md
git add . && git commit -m "disk fill test 2"
git push origin master
# FAILED:
# error: remote unpack failed: unable to create temporary object directory
# ! [remote rejected] master -> master (unpacker error)
# error: failed to push some refs to 'http://gitlab-server/root/demo-app.git'


# On GitLab Server
rm /var/tmp/diskfill*.img
df -h /var   # Confirmed recovery to 7% (1.5G used)
sudo gitlab-ctl status  # All services running
```

### Key Metrics to Observe in Grafana

- node_filesystem_avail_bytes{mountpoint="/var"} - dropped progressively with each dd step; visible as staircase pattern in time series panel
- 1 - (node_filesystem_avail_bytes / node_filesystem_size_bytes) - usage percentage crossing 85% and 95% thresholds

### Expected Outcome (written before test)

- DiskAlmostFull fires within 1 scrape interval + `for:` duration of crossing 85%
- DiskCritical fires within 1 scrape interval of crossing 95%
- Warning → Critical sequence demonstrates dual-threshold value (response window for operators)
- Both alerts resolve automatically after cleanup
- If pushed to 100%: GitLab write errors in `production_json.log` (`No space left on device`)

### Observed Outcome 

- Baseline disk usage: / at 61% (11G used / 19G total, 7.0G avail), /var at 7% (1.5G used / 23G total, 20G avail)
- DiskAlmostFull (85%) fired at: 10:58:44
- DiskCritical (95%) fired at: 11:01:44
- Both alerts resolved after cleanup
- GitLab write errors observed: no, see below
- At 100% git push fails: yes: remote unpack failed: unable to create temporary object directory

### Log Correlation

| Field | Value |
|-------|-------|
| **Logs relevant?** | Yes - but the expected log signals were not observed despite confirmed application failure. |
| **Expected log signal** | `production_json.log`: ENOSPC / `No space left on device` write errors from Rails, Gitaly, or PostgreSQL when disk reached 100%. |
| **Observed in Loki?** | No, the disk-related errors were not captured by Promtail. |

### Critical finding - the failed push is invisible in Rails logs:**
The `production_json.log` recorded the following git operations:
 
| Time (CEST) | Path | Status | Event |
|-------------|------|--------|-------|
| 11:02:32 | git-upload-pack | 200 | `git clone` succeeded |
| 11:05:45 | git-receive-pack | 200 | First push succeeded (disk at 99%) |
| *(after disk hit 100%)* | - | - | **No entries.** Failed pushes are absent from the log. |

The failed pushes that returned `remote unpack failed: unable to create temporary object directory` were not captured in any logs. This is because the used Promtail configuration only scraped **/*.log files in GitLab, not the **/current where the Gitaly logs are.
To close this gap, I added a new Promtail scrape job for Gitaly logs by creating a gitlab-svlogs job scraping /var/log/gitlab/*/current . 

But after inspecting the Gitaly local logs on the server, there were no disk-related errors. This suggests that disk-exhaustion can prevent logging of the failures it causes.

### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | Metrics detected while logs failed.|

---

## P7: Disk - Saturation (I/O)

| Field | Value |
|-------|-------|
| **USE Dimension** | Utilization + Saturation: Validates both disk I/O utilization (busy time) and saturation (weighted I/O time = queue depth). Distinguishes "disk is busy" from "requests are queuing." |
| **VM / Host** | GitLab Server (VM 1) |
| **Alert Under Test** | None - metric validation only |
| **Date** | 13.04.2026 |
| **Tester** | Jonas Konzett |

### Preconditions (verify before starting)

- stress-ng installed
- Grafana Node Exporter Full dashboard open on Disk I/O panels
- Note: no alert will fire - test validates metric visibility only

### Procedure (exact commands)

```bash
# Record baseline I/O metrics - screenshot before
date --iso-8601=seconds

# Stress disk I/O
stress-ng --iomix 4 --iomix-bytes 1G --timeout 120s

# Watch in Grafana:
# 1. rate(node_disk_io_time_seconds_total[5m]) - disk busy fraction (Utilization)
#    Value approaching 1.0 = disk fully utilized
# 2. rate(node_disk_io_time_weighted_seconds_total[5m]) - queue depth (Saturation)
#    Value > 1.0 = multiple requests waiting simultaneously
# 3. CPU iowait mode - I/O saturation visible at CPU level
# 4. Read/write throughput and IOPS panels

# Calculate average latency from panels:
# avg_read_latency = rate(read_time) / rate(reads_completed)
```

### Key Metrics to Observe in Grafana

- `rate(node_disk_io_time_seconds_total[5m])` - **UTILIZATION**: fraction of time disk was active (0.0–1.0)
- `rate(node_disk_io_time_weighted_seconds_total[5m])` - **SATURATION**: weighted queue depth (can exceed 1.0) (Average Queue Size panel)
- `node_cpu_seconds_total{mode="iowait"}` - I/O saturation reflected at CPU level
- Disk throughput


### Expected Outcome (written before test)

- `io_time` rate approaches 1.0 - disk is near-fully utilized
- `io_time_weighted` rate exceeds 1.0 - requests are queuing (saturation)
- CPU iowait spikes - demonstrates how disk saturation appears as CPU load
- The distinction between `io_time` (utilization) and `io_time_weighted` (saturation) is visible in the panels
- No alert fires - documented as conscious gap (I/O thresholds are environment-specific)

### Observed Outcome 

- io_time rate peak (utilization): 13:11:15 (Disk I/O peak: 50.6%)
- io_time_weighted rate peak (saturation): 13:11:00 (1.26)
- CPU iowait peak: 11.7 % of the CPU time
- Read throughput peak: 764 KB/s
- Write throughput peak: 33.3 MB/s

| Field | Value |
|-------|-------|
| **Alert fired at** | no alert defined |
| **Time-to-detection** | - |
| **Screenshot ref.** | NE-DISK-02-01 to 04 |

### Finding
The disk was active only 50.6% of the time (`io_time`), yet averaged 1.26
requests in flight (`io_time_weighted`). During its active periods, roughly
2.5 requests were being serviced or queued concurrently (1.26 / 0.506).
Monitoring `io_time` alone would report a half-idle disk and miss the queuing.
The disk alternated between idle periods and short bursts of multi-request contention, consistent with page-cache writeback batching. CPU iowait peaked at only 11.7%, so the contention barely surfaces at the CPU level.

### Log Correlation

| Field | Value |
|-------|-------|
| **Logs relevant?** | No - slow I/O is not logged by any component. Disk performance degradation is purely a metrics signal. |
| **Expected log signal** | N/A - disk I/O saturation is invisible without infrastructure metrics. |
| **Observed in Loki?** | - |


### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | |

---

## P7b: Disk - Saturation (Direct I/O, Follow-Up to P7)

| Field | Value |
|-------|-------|
| **USE Dimension** | Saturation: Follow-up to P7. The original test (P7) used `stress-ng --iomix` with buffered I/O, which was largely absorbed by the Linux page cache. The disk reached 50.6% utilization with a queue depth of 1.26. This re-test uses `fio` with `O_DIRECT` to bypass the page cache and produce sustained, measurable disk saturation. |
| **VM / Host** | GitLab Server (VM 1) |
| **Alert Under Test** | None - metric validation only |
| **Date** | 26.05.2026 |
| **Tester** | Jonas Konzett |

### Preconditions (verify before starting)

- `fio` installed: `sudo apt install fio -y`
- Grafana Node Exporter Full dashboard open on Disk I/O panels

### Motivation for Re-Test

P7 did not achieve sustained disk saturation. The Linux page cache absorbed most writes, returning them to the application immediately and flushing to disk asynchronously in batches.

This re-test uses `fio` with `--direct=1` (`O_DIRECT`), which bypasses the page cache entirely. Every I/O operation must physically traverse the block layer to the (virtual) disk, producing sustained and measurable saturation.

### Procedure (exact commands)

```bash
# Record baseline
date --iso-8601=seconds

# Saturate disk with random 4K mixed I/O, bypassing page cache
fio --name=disksat --filename=/tmp/fio_test \
    --rw=randrw --rwmixread=50 \
    --bs=4k --direct=1 \
    --ioengine=libaio --iodepth=32 \
    --numjobs=4 --size=512M \
    --runtime=120 --time_based \
    --group_reporting

# direct=1 bypasses page cache; every operation hits the block layer
# ioengine=libaio Linux asynchronous I/O; allows multiple in-flight requests per job without blocking
# iodepth=32 - up to 32 concurrent requests per job queued at the device
# numjobs=4 - four parallel workers (matches core count)
# bs=4k --rw=randrw --rwmixread=50 - small random mixed I/O, the worst-case workload for any storage device
# time_based --runtime=120 - sustains load for the full 120s regardless of data volume

# Clean up test file
rm -f /tmp/fio_test
```

### Key Metrics to Observe in Grafana

**Disk utilization and saturation:**

- `rate(node_disk_io_time_weighted_seconds_total[5m])` - Saturation: average queue depth 
**Latency (derived):**
- `rate(node_disk_read_time_seconds_total{device="sda"}[5m]) / rate(node_disk_reads_completed_total{device="sda"}[5m])` - **Read Latency**: average time per read operation (seconds)
- `rate(node_disk_write_time_seconds_total{device="sda"}[5m]) / rate(node_disk_writes_completed_total{device="sda"}[5m])` - **Write Latency**: average time per write operation (seconds)

**CPU impact:**
- `node_cpu_seconds_total{mode="iowait"}` - expected to remain near zero despite disk saturation (see Finding 1)
- `node_cpu_seconds_total{mode="system"}` - expected to spike as the kernel processes I/O (see Finding 2)

### Expected Outcome (written before test)

- `io_time_weighted` exceeds 1.0 - sustained queue depth confirms disk saturation
- CPU `iowait` remains low despite heavy disk saturation - `libaio` submits requests asynchronously, so the CPU never idle-waits for I/O
- CPU `system` spikes - the kernel spends significant time in the block layer processing I/O requests, completions, and interrupts

### Observed Outcome

- Stress window: ~15:38:00 – 15:40:15
- `io_time_weighted` peak (sda): **9.40** (at 15:38:45)
- `io_time_weighted` peak (dm-5): **10.80** (at 15:38:45)
- Total IOPS peak: ~16,020 (8,010 read + 8,010 write)
- CPU `system` peak: **83.5%** (at 15:39:15)
- CPU `iowait` peak: **0.489%** (at 15:38:15; decreased to 0.089% at sustained load)
- CPU `idle` at sustained load: **0.27–0.36%** (CPU fully consumed)
- Latency increase: ~2.5× - sub-linear relative to queue depth increase (~0 → 9.40)

### Core Finding

Under sustained direct I/O, disk queue depth reached 9.40 (sda) / 10.80 (dm-5) while CPU `iowait` remained below 0.15%. Disk saturation manifested almost entirely as CPU `system` time (83.5%), making it indistinguishable from a CPU bottleneck without per-resource saturation metrics.

**Finding 1: `iowait` is not a reliable disk saturation signal.** The heavier the disk saturation became, the less `iowait` reported: it peaked at 0.489% during ramp-up and fell to 0.089% at sustained load. `iowait` only counts when a CPU is idle with pending I/O, and with `libaio` the CPU is never idle (it spends its time in kernel mode processing I/O). An operator monitoring only `iowait` would see near-zero values and conclude the disk is not a factor.

**Finding 2: Disk saturation can pretend to be a CPU problem.** At 83.5% `system` time and 0.27% `idle`, the CPU panel shows a fully saturated system dominated by kernel activity. Without the queue depth metric, this is similar to a CPU bottleneck. Only `io_time_weighted` identifies the disk as the saturated resource,.

**Finding 3: Queue depth alone cannot determine whether saturation is harmful. Latency correlation is required.** The disk reported a queue depth of 9.40, meaning that on average 9.40 I/O requests were either being serviced or waiting at any given moment. Average Latency rose by 2.5× to sub-millisecond values (read latency: 0.22 ms (baseline) to only 0.55 ms (under load); write latency: 0.25 ms to 0.59 ms). 
 
The disk was not harmfully saturated. There were I/O requests queueing, but due to the low latency, it was not severe. A monitoring rule alerting at queue depth > x would need to also consider latency to avoid false positives.

### Assessment

| Field | Value |
|-------|-------|
| **Result** | x Pass ☐ Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | |

## P8: Disk - Errors (Log-Only Path)

| Field | Value |
|-------|-------|
| **USE Dimension** | Errors: Documents that disk hardware errors (bad sectors, filesystem corruption) are not exposed by Node Exporter metrics - they exist only in kernel logs via dmesg/syslog. This is a metrics gap that only logs can fill. |
| **VM / Host** | GitLab Server (VM 1) |
| **Alert Under Test** | None - documentation-only protocol |
| **Date** | 13.04.2026 |
| **Tester** | Jonas Konzett |

### Preconditions (verify before starting)

- Promtail system-logs job configured to scrape /var/log/*.log
- Note: disk hardware errors cannot be safely synthesized in a VM environment

### Procedure (exact commands)

```bash
#Verify current disk health
sudo dmesg | grep -iE 'error|fail|bad sector|I/O error' | tail -20
# Verify kern.log exists and is populated
ls -la /var/log/kern.log
# -rw-r----- 1 syslog adm 8863441 Apr 13 14:11 /var/log/kern.log
grep -c "pci\|bridge window" /var/log/kern.log
# 5473 entries - boot-time kernel messages confirm kern.log is active
```

### Key Metrics to Observe in Grafana

- **No Node Exporter metric exists for disk hardware errors**
- Verify that Promtail/Loki pipeline would capture dmesg entries if errors occurred

### Expected Outcome (written before test)

- No disk errors present (healthy VM environment)
- Promtail journal scrape job is configured and active
- Disk errors are a log-only detection path - strong evidence that metrics alone are insufficient

### Observed Outcome 

- dmesg errors present: No disk errors
- Promtail journal scrape active (yes/no): Yes, kern.log is being scraped
- Loki query functional for journal entries (yes/no): Yes, kernel messages from all 3 VMs are visible 

### Log Correlation

| Field | Value |
|-------|-------|
| **Logs relevant?** | yes |
| **Expected log signal** | dmesg/kern.log: I/O errors, bad sector warnings, filesystem corruption messages. Captured by Promtail system-logs job -> Loki |
| **Observed in Loki?** | - |

### Findings
- Loki query {job="system-logs", filename="/var/log/kern.log"} to see kernel messages from VMs.

kern.log → Promtail → Loki Pipeline Validated
The system-logs Promtail job scrapes /var/log/*.log, which matches kern.log. Real kernel messages are confirmed present in Loki. Disk hardware errors (I/O errors, bad sectors, filesystem corruption) would follow this same path: kernel → dmesg → kern.log → Promtail → Loki.

### Assessment

| Field | Value |
|-------|-------|
| **Result** | ☐ Pass x Partial ☐ Fail ☐ Not tested |
| **Notes / Gaps** | Could not simulate disk errors in VM environment |

---

# Key Findings by Protocol

| # | What was validated | Key finding | Detection surface |
|---|-------------------|-------------|-------------------|
| P0 | Pipeline reachability | Time-to-alert = 2m25s (10s scrape detection + 15s evaluation-tick alignment + 2m `for:`; evaluation_interval unset, 1m Prometheus default applies). | Metrics only |
| P1 | CPU utilization alert | Time-to-alert = 9m31s, not 5m. Rate window warmup adds ~4.5m to the nominal `for:` duration. | Metrics only |
| P2 | CPU saturation metrics | `node_procs_running` = 19 on 4 cores confirms queuing. `node_load5` = 7.47 ≈ 2× cores. No log signal exists for CPU saturation. | Metrics only |
| P3 | Memory utilization alert | MemAvailable dropped to 4.78%. MemFree (155 MB) was lower than MemAvailable - confirms MemFree is misleading. | Metrics only |
| P4 | Memory saturation metrics | `pswpin` + `pgmajfault` correlation confirmed RAM exhaustion pattern. Swap high-water mark persisted after stress ended (Linux doesn't proactively reclaim swap). | Metrics only |
| P5 | OOM kill correlation | **414 OOM kills. Metric counter says "what"; logs say "who."**  kern.log names the victim of every kill and the triggering process for 234 of them, among them Promtail (34×), Alertmanager (9×), Prometheus (1×). dmesg retained only ~3 events; Loki captured all 414. | Metrics + Logs |
| P6 | Disk space alerts + logging | **Logging dead zone at 100% disk.** Failed git push produced no log entry in any scraped log surface. Disk exhaustion prevents logging of failures it causes. Metrics detected; logs failed. | Metrics only (logs failed) |
| P7 | Disk I/O utilization vs. saturation | Queue depth 1.26 at only 50.6% disk utilization: `io_time_weighted` reveals queuing that `io_time` alone misses (~2.5 concurrent requests during active periods, driven by page-cache writeback bursts). | Metrics only |
| P8 | Disk error detection path | No Node Exporter metric exists for disk hardware errors. Pipeline validated: kern.log → Promtail → Loki would capture real errors. | Logs only |