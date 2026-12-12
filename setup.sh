#!/usr/bin/env bash
# Bootstrap the observability stack on a fresh server.
# Idempotent: safe to re-run. Never overwrites an existing .env
# unless --reset-password is passed.
set -euo pipefail
cd "$(dirname "$0")"

OTEL_AGENT_VERSION="${OTEL_AGENT_VERSION:-v2.34.0}"
DOMAIN=""
RESET_PASSWORD=0

usage() {
  echo "Usage: $0 [--domain HOST] [--reset-password]"
  echo "  --domain HOST      public hostname for Grafana (default: prompt, or keep existing)"
  echo "  --reset-password   generate a new random Grafana admin password"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --domain) DOMAIN="${2:?missing value}"; shift 2 ;;
    --reset-password) RESET_PASSWORD=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1"; usage; exit 1 ;;
  esac
done

need() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: $1 is required but not installed." >&2; exit 1; }; }
need docker
docker compose version >/dev/null 2>&1 || { echo "ERROR: docker compose plugin is required." >&2; exit 1; }
need openssl
need curl

# --- .env ---------------------------------------------------------------
if [ ! -f .env ]; then
  echo "Creating .env ..."
  cp .env.example .env
  chmod 600 .env
  # Random 20-char admin password (alphanumeric only, safe for compose/YAML)
  PW="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-20)"
  sed -i "s/^GRAFANA_ADMIN_PASSWORD=.*/GRAFANA_ADMIN_PASSWORD=${PW}/" .env
  if [ -z "$DOMAIN" ]; then
    if [ -t 0 ]; then
      read -rp "Grafana public hostname [grafana.example.com]: " DOMAIN || true
    fi
    DOMAIN="${DOMAIN:-grafana.example.com}"
  fi
  # Escape & and / for sed replacement
  ESCAPED_DOMAIN="$(printf '%s' "$DOMAIN" | sed 's/[\/&]/\\&/g')"
  sed -i "s/^GRAFANA_DOMAIN=.*/GRAFANA_DOMAIN=${ESCAPED_DOMAIN}/" .env
else
  echo ".env exists, leaving it alone."
  if [ "$RESET_PASSWORD" -eq 1 ]; then
    PW="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-20)"
    sed -i "s/^GRAFANA_ADMIN_PASSWORD=.*/GRAFANA_ADMIN_PASSWORD=${PW}/" .env
    echo "Admin password rotated."
  fi
  if [ -n "$DOMAIN" ]; then
    ESCAPED_DOMAIN="$(printf '%s' "$DOMAIN" | sed 's/[\/&]/\\&/g')"
    if grep -q '^GRAFANA_DOMAIN=' .env; then
      sed -i "s/^GRAFANA_DOMAIN=.*/GRAFANA_DOMAIN=${ESCAPED_DOMAIN}/" .env
    else
      echo "GRAFANA_DOMAIN=${DOMAIN}" >> .env
    fi
    echo "Domain set to ${DOMAIN}."
  fi
fi

# --- OTel Java agent (mounted into Spring Boot apps, not committed) ----
if [ ! -f assets/opentelemetry-javaagent.jar ]; then
  echo "Downloading OpenTelemetry Java agent ${OTEL_AGENT_VERSION} ..."
  mkdir -p assets
  curl -sSL --max-time 300 -o assets/opentelemetry-javaagent.jar \
    "https://github.com/open-telemetry/opentelemetry-java-instrumentation/releases/download/${OTEL_AGENT_VERSION}/opentelemetry-javaagent.jar"
else
  echo "OTel agent jar already present."
fi

# --- external network (Traefik lives on it) -----------------------------
if ! docker network inspect traefik-public >/dev/null 2>&1; then
  echo "Creating external network traefik-public ..."
  docker network create traefik-public
else
  echo "Network traefik-public exists."
fi

# --- deploy --------------------------------------------------------------
echo "Starting stack ..."
docker compose up -d

DOMAIN_OUT="$(grep '^GRAFANA_DOMAIN=' .env 2>/dev/null | cut -d= -f2- || true)"
DOMAIN_OUT="${DOMAIN_OUT:-grafana.ambience.co.ke}"
echo
echo "Grafana: https://${DOMAIN_OUT}/login"
echo "User:    $(grep '^GRAFANA_ADMIN_USER=' .env | cut -d= -f2)"
echo "Password: <see GRAFANA_ADMIN_PASSWORD in .env>"
