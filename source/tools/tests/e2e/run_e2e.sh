#!/usr/bin/env bash
set -euo pipefail

E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$E2E_DIR/../../../.." && pwd)"
BUILD_DIR="$E2E_DIR/.build"
HARNESS_BIN="$BUILD_DIR/e2e_harness"

TIER="all"
SKIP_BUILD=0
STRICT=0
WITH_TCC=0
REPORT_PATH=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]
  --tier 1|2|3|4|all   Select test tier(s) to execute (default: all)
  --skip-build         Skip running source/tools/build.sh alpha before tests
  --strict             Fail on pending M1-M4 skips instead of recording SKIP
  --with-tcc           Enable optional TCC-dependent checks
  --report <path>      Write machine-readable JSON report to <path>
  -h, --help           Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tier)
      TIER="${2:-}"
      shift 2
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --strict)
      STRICT=1
      shift
      ;;
    --with-tcc)
      WITH_TCC=1
      shift
      ;;
    --report)
      REPORT_PATH="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$TIER" in
  1|2|3|4|all) ;;
  *)
    echo "Invalid --tier value '$TIER' (must be 1|2|3|4|all)" >&2
    exit 2
    ;;
esac

PID_FILE="$(mktemp "${TMPDIR:-/tmp}/focusin_e2e_pids.XXXXXX")"
export FOCUSIN_E2E_PID_FILE="$PID_FILE"
HARNESS_PID=""

cleanup() {
  # Safety cleanup for any stray FocusIn E2E temporary DMG mounts or tracked test child processes
  if [[ -n "${HARNESS_PID:-}" ]] && kill -0 "$HARNESS_PID" >/dev/null 2>&1; then
    kill -TERM "$HARNESS_PID" >/dev/null 2>&1 || true
    sleep 0.1
    kill -KILL "$HARNESS_PID" >/dev/null 2>&1 || true
  fi
  if [[ -f "$PID_FILE" ]]; then
    while IFS= read -r cpid; do
      [[ -n "$cpid" ]] || continue
      if kill -0 "$cpid" >/dev/null 2>&1; then
        kill -TERM "$cpid" >/dev/null 2>&1 || true
      fi
    done < "$PID_FILE"
    sleep 0.1
    while IFS= read -r cpid; do
      [[ -n "$cpid" ]] || continue
      if kill -0 "$cpid" >/dev/null 2>&1; then
        kill -KILL "$cpid" >/dev/null 2>&1 || true
      fi
    done < "$PID_FILE"
    rm -f "$PID_FILE" >/dev/null 2>&1 || true
  fi
  for mnt in /private/tmp/focusin_e2e_* /tmp/focusin_e2e_* "${TMPDIR:-/tmp}"/focusin_e2e_*; do
    if [[ -d "$mnt" ]]; then
      hdiutil detach -force "$mnt" >/dev/null 2>&1 || true
      rm -rf "$mnt" >/dev/null 2>&1 || true
    fi
  done
  # Scoped fallback only for E2E StudentAppAlpha instances (never broad "E2E-")
  pkill -TERM -f "StudentAppAlpha.*--student-name E2E-" >/dev/null 2>&1 || true
  sleep 0.1
  pkill -KILL -f "StudentAppAlpha.*--student-name E2E-" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

if [[ "$SKIP_BUILD" -eq 0 ]]; then
  echo "==> Building FOCUSIN_ALPHA via source/tools/build.sh alpha..."
  bash "$ROOT/source/tools/build.sh" alpha
else
  echo "==> Skipping build.sh alpha (--skip-build)"
fi

echo "==> Compiling opaque-box E2E Swift harness..."
mkdir -p "$BUILD_DIR"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
swiftc -sdk "$SDK_PATH" -O -target arm64-apple-macos14.0 -D FOCUSIN_ALPHA \
  "$E2E_DIR/lib/WireProtocol.swift" \
  "$E2E_DIR/lib/AVTestEngine.swift" \
  "$E2E_DIR/tests/Tier1Tests.swift" \
  "$E2E_DIR/tests/Tier2Tests.swift" \
  "$E2E_DIR/tests/Tier3Tests.swift" \
  "$E2E_DIR/tests/Tier4Tests.swift" \
  "$E2E_DIR/main.swift" \
  -o "$HARNESS_BIN"

CMD_ARGS=(--tier "$TIER" --repo-root "$ROOT")
if [[ "$STRICT" -eq 1 ]]; then
  CMD_ARGS+=(--strict)
fi
if [[ "$SKIP_BUILD" -eq 1 ]]; then
  CMD_ARGS+=(--skip-build)
fi
if [[ "$WITH_TCC" -eq 1 ]]; then
  CMD_ARGS+=(--with-tcc)
fi
if [[ -n "$REPORT_PATH" ]]; then
  CMD_ARGS+=(--report "$REPORT_PATH")
fi

echo "==> Executing E2E harness (tier=$TIER, strict=$STRICT)..."
"$HARNESS_BIN" "${CMD_ARGS[@]}" &
HARNESS_PID=$!
wait "$HARNESS_PID"
EXIT_CODE=$?
HARNESS_PID=""
exit "$EXIT_CODE"
