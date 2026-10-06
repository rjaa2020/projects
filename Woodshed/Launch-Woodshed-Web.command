#!/bin/bash

set -u

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR" || exit 1

# Finder does not load the shell profile, so include standard package-manager
# locations while preserving the environment PATH when launched from a shell.
if [[ -n "${CONDA_PREFIX:-}" ]]; then
  PATH="${CONDA_PREFIX}/bin:${PATH}"
fi
PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:${PATH}"
export PATH

API_PORT=8010
WEB_PORT=3010
API_URL="http://127.0.0.1:${API_PORT}"
HEALTH_URL="${API_URL}/health"
PYTHON=""
CHANGELOG_FILE="${ROOT_DIR}/CHANGELOG.md"
VERSION_STATE_FILE="${ROOT_DIR}/.woodshed_last_launched_version"
API_LOG="${ROOT_DIR}/.woodshed_api.log"
WEB_LOG="${ROOT_DIR}/.woodshed_web.log"
CURRENT_VERSION=""
LAST_LAUNCHED_VERSION=""

fail() {
  echo "Error: $1"
  read -r -p "Press Return to close..." _
  exit 1
}

cleanup_children() {
  for pid in "${API_PID:-}" "${WEB_PID:-}"; do
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done
}

trap cleanup_children INT TERM

is_version_newer() {
  awk -F. -v current="$1" -v previous="$2" '
    function valid(v) { return v ~ /^[0-9]+(\.[0-9]+){2}$/ }
    BEGIN {
      if (!valid(current) || !valid(previous)) exit 2
      split(current, c); split(previous, p)
      for (i = 1; i <= 3; i++) {
        if ((c[i] + 0) > (p[i] + 0)) exit 0
        if ((c[i] + 0) < (p[i] + 0)) exit 1
      }
      exit 1
    }'
}

resolve_version() {
  [[ -f "$ROOT_DIR/pyproject.toml" ]] || fail "Missing pyproject.toml."
  CURRENT_VERSION="$(
    awk '
      /^\[project\]/ { in_project = 1; next }
      /^\[/ { in_project = 0 }
      in_project && $0 ~ /^[[:space:]]*version[[:space:]]*=/ {
        sub(/^[^=]*=[[:space:]]*"/, "")
        sub(/".*$/, "")
        print
        exit
      }
    ' "$ROOT_DIR/pyproject.toml"
  )"
  [[ "$CURRENT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    fail "Could not determine a semantic project version from pyproject.toml."
}

check_release_gate() {
  grep -Eq "^## \\[${CURRENT_VERSION//./\\.}\\]" "$CHANGELOG_FILE" ||
    fail "CHANGELOG.md does not contain a release heading for version ${CURRENT_VERSION}."

  [[ -f "$VERSION_STATE_FILE" ]] || return 0
  LAST_LAUNCHED_VERSION="$(<"$VERSION_STATE_FILE")"
  [[ -z "$LAST_LAUNCHED_VERSION" ]] && return 0
  is_version_newer "$CURRENT_VERSION" "$LAST_LAUNCHED_VERSION"
  case $? in
    0) ;;
    1)
      echo "No new released version is available."
      echo "Current project version: ${CURRENT_VERSION}"
      echo "Last launched release: ${LAST_LAUNCHED_VERSION}"
      echo "Bump the version in pyproject.toml and CHANGELOG.md, or rerun with --force."
      exit 0
      ;;
    *) fail "Could not compare release versions. Use semantic x.y.z values." ;;
  esac
}

find_bootstrap_python() {
  PYTHON="$(command -v python || command -v python3 || true)"
  [[ -n "$PYTHON" ]] ||
    fail "No active Python environment was found. Activate your Conda or virtualenv environment, then run this launcher from that shell."
  "$PYTHON" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' >/dev/null 2>&1 ||
    fail "The active Python environment uses Python older than 3.10. Activate an environment with Python 3.10+ and rerun this launcher."
}

ensure_python_dependencies() {
  if "$PYTHON" -c 'import woodshed, fastapi, uvicorn, yt_dlp' >/dev/null 2>&1; then
    echo "Python dependencies found."
    return
  fi

  fail "Python dependencies are missing. Manually install them in the active environment with: ${PYTHON} -m pip install -e '.[web]'"
}

ensure_command() {
  local command_name="$1"
  if command -v "$command_name" >/dev/null 2>&1; then
    return
  fi
  fail "${command_name} is required but was not found on PATH. Install it manually, then verify with: command -v ${command_name}"
}

ensure_web_dependencies() {
  local source="${ROOT_DIR}/web/package-lock.json"
  [[ -f "$source" ]] || source="${ROOT_DIR}/web/package.json"
  [[ -f "$source" ]] || fail "Missing web dependency manifest."

  if [[ -d "${ROOT_DIR}/web/node_modules" ]]; then
    echo "Web dependencies found."
    return
  fi

  fail "Web dependencies are missing. Manually run: npm run web:install"
}

stop_existing_processes() {
  local pattern pid
  for pattern in \
    'uvicorn woodshed\.api:app|python([0-9.]*) -m woodshed\.api' \
    'node .*Woodshed/web/server\.js|npm .*run web'; do
    while read -r pid; do
      [[ "$pid" =~ ^[0-9]+$ ]] && [[ "$pid" != "$$" ]] && kill "$pid" 2>/dev/null || true
    done < <(pgrep -f "$pattern" || true)
  done

  for port in "$API_PORT" "$WEB_PORT"; do
    while read -r pid; do
      [[ "$pid" =~ ^[0-9]+$ ]] && [[ "$pid" != "$$" ]] && kill "$pid" 2>/dev/null || true
    done < <(lsof -ti "TCP:${port}" -sTCP:LISTEN 2>/dev/null || true)
  done
}

wait_for_api() {
  echo "Started Woodshed API. Waiting for health check at ${HEALTH_URL}..."
  for _ in $(seq 1 24); do
    if curl --fail --silent --show-error --max-time 2 "$HEALTH_URL" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

FORCE_LAUNCH=0
[[ "${1:-}" == "--force" || "${1:-}" == "/force" ]] && FORCE_LAUNCH=1

if [[ "$FORCE_LAUNCH" == "1" ]]; then
  echo "--force detected: bypassing version/changelog gate checks."
  resolve_version
else
  resolve_version
  check_release_gate
fi

find_bootstrap_python
ensure_python_dependencies
ensure_command node
ensure_command npm
ensure_command ffmpeg
stop_existing_processes
ensure_web_dependencies

echo "Starting Woodshed API; logs: ${API_LOG}"
"$PYTHON" -m uvicorn woodshed.api:app --host 127.0.0.1 --port "$API_PORT" >"$API_LOG" 2>&1 &
API_PID=$!

wait_for_api || fail "Woodshed API did not become healthy. Check ${API_LOG}."

echo "Starting Woodshed Web on ${WEB_PORT}; logs: ${WEB_LOG}"
WOODSHED_API_URL="$API_URL" PORT="$WEB_PORT" npm run web >"$WEB_LOG" 2>&1 &
WEB_PID=$!

if [[ -n "$CURRENT_VERSION" ]]; then
  printf '%s\n' "$CURRENT_VERSION" > "$VERSION_STATE_FILE" ||
    echo "Warning: could not persist launched version marker."
fi

sleep 3
open "http://127.0.0.1:${WEB_PORT}"
echo "Launch complete. You can close this Terminal window; the Woodshed processes will continue running."
