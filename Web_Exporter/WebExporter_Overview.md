# GitLab Web Exporter Metrics
This document provides a theoretical overview of the Web Exporter, combined with an explaination of the most important metrics for each signal.

The GitLab Web Exporter is a dedicated Prometheus metrics server that exposes the Rails/Puma application metrics on port 8083 (`/metrics`). By default it listens on `127.0.0.1`. The prototype sets it to `0.0.0.0`, so that the monitoring host can scrape it. The dedicated server exists so that scrape traffic does not compete with user traffic on the main Puma web server. But both the dedicated server and the Rails /-/metrics endpoint serve the same data. GitLab recommends the dedicated server for medium to large installations. The prototype uses it to keep the scrapes away from the user requests, as a production instance would.

In the Node Exporter overview we concluded that a natural methodology for host resources Monitoring is Brendan Gregg's USE Method (Utilization, Saturation, Errors). USE fits infrastructure resources but maps poorly onto a request-driven application, because there is no single "utilization of Rails" metric, and user requests queue across multiple stages (TCP socket, Workhorse, Rails) that a single utilization percentage cannot express.

For the application layer this document uses **Google's Four Golden Signals** (Beyer et al., Site Reliability Engineering, Chapter 6): **Latency, Traffic, Errors, Saturation**. The four signals are specifically designed for request-driven services and map cleanly onto the metrics the Web Exporter emits.

---

## Latency

Latency is the time it takes to service a request. Google SRE recommends distinguishing latency of successful requests from latency of failed ones, because a fast 500 response and a slow 200 response are very different signals. GitLab's exposed histogram does not fully support this split.

### Primary metrics

| Metric | Type | Labels | Monitoring Relevance |
|--------|------|--------|----------------------|
| `http_request_duration_seconds` | Histogram | `method` | **Primary latency metric.** HTTP response time from Rack middleware for responses with status 200 to 499 |
| `gitlab_transaction_duration_seconds` | Histogram | `controller`, `action`, `endpoint_id` | Per-endpoint latency. Used to isolate slow routes |
| `gitlab_rails_queue_duration_seconds` | Histogram | - |Measures latency between GitLab Workhorse forwarding a request to Rails. Formally a latency metric, behaviourally a saturation indicator |
| `gitlab_sql_duration_seconds` | Histogram | - | Execution time of each SQL query. When latency spikes, this tells us whether the database is the cause |
| `gitlab_view_rendering_duration_seconds` | Histogram | `controller`, `action`, `view`, `endpoint_id` | Time spent rendering views|
| `gitlab_external_http_duration_seconds` | Histogram | - | Duration in seconds spent on each HTTP call to external systems. "Was Rails slow, or was rails waiting on something else?" |

### Comments

For scaling and alerting we should measure **p50, p90, p99** rather than averages. Averages hide tail latency; p99 is what users actually see by "GitLab is slow today."

### Notes

`http_request_duration_seconds` and `gitlab_transaction_duration_seconds` record only responses with a status from 200 to 499. The latency of 5xx responses is missing, and 4xx responses are included. The SRE book recommends tracking the latency of errors instead of filtering them out, which is not possible with these two metrics. W4 shows the effect: slow 404s raised the p99, while the 5xx responses were not in it.

---

## Traffic

Traffic is the demand placed on the system. How much work is it being asked to do? For a web service this is HTTP requests per second. 

Traffic is the primary input to scaling decisions: if traffic rises but latency and error rate remain healthy, the system is absorbing the load. If traffic rises and latency or error rate rise, the system may be at capacity and scaling may be needed.

### Primary metrics

| Metric | Type | Labels | Monitoring Relevance |
|--------|------|--------|----------------------|
| `http_requests_total` (**primary**) | Counter | `method`, `status` | **Primary traffic metric.** Total Rack requests served |
### Comments

The `status` label on `http_requests_total` is what distinguishes **total RPS** from **successful RPS**. The gap between them, visualized on the same panel, is the error rate expressed as an absolute count rather than a ratio. This is more intuitive when reading a dashboard under pressure.

Status-class breakdown convention:
- **2xx, 3xx** - successful (3xx redirects are valid, served responses)
- **4xx** - client errors (Bad request, unauthorized, not found) - not a server failure
- **5xx** - server errors (Internal server errors, Bad Gateway) - scaling could fix some


