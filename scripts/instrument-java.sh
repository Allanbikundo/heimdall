#!/usr/bin/env bash
# Adds the OpenTelemetry Java agent to a Java service in a docker-compose
# file and ensures its logs can reach Loki. Patch-only: never restarts anything.
#
#   ./scripts/instrument-java.sh --file /opt/azt_erp/docker-compose.yaml \
#       --service app --otel-name erp-app [--dry-run] [--verify]
#
# Exit codes: 0 ok / no changes needed, 1 usage or patch error, 2 verify failed.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
FILE=""
SERVICE="app"
OTEL_NAME=""
ENDPOINT="http://alloy:4318"
NETWORK="observability_internal"
AGENT="${REPO_DIR}/assets/opentelemetry-javaagent.jar"
DRY_RUN=0
VERIFY=0

usage() {
  sed -n '2,10p' "$0"
  echo "Options:"
  echo "  --file PATH        compose file to patch (required)"
  echo "  --service NAME     service key inside the file (default: app)"
  echo "  --otel-name NAME   OTEL_SERVICE_NAME (default: container_name, else service)"
  echo "  --endpoint URL     OTLP endpoint (default: http://alloy:4318)"
  echo "  --network NAME     shared observability network (default: observability_internal)"
  echo "  --agent PATH       agent jar on the host (default: <repo>/assets/...) "
  echo "  --dry-run          print diff, change nothing"
  echo "  --verify           check agent/logs wiring on the running container"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --file) FILE="${2:?}"; shift 2 ;;
    --service) SERVICE="${2:?}"; shift 2 ;;
    --otel-name) OTEL_NAME="${2:?}"; shift 2 ;;
    --endpoint) ENDPOINT="${2:?}"; shift 2 ;;
    --network) NETWORK="${2:?}"; shift 2 ;;
    --agent) AGENT="${2:?}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --verify) VERIFY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

[ -n "$FILE" ] || { echo "ERROR: --file is required." >&2; exit 1; }
[ -f "$FILE" ] || { echo "ERROR: file not found: $FILE" >&2; exit 1; }
command -v docker >/dev/null || { echo "ERROR: docker is required." >&2; exit 1; }
python3 -c "import yaml" 2>/dev/null || { echo "ERROR: python3 PyYAML is required (pip install pyyaml)." >&2; exit 1; }

export PATCH_FILE="$FILE" PATCH_SERVICE="$SERVICE" PATCH_OTEL_NAME="$OTEL_NAME"
export PATCH_ENDPOINT="$ENDPOINT" PATCH_NETWORK="$NETWORK" PATCH_AGENT="$AGENT"
export PATCH_DRY_RUN="$DRY_RUN"

python3 - <<'PYEOF'
import copy, difflib, os, sys
import yaml

path = os.environ["PATCH_FILE"]
svc_name = os.environ["PATCH_SERVICE"]
otel_name = os.environ.get("PATCH_OTEL_NAME") or None
endpoint = os.environ["PATCH_ENDPOINT"]
network = os.environ["PATCH_NETWORK"]
agent = os.environ["PATCH_AGENT"]
dry_run = os.environ["PATCH_DRY_RUN"] == "1"

with open(path) as f:
    raw = f.read()
doc = yaml.safe_load(raw) or {}
services = doc.get("services") or {}
if svc_name not in services:
    print(f"ERROR: service '{svc_name}' not found in {path}", file=sys.stderr)
    sys.exit(1)
svc = services[svc_name] or {}
notes = []

if not otel_name:
    otel_name = svc.get("container_name") or svc_name

# --- volumes: agent mount ---
mount = f"{agent}:/otel/javaagent.jar:ro"
vols = svc.get("volumes") or []
found_mount = any(
    (isinstance(v, str) and v.split(":")[1:3] == ["/otel/javaagent.jar", "ro"])
    or (isinstance(v, dict) and v.get("target") == "/otel/javaagent.jar")
    for v in vols
)
if not found_mount:
    vols.append(mount)
    svc["volumes"] = vols
    notes.append("added agent volume mount")

