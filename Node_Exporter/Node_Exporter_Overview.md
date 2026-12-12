# Node Exporter Metrics
This document provides a theoretical overview of the Node Exporter, combined with an explaination of the most important metrics for each resource.

The Node Exporter provides a large number of metrics about the underlying host system. It exposes these metrics in a format that Prometheus can scrape and we can use them for monitoring and alerting. In this section we will describe the most relevant ones for monitoring the health of VMs (eg. the GitLab VM) and identifying potential bottlenecks.

A good starting point for troubleshooting a system would be the USE method (Utilization, Saturation, Errors) for the underlying host. With the metrics provided by Node Exporter we can get a good picture of the health of the VM and identify potential bottlenecks.
See [Brendan Gregg's USE Method](https://www.brendangregg.com/usemethod.html) for more details.

For every resource we apply the USE framework:
- **Utilization**: How busy is the resource?
- **Saturation**: The degree to which the resource has extra work that it cannot service, queued or deferred.
- **Errors**: Are there any errors related to the resource?

## CPU Metrics
### Utilization

`node_cpu_seconds_total` is a counter metric that tracks the total number of seconds the CPU has spent in various states (user, system, idle, etc.). To calculate the percentage of time spent in each state, use `avg by (mode) (rate(node_cpu_seconds_total[5m])) * 100`.

**CPU modes to track:**

| Mode | What It Means | Monitoring Context |
|------|---------------|----------------|
| `user` | Time spent executing user processes | For Example: Puma, Sidekiq, Gitaly doing actual work |
| `system` | Time spent executing kernel processes. | High values -> a lot of context switching, potential bottleneck, (Disk I/O, network I/O) |
| `iowait` | Time spent waiting for I/O operations to complete | High iowait looks like CPU saturation but the root cause could be disk. Low iowait does not rule the disk out (see P7b in the test protocol). |
| `steal` | Time the hypervisor took away from this VM | If steal appears, the performance problem is not inside the VM, but host. |
| `idle` | CPU doing nothing | High values -> underutilized CPU, low values -> CPU is busy |



### Saturation
| Metric | Description | Monitoring Relevance |
|--------|-------------|------------------|
| `node_load1` | 1-minute load average | Quick saturation signal |
| `node_load5` | 5-minute load average | Smoothed trend, good for alerting |
| `node_load15` | 15-minute load average | Long-term trend |
| `node_procs_running` | Processes currently running or runnable | Direct measure of CPU demand |
| `node_procs_blocked` | Processes blocked on I/O | Indicates disk saturation visible at CPU level |

Note: Linux load averages include processes in uninterruptible sleep (TASK_UNINTERRUPTIBLE), which typically means disk I/O. A high load average on Linux does not necessarily indicate CPU saturation, but it may reflect disk pressure. Gregg leaves load averages out of the CPU metrics in his [USE Linux checklist](https://www.brendangregg.com/USEmethod/use-linux.html) for this reason. His article on [Linux load averages](https://www.brendangregg.com/blog/2017-08-08/linux-load-averages.html) explains the background (Gregg, 2017). **node_procs_running is a purer CPU-only saturation signal**. Nevertheless, load averages remain a practical first-order check when interpreted alongside I/O metrics.
 
Compare load averages to CPU core count. A 4-core VM with `node_load5 = 4` is fully occupied. `node_load5 = 8` on 4 cores means processes are queuing and the system is saturated even if CPU percentage hasn't hit 100%.

Another metric for Saturation is `node_context_switches_total`. A high number of context switches can indicate CPU contention or inefficient scheduling, which may lead to performance degradation.

For Example: too many Puma workers and Sidekiq threads competing for too few cores leads to high context switching and reduced performance.

### Errors

CPU errors are not really tracked by the Node Exporter, but could be seen in the logs.

## Memory
### Utilization
| Metric | Description | Monitoring Relevance |
|--------|-------------|------------------|
| `node_memory_MemTotal_bytes` | Total physical RAM | Reference value |
| `node_memory_MemAvailable_bytes` | **Correct metric for available memory** | What's actually available for new processes, including reclaimable cache |
| `node_memory_MemFree_bytes` | Free memory (misleading as primary indicator) | **Do not use as primary metric.** Linux uses free memory for caching. low MemFree is normal and expected |
| `node_memory_Buffers_bytes` | Kernel buffer cache | Part of memory used for disk I/O optimization |
| `node_memory_Cached_bytes` | Page cache | Reclaimable memory used for filesystem cache |
 
**Example:** A GitLab server with 16 GB RAM showing 200 MB "free" can be perfectly healthy because 10 GB is filesystem cache that Linux will reclaim instantly under pressure. Alerting on `MemFree` causes false alarms. Alerting on `MemAvailable` catches real problems. 

### Saturation
| Metric | Description | Monitoring Relevance |
|--------|-------------|------------------|
| `node_vmstat_pgmajfault` | Major page faults (counter) | **Primary saturation** indicator. Process had to wait for a page from disk |
| `node_vmstat_pswpin` | Pages swapped in (counter) | Active swap read rate - real problem indicator |
| `node_vmstat_pswpout` | Pages swapped out (counter) | Active swap write rate |
| `node_vmstat_oom_kill` | OOM killer invocations (counter) | **Critical.** Linux killed a process due to memory exhaustion |

---
- `pgmajfault` high, swap metrics zero -> the saturation source is filesystem/mmap paging. A different problem with a different fix

- `pgmajfault` high, `pswpin` high -> confirmed RAM exhaustion, processes are getting their own memory handed back from disk

Example scenario for memory pressure:

1.System is under memory pressure
  -  Linux needs RAM for something else
  -  It takes pages belonging to Process A
  -  Writes them to swap on disk  (pswpout++)
  -  Process A doesn't notice; its virtual address space looks intact

2.Later, Process A tries to access those pages
  -  Page is not in RAM anymore
  -  Major fault fires  (pgmajfault++)
  -  OS reads the page back from swap into RAM  (pswpin++)
  -  Process A resumes

**OOM killer:** The OOM killer is Linux's last resort when memory is completely exhausted. For example: On a GitLab server, it might kill a Puma worker (web UI becomes unresponsive), a Sidekiq process (background jobs stop), or PostgreSQL (everything breaks). Any increase in this counter is a critical event. Gregg's checklist lists the OOM killer under saturation, not under errors. The prototype has no alert rule for this counter yet.

### Errors

Memory errors are physical failures and failed allocations. Node Exporter exports ECC error counters (`node_edac_correctable_errors_total`, `node_edac_uncorrectable_errors_total`) if the hardware reports them. This was not tested in the prototype.

## Disk
Disk monitoring is divided into 2 categories: space and I/O throughput. 
### Capacity (Space)

| Metric | Description | Monitoring Relevance |
|--------|-------------|------------------|
| `node_filesystem_avail_bytes` | Available space per filesystem | **Primary capacity metric** |
| `node_filesystem_size_bytes` | Total size per filesystem | Reference value |
| `node_filesystem_files` | Total inodes per filesystem | Reference for inode capacity |
| `node_filesystem_files_free` | Free inodes per filesystem | "disk full" while still having space available |
 
Filter out virtual filesystems in queries - exclude fstype values like tmpfs, proc, sysfs, devtmpfs. Only monitor real data filesystems.

**Inode exhaustion** is a real failure mode that naive disk monitoring misses. Git repositories produce large numbers of small files. We can have 50% disk space free and still get "No space left on device" errors because all inodes are consumed. This was not tested in the prototype.
 
### Performance (I/O)
 
| Metric | Description | Monitoring Relevance |
|--------|-------------|------------------|
| `node_disk_read_bytes_total` | Bytes read (counter) | Read throughput |
| `node_disk_written_bytes_total` | Bytes written (counter) | Write throughput |
| `node_disk_reads_completed_total` | Read operations completed (counter) | Read IOPS |
| `node_disk_writes_completed_total` | Write operations completed (counter) | Write IOPS |
| `node_disk_io_time_seconds_total` | **Time spent doing I/O (counter)** | Answers Question: Is the disk the bottleneck? / Is the disk busy?(**Utilization**)|
| `node_disk_io_time_weighted_seconds_total` | Total time spent doing I/O weighted by the number of concurrent operations (counter) | How many requests were waiting simultaneously? (Not just busy) (**Saturation**)|
| `node_disk_read_time_seconds_total` | Total time spent on reads (counter) | Used to calculate average read latency |
| `node_disk_write_time_seconds_total` | Total time spent on writes (counter) | Used to calculate average write latency |

**Disk busy time:** `rate(node_disk_io_time_seconds_total[5m])` provides the fraction of time the disk was active (utilization). A value approaching 1.0 means the disk is busy all the time. It does not tell us if requests have to wait, because SSDs and RAID arrays process several requests at once. For that we need `rate(node_disk_io_time_weighted_seconds_total[5m])`, the average number of requests in progress or waiting (saturation).
 
For GitLab: Gitaly and PostgreSQL both access the same physical disk, so when one saturates the disk, the other slows down too.


avg read latency = rate(node_disk_read_time_seconds_total[5m]) / rate(node_disk_reads_completed_total[5m])

### Errors 
The default Node Exporter collectors do not expose disk hardware error counters. Disk errors (bad sectors, filesystem corruption, I/O failures) are reported by the Linux kernel through dmesg and appear in system logs (/var/log/syslog). These are collected by Promtail and stored in Loki. That's why we need both metrics and logs for comprehensive monitoring.

## Network
### Utilization
| Metric | Description | Monitoring Relevance |
|--------|-------------|------------------|
| `node_network_receive_bytes_total` | Bytes received (counter) | Inbound bandwidth |
| `node_network_transmit_bytes_total` | Bytes transmitted (counter) | Outbound bandwidth |
 
On the GitLab server: high receive = developers pushing code or uploading artifacts. High transmit = clones, pulls, artifact downloads.

Trend bandwidth to determine if network link is becoming a bottleneck
### Errors and Saturation
| Metric | Description | Monitoring Relevance |
|--------|-------------|------------------|
| `node_network_receive_errs_total` | Receive errors (counter) | Should be zero in healthy environment |
| `node_network_transmit_errs_total` | Transmit errors (counter) | Should be zero |
| `node_network_receive_drop_total` | Dropped incoming packets (counter) | Network stack overwhelmed or buffer too small |
| `node_network_transmit_drop_total` | Dropped outgoing packets (counter) | Network stack overwhelmed or buffer too small |
 
**TCP-level metrics:**
 
| Metric | Description | Monitoring Relevance |
|--------|-------------|------------------|
| `node_netstat_Tcp_CurrEstab` | Current established TCP connections | Sudden spikes -> flood of API clients, aggressive runner polling, or connection leak |
| `node_sockstat_TCP_tw` | TCP connections in TIME_WAIT | High count -> many short-lived connections being rapidly opened/closed; can exhaust ephemeral ports |
| `node_netstat_Tcp_RetransSegs` | Retransmitted TCP segments (counter) | Network quality indicator; retransmissions add latency to Git operations and API calls |

`node_netstat_Tcp_RetransSegs` rate is high but bandwidth is low, the problem is probably network quality (packet loss, bad link), not capacity. 
If bandwidth is high and retransmissions are high, we might be hitting the link's capacity and causing congestion

## System Level Metrics
These don't fit into one resource category but are essential for operational monitoring.
 
| Metric | Description | Monitoring Relevance | Use Case |
|--------|-------------|-------------------|----------|
| `up` | Prometheus can reach this target (1=yes, 0=no) | **Most fundamental metric.** If `up == 0`, the node is unreachable or the exporter crashed | Critical alert |
| `node_boot_time_seconds` | Unix timestamp of last boot | Detects unexpected reboots; essential for incident timelines ("the server rebooted at 3am - was that planned?") | Troubleshooting: Correlate with incidents |
| `node_time_seconds` | Current system clock | Clock drift between VMs breaks log-metric correlation. If the GitLab VM is 30s ahead of the monitoring VM, timestamps won't align in Grafana | Troubleshooting: Verify clocks are synced |
| `node_filefd_allocated` | Allocated file descriptors | Gitaly can consume many FDs. If limit is reached, new connections and file operations fail with "too many open files" | Alert; Example: when > 80% of `node_filefd_maximum` |
| `node_filefd_maximum` | System file descriptor limit | Reference value for FD alerting | - |


---

## Sources

- Gregg, B. (2013). *The USE Method.* https://www.brendangregg.com/usemethod.html

- https://www.brendangregg.com/USEmethod/use-linux.html

- https://www.brendangregg.com/blog/2017-08-08/linux-load-averages.html

- https://github.com/prometheus/node_exporter

- https://prometheus.io/docs/guides/node-exporter/

- https://www.man7.org/linux/man-pages/man5/proc_meminfo.5.html

- https://www.robustperception.io/mapping-iostat-to-the-node-exporters-node_disk_-metrics/

- https://brian-candler.medium.com/interpreting-prometheus-metrics-for-linux-disk-i-o-utilization-4db53dfedcfc