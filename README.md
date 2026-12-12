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
- `docs/querying-logs.md` — how logs flow and how to pull them (LogQL + API)

## Fresh server setup

```bash
git clone <repo> observability && cd observability
./setup.sh [--domain grafana.mycompany.com]
```

The script checks for docker/compose, creates `.env` with a **random 20-char
admin password** (or keeps your existing one on re-runs), downloads the OTel
Java agent into `assets/`, creates the `traefik-public` network if missing,
and runs `docker compose up -d`. It prints the login URL and user at the end
(the password lives only in `.env`).

- `./setup.sh --reset-password` rotates the Grafana admin password
  (then `docker compose up -d grafana` to apply).
- `./setup.sh --domain <host>` sets/updates `GRAFANA_DOMAIN` in `.env`.

## Moving to a different server — checklist

1. Clone + run `./setup.sh --domain <grafana-host-for-this-server>`.
2. Traefik on the new box must provide: the `traefik-public` network, a
   `websecure` entrypoint, and a cert resolver named `myresolver`
   (edit the labels in `docker-compose.yml` if names differ).
3. Point DNS for the Grafana hostname at the new server.
4. Open/alert on what matters there: retention is 2 days everywhere
   (raise it in `loki/config.yaml`, `tempo/tempo.yaml`, and the Prometheus
   `--storage.tsdb.retention.time` flag if the new box isn't a test box).
5. Spring Boot apps on the new box need the same agent mount + `OTEL_*` env
   (see `/opt/azt_erp/docker-compose.yaml` here as reference), pointed at
   `http://alloy:4318` on the shared `observability_internal` network.
   Use `scripts/instrument-java.sh --file <compose> --service <svc> --otel-name <name>`
   (`--dry-run` first) to apply this automatically — patch-only, with backup,
   validation, and `--verify` runtime checks.

## Notes

- `.env` and `assets/` are git-ignored on purpose (secrets + 26 MB binary).
- The `erp-app` / `azt-auth` compose files in `/opt/azt_erp` and `/opt/azt_auth`
  mount the agent jar and point OTLP at `http://alloy:4318` — that's app wiring,
  not part of this repo.
- Alert notifications currently go nowhere (Grafana UI only). Add a contact
  point in `grafana/provisioning/alerting/` when a channel is chosen.