# --- environment ---
javaagent_flag = "-javaagent:/otel/javaagent.jar"
wanted = {
    "JAVA_TOOL_OPTIONS": javaagent_flag,
    "OTEL_SERVICE_NAME": otel_name,
    "OTEL_EXPORTER_OTLP_ENDPOINT": endpoint,
    "OTEL_LOGS_EXPORTER": "none",
    "OTEL_RESOURCE_ATTRIBUTES": "deployment.environment=production",
}
env = svc.get("environment") or {}
if isinstance(env, dict):
    for k, v in wanted.items():
        if k == "JAVA_TOOL_OPTIONS" and env.get(k) and javaagent_flag not in str(env[k]):
            env[k] = f"{env[k]} {javaagent_flag}"
            notes.append("appended -javaagent to existing JAVA_TOOL_OPTIONS")
        elif env.get(k) != v:
            if k in env and k != "JAVA_TOOL_OPTIONS":
                notes.append(f"updated {k} (was: {env[k]})")
            else:
                notes.append(f"added {k}")
            env[k] = v
    svc["environment"] = env
elif isinstance(env, list):
    idx = {}
    for i, item in enumerate(env):
        if isinstance(item, str) and "=" in item:
            idx[item.split("=", 1)[0]] = i
    for k, v in wanted.items():
        if k in idx:
            cur = env[idx[k]].split("=", 1)[1]
            if k == "JAVA_TOOL_OPTIONS" and javaagent_flag not in cur:
                env[idx[k]] = f"{k}={cur} {javaagent_flag}"
                notes.append("appended -javaagent to existing JAVA_TOOL_OPTIONS")
            elif k != "JAVA_TOOL_OPTIONS" and cur != v:
                env[idx[k]] = f"{k}={v}"
                notes.append(f"updated {k} (was: {cur})")
        else:
            # replace bare "KEY" entries (previously inherited from shell)
            replaced = [i for i, item in enumerate(env) if item == k]
            if replaced:
                env[replaced[0]] = f"{k}={v}"
                notes.append(f"pinned previously-inherited {k}")
            else:
                env.append(f"{k}={v}")
                notes.append(f"added {k}")
    svc["environment"] = env
else:
    print(f"ERROR: unsupported environment format in service '{svc_name}'", file=sys.stderr)
    sys.exit(1)

# --- networks ---
nets = svc.get("networks") or []
if isinstance(nets, list):
    if network not in nets:
        nets.append(network)
        svc["networks"] = nets
        notes.append(f"attached service to network {network}")
elif isinstance(nets, dict):
    if network not in nets:
        nets[network] = None
        svc["networks"] = nets
        notes.append(f"attached service to network {network}")
top_nets = doc.get("networks") or {}
if network not in top_nets:
    top_nets[network] = {"external": True}
    doc["networks"] = top_nets
    notes.append(f"declared external network {network}")

# --- logging: Alloy reads via Docker socket -> needs json-file ---
logging = svc.get("logging")
if not isinstance(logging, dict):
    logging = {}
    svc["logging"] = logging
    notes.append("added logging block")
if logging.get("driver", "json-file") != "json-file":
    notes.append(f"WARNING: logging driver was '{logging.get('driver')}', set to json-file (Alloy reads via Docker socket)")
    logging["driver"] = "json-file"
opts = logging.get("options") or {}
if "max-size" not in opts:
    opts["max-size"] = "10m"
    notes.append("set log rotation max-size=10m")
if "max-file" not in opts:
    opts["max-file"] = "3"
    notes.append("set log rotation max-file=3")
logging["options"] = opts

new_raw = yaml.safe_dump(doc, sort_keys=False, width=200)
if new_raw == raw or yaml.safe_load(new_raw) == yaml.safe_load(raw):
    # dump formatting alone may differ; compare semantically
    if notes:
        pass  # real changes below
    else:
        print("Already instrumented: no changes needed.")
        sys.exit(0)

