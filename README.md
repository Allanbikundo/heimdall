# Observability stack (test server)

Loki + Alloy + Tempo + Prometheus + Grafana. 2-day retention everywhere.
Public UI: https://grafana.ambience.co.ke (admin user in `.env`).

## Layout

- `docker-compose.yml` — all services
- `loki/` — log storage config (48h retention)
- `alloy/` — collector: Docker logs, systemd journal, OTLP gateway (:4317/:4318)
- `tempo/` — trace storage config (48h retention)
- `prometheus/` — metrics scrape config (2d retention, remote-write receiver on)
- `grafana/provisioning/` — datasources, dashboards, alert rules (all file-provisioned)
- `grafana/dashboards/` — Logs overview, Host performance, HTTP overview

## Fresh clone setup

```bash
cp .env.example .env
# edit .env — set a strong GRAFANA_ADMIN_PASSWORD

# OTel Java agent (mounted into the Spring Boot apps, NOT committed)
mkdir -p assets
curl -sL -o assets/opentelemetry-javaagent.jar \
  https://github.com/open-telemetry/opentelemetry-java-instrumentation/releases/download/v2.34.0/opentelemetry-javaagent.jar

docker compose up -d
```

## Notes

- `.env` and `assets/` are git-ignored on purpose (secrets + 26 MB binary).
- The `erp-app` / `azt-auth` compose files in `/opt/azt_erp` and `/opt/azt_auth`
  mount the agent jar and point OTLP at `http://alloy:4318` — that's app wiring,
  not part of this repo.
- Alert notifications currently go nowhere (Grafana UI only). Add a contact
  point in `grafana/provisioning/alerting/` when a channel is chosen.
