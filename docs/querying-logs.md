# Logs: how everything ties together and how to pull them

## The path a log line travels

```
app stdout/stderr
  -> Docker json-file log (/var/lib/docker/containers/…/*.log, 10 MB x 3 rotation)
  -> Alloy (loki.source.docker via /var/run/docker.sock, + loki.source.journal for the host)
  -> Loki (2-day retention)
  -> Grafana Explore / dashboards / HTTP API
```

Spring Boot apps additionally ship traces + metrics over OTLP to the same
Alloy (`http://alloy:4318`), which forwards traces to Tempo and metrics to
Prometheus. Logs stay on the Docker path (no duplicate shipping).

## Labels on every line

| Label | Example | Source |
|---|---|---|
| `cluster` | `ambience` | static (Alloy) |
| `container` | `erp-app-prod` | Docker name |
| `compose_project` / `compose_service` | `azt_erp` / `app` | compose labels |
| `image` | `ghcr.io/allanbikundo/ezt_erp:latest` | Docker image |
| `stream` | `stdout` / `stderr` | Docker |
| `job` | `systemd-journal` | host journal only |
| `unit` / `host` | `docker.service` | host journal only |

## Grafana Explore (easiest)

`https://<grafana-host>/explore` → datasource **Loki**.

Copy-paste starters (Loki query box, then Run):

```logql
# everything from one service
{container="erp-app-prod"}

# errors across all containers
{cluster="ambience"} |~ "(?i)\\b(error|exception|failed|panic|traceback|fatal)\\b"

# one compose project, stderr only
{compose_project="azt_erp", stream="stderr"}

# host journal (sshd, dockerd, kernel)
{job="systemd-journal"}

# filter inside JSON-ish Spring lines, last hour
{container="azt-auth-prod"} |= "WARN" != "MailHealthIndicator"

# count errors per minute per container (metric query -> turn on "Range")
sum by (container) (count_over_time({cluster="ambience"} |~ "(?i)error" [$__interval]))
```

Tips: pick the time range first (default `now-1h` hides idle services);
use `|= "text"` to include, `!= "text"` to exclude, `|~ "regex"` for patterns,
`| json | level="error"` when lines are JSON.

Time-shifting: the query box accepts `[$__interval]` so panels adapt to the
visible range automatically.

## Pulling logs from the CLI / API

Loki's port 3100 is **not** published to the host (internal network only).
Run the query from a throwaway container on that network:

```bash
cd /opt/observability
# label values (what can I filter on?)
docker run --rm --network observability_internal busybox wget -q -O- \
  'http://loki:3100/loki/api/v1/label/container/values'

# last 20 lines from a service (range query: last hour, nanosecond times)
END=$(date +%s)000000000; START=$(( $(date +%s) - 3600 ))000000000
docker run --rm --network observability_internal busybox wget -q -O- \
  "http://loki:3100/loki/api/v1/query_range?query=%7Bcontainer%3D%22erp-app-prod%22%7D&start=${START}&end=${END}&limit=20"

# range query to a file (bump start/end back as far as you need, max 2 days)
docker run --rm --network observability_internal busybox wget -q -O- \
  "http://loki:3100/loki/api/v1/query_range?query=%7Bcompose_project%3D%22azt_erp%22%7D&start=${START}&end=${END}&limit=500" > logs.json
```

(Note: this Loki only serves **log lines via `query_range`** — instant
`/query` accepts metric queries like `count_over_time(...)` but rejects
stream selectors with *"log queries are not supported as an instant query
type"*. Always use `query_range` with `start`/`end` for raw lines.)

(URLs are URL-encoded LogQL: `%7B` = `{`, `%22` = `"`, times are nanoseconds
since epoch.)

## Tying logs to traces and metrics

- **Metrics -> logs:** the `HTTP overview` dashboard and `job="<service>"`
  label are the same identity in both systems (`service.name` arrives in
  Prometheus as `job`). See a spike in Grafana → copy the time range into
  Explore with `{container="<name>"}`.
- **Traces -> logs:** the Tempo datasource has `tracesToLogs` configured, but
  it only resolves once `trace_id` lands in Loki labels (pending Alloy
  parsing change). Until then, correlate manually: a span's start time +
  `{container="<name>"}` in Explore gets you to the same lines.
- **Alerts -> logs:** every alert summary names the service (`{{ $labels.job }}`
  / `{{ $labels.name }}`); paste it into Explore as above.

## Retention and volume

2-day retention (`loki/config.yaml` → `retention_period: 48h`). Rejected
"timestamp too old" messages in the Alloy log are normal: Alloy works through
old Docker backlog on startup and Loki drops anything older than 48h. If the
box gets noisy, drop spam before it reaches Loki with a `loki.process` +
`stage.drop` in `alloy/config.alloy` (e.g. health-check lines).