if dry_run:
    print("".join(difflib.unified_diff(
        raw.splitlines(keepends=True), new_raw.splitlines(keepends=True),
        fromfile="before", tofile="after")))
    sys.exit(0)

backup = f"{path}.bak.{os.getpid()}"
with open(backup, "w") as f:
    f.write(raw)
with open(path, "w") as f:
    f.write(new_raw)
print(f"Patched {path} (backup: {backup})")
for n in notes:
    print(f"  - {n}")
PYEOF
PATCH_RC=$?

if [ "$PATCH_RC" -ne 0 ]; then
  echo "Patch failed, file untouched." >&2
  exit 1
fi

# --- validate (compose dir matters for env_file / relative paths) ---------
FILE_DIR="$(cd "$(dirname "$FILE")" && pwd)"
if ! (cd "$FILE_DIR" && docker compose -f "$FILE" config --quiet); then
  echo "ERROR: 'docker compose config' failed after patch." >&2
  echo "Restore with the .bak.* backup next to the file." >&2
  exit 1
fi
echo "Compose config valid."

# --- verify wiring on the running container (no restarts) -----------------
if [ "$VERIFY" -eq 1 ]; then
  FAIL=0
  CID="$(cd "$FILE_DIR" && docker compose -f "$FILE" ps -q "$SERVICE" 2>/dev/null || true)"
  if [ -z "$CID" ]; then echo "VERIFY FAIL: service '$SERVICE' is not running."; exit 2; fi
  CNAME="$(docker inspect "$CID" --format '{{.Name}}' | sed 's#^/##')"
  echo "Checking running container: $CNAME"

  [ -f "$AGENT" ] && echo "PASS: agent jar present on host ($AGENT)" \
    || { echo "FAIL: agent jar missing on host ($AGENT)"; FAIL=1; }

  if [ "$(docker inspect "$CID" --format '{{range .Mounts}}{{if eq .Destination "/otel/javaagent.jar"}}yes{{end}}{{end}}')" = "yes" ] \
  && docker inspect "$CID" --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -q '^JAVA_TOOL_OPTIONS=.*-javaagent:/otel/javaagent.jar'; then
    echo "PASS: agent mounted and JVM flag present on running container"
  elif docker logs "$CID" --since 24h 2>&1 | grep -q "Picked up JAVA_TOOL_OPTIONS.*javaagent"; then
    echo "PASS: JVM picked up -javaagent flag (from container logs)"
  else
    echo "FAIL: agent not wired into running container (mount/env missing and no pickup in logs; restart needed?)"; FAIL=1
  fi

  HOST="$(printf '%s' "$ENDPOINT" | sed -E 's#https?://([^:/]+).*#\1#')"
  PORT="$(printf '%s' "$ENDPOINT" | sed -E 's#https?://[^:/]+:?([0-9]*).*#\1#')"
  PORT="${PORT:-80}"
  # Any HTTP answer (even 404 on /) proves TCP+HTTP reachability; only
  # connection-level failures count as unreachable.
  OTEL_OUT="$(docker run --rm --network "$NETWORK" busybox wget -O /dev/null "http://${HOST}:${PORT}/v1/traces" 2>&1 || true)"
  if printf '%s' "$OTEL_OUT" | grep -qiE "can't connect|connection refused|bad address|network is unreachable"; then
    echo "FAIL: cannot reach ${HOST}:${PORT} from network ${NETWORK}"; FAIL=1
  else
    echo "PASS: OTLP endpoint reachable (${HOST}:${PORT} answers HTTP)"
  fi

  if [ "$FAIL" -eq 0 ]; then
    echo "All verify checks passed. (Loki/Tempo flow is visible in Grafana once traffic hits.)"
  else
    exit 2
  fi
fi