### How to decide to scale based on traffic

RPS alone cannot decide whether to scale. The three-way combination that can:

| Observation | Interpretation | Action |
|-------------|---------------|--------|
| Total RPS ↑, successful RPS tracks it, `puma_pool_capacity` healthy, p99 flat | Absorbing load cleanly | Nothing |
| Total RPS ↑, successful RPS diverges, `puma_pool_capacity` → 0, p99 ↑ | At capacity envelope | Scale up (workers/threads or replicas) |
| Total RPS flat, successful RPS drops, 5xx rises | Dependency failure, not capacity | Debug upstream, scaling does not help |
| Total RPS ↑, error rate and `puma_pool_capacity` healthy, latency climbs linearly | Approaching knee of curve | Capacity planning trigger - scale before breach |

### Leading vs lagging indicators 
- puma_pool_capacity → 0 and gitlab_rails_queue_duration_seconds rising are leading indicators (show before user impact). 
- `http_requests_total{status=~"5.."}` rising is a lagging indicator (users already saw errors). 
- Scaling decisions should be anchored on leading indicators; alerts on lagging ones are incident alerts, not capacity alerts.

Scaling horizontally (more replicas) doesn't help if the binding constraint is gitlab_database_connection_pool_waiting > 0; the pool is per-Rails-process, but PostgreSQL max_connections is the real ceiling. More Rails workers means more connection demand on Postgres, not more capacity.

---

## Errors

Errors are the rate of failed requests.
### Primary metrics

| Metric | Type | Labels | Monitoring Relevance |
|--------|------|--------|----------------------|
| `http_requests_total{status=~"5.."}` (**primary**) | Counter subset | `method`, `status` | **HTTP 5xx** - User facing metric. Server failed to serve request |
| `http_requests_total{status=~"4.."}` | Counter subset | `method`, `status` | **HTTP 4xx** - client sent a request the server rejected. Include separately |
| `rack_uncaught_errors_total` | Counter | - | Rack-level errors - exceptions that escaped the entire application. Every increment is a bug |
| `gitlab_transaction_event_rails_exception_total` | Counter | - | Rails exceptions that were raised and caught. Different from Rack-level: these may or may not have produced a 5xx |
| `gitlab_sli_rails_request_error_total` | Counter | `endpoint_id`, `feature_category`, `request_urgency`, `error` | GitLab's own SLI-shaped error counter. Labels align with `gitlab_sli_rails_request_apdex_total/_success_total` for clean ratio queries |

### Comments

**4xx vs 5xx is the most important distinction here.** 4xx is the server correctly refusing to process a bad request (401 unauthorized, 404 not found, 429 rate-limited). 5xx is the server failing to process a request it should have been able to handle. An alert on combined 4xx+5xx error rate fires on bots probing nonexistent URLs, creating false alarms and wasting on-call capacity.

The three exception layers tell different stories:
- **`http_requests_total{status=~"5.."}`** - what the user saw. Includes controlled 5xx responses (for example 503 in maintenance mode) as well as crashes. Rate limiting returns 429 and is not in here.
- **`gitlab_transaction_event_rails_exception_total`** - Rails raised an exception internally. May have been rescued and turned into a controlled error response, may have bubbled up.
- **`rack_uncaught_errors_total`** - exception escaped all application error handling. Always a bug.

Many Rails exceptions with few Rack uncaught errors means error handling is working; uncaught errors equal to Rails exceptions means error handling is broken.


## Saturation

Saturation is how "full" the service is. How much headroom remains before requests start being delayed or rejected. On a Puma-based Rails application the primary saturation dimension is the thread pool, with DB connection pool as a secondary dimension.

### Puma thread pool metrics

| Metric | Type  | Monitoring Relevance |
|--------|------|----------------------|
| `puma_workers` | Gauge | Number of configured worker processes |
| `puma_running_workers` | Gauge | Workers actually running.|
| `puma_running` | Gauge | Number of running threads |
| `puma_idle_threads` | Gauge | Threads waiting for work. When 0, new requests queue until a thread is free (or new one spawned) |
| `puma_pool_capacity` | Gauge | **Free thread capacity per worker.** Drops to 0 when saturated. **Primary saturation signal** |
| `puma_max_threads` | Gauge | Maximum number of worker threads. Reference value for capacity calculations |
| `puma_queued_connections` | Gauge | Number of connections waiting in the queue. |
| `puma_stale_workers`| Gauge| Number of old workers - if stale > 0 for more than a few seconds, a restart is stuck| 

Worker count is calculated as:
```
max(2, min(number of cores, (memory - 1.5 GB) / 1 GB per worker))
```

### Database connection pool

| Metric | Type | Monitoring Relevance |
|--------|------|----------------------|
| `gitlab_database_connection_pool_size` | Gauge | Total connection pool capacity |
| `gitlab_database_connection_pool_busy` | Gauge | Connections in use where the owner is still alive |
| `gitlab_database_connection_pool_waiting` (**primary**) | Gauge | Threads currently waiting on this queue. > 0, Rails threads are blocked on the DB regardless of what Puma metrics say | 

DB pool saturation can precede Puma saturation even though GitLab auto-sizes the client-side pool to `threads + headroom`. The typical cause is not pool sizing but long running queries. A request keeps its connection from the first query until the request is finished. Otherwise PostgreSQL max_connections being the ceiling. When gitlab_database_connection_pool_waiting > 0, DB access is the key constraint.

### Memory Watchdog

| Metric | Type | Monitoring Relevance |
|--------|------|----------------------|
| `gitlab_memwd_violations_total` | Counter | Number of times a Ruby process exceeded a memory threshold |
| `gitlab_memwd_violations_handled_total` | Counter | Number of times a violation triggered a worker restart |

An increment in `gitlab_memwd_violations_handled_total` indicates the Memory Watchdog handler terminated the worker due to memory use. During the restart interval, effective capacity is reduced.



## System / Pipeline Metrics

These do not fit any single Golden Signal but are essential for validating that the pipeline's health.

| Metric | Description | Monitoring Relevance | Use Case |
|--------|-------------|----------------------|----------|
| `up{job="gitlab-web-exporter"}` | Prometheus can scrape the Web Exporter (1=yes, 0=no) | Most fundamental check | Critical alert - `GitLabWebExporterDown` |
| `gitlab_rails_boot_time_seconds` | Time elapsed for Rails primary process to finish startup | Detects restarts; long boot times flag initialization issues | Incident correlation |
| `scrape_duration_seconds{job="gitlab-web-exporter"}` | Time Prometheus took to scrape | Rising scrape duration indicates the Rails process is slow even to respond to `/metrics` - pre-symptom of overload | Pre-saturation warning |
| `scrape_samples_scraped{job="gitlab-web-exporter"}` | Number of samples returned | Sudden drop indicates a metric family was dropped or the exporter is degraded | Detect silent exporter failures |

---

## Out of scope: ecosystem context

The Web Exporter is one of several GitLab Prometheus endpoints. The rest are mentioned here for completeness, but are excluded from the test series.

| Exporter | Port | Endpoint | What it covers |
|----------|------|----------|----------------|
| Workhorse | 9229 | `/metrics` | HTTP proxy, Git-over-HTTP, file uploads |
| Sidekiq | 8082 | `/metrics` | Background job queue state and execution |
| gitlab-exporter | 9168 | `/database`, `/sidekiq`, `/metrics` | DB/Redis-backed metrics (CI queues, pull mirrors, Sidekiq queue depth from Redis) |
| Gitaly | 9236 | `/metrics` | Git storage RPCs |
| PostgreSQL exporter | 9187 | `/metrics` | Database-layer metrics |
| Redis exporter | 9121 | `/metrics` | Redis cache/queue metrics |
| Registry | 5001 | `/metrics` | Container registry metrics |
| NGINX | 8060 | `/metrics` | Reverse-proxy metrics |

Several metrics in this document, specifically DB pool and SQL duration, are emitted by the Web Exporter but describe DB interactions. The prototype uses them as DB-saturation proxies rather than deploying `postgres_exporter` separately. This is a scope decision of the project.

### Sources
https://docs.gitlab.com/administration/monitoring/prometheus/gitlab_metrics/ 
https://docs.gitlab.com/administration/monitoring/prometheus/web_exporter/ 
https://docs.gitlab.com/administration/monitoring/prometheus/
https://docs.gitlab.com/administration/operations/puma/ 
https://docs.gitlab.com/install/requirements/
https://docs.gitlab.com/development/database/client_side_connection_pool/