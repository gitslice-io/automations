#!/usr/bin/env bash
# First-party reusable automation: //gitslice/automations/codeintel-scip-swift
#
# Generates and uploads a compiler-grade Swift (SwiftPM / Xcode) SCIP code
# intelligence index via `scip-swift` (IndexStoreDB + SwiftSyntax) with zero
# user-configured tokens via the per-run Gitslice bridge.
#
# Supports CodeIntel v3 early-cutoff fast-path skipping via GET
# $GITSLICE_BRIDGE_URL/codeintel: skips re-indexing when a base scip-swift index
# exists and either no Swift/Xcode/SwiftPM files changed or all changed .swift
# files are body-only edits (api_unchanged_paths) with no Package.swift,
# Package.resolved, project.pbxproj, *.xcconfig, *.xcscheme, or Info.plist edits.
#
# Compatible with both macOS /bin/bash 3.2 and Linux bash 5.x.
set -euo pipefail

SLICE="${INPUT_SLICE:-}"
WORKDIR="${INPUT_WORKDIR:-.}"
PATH_PREFIX="${INPUT_PATH_PREFIX:-}"
BUILD_TOOL="${INPUT_BUILD_TOOL:-auto}"
SCHEME="${INPUT_SCHEME:-}"
DESTINATION="${INPUT_DESTINATION:-}"
CONFIGURATION="${INPUT_CONFIGURATION:-debug}"
CACHE_DIR_INPUT="${INPUT_CACHE_DIR:-.scip-swift-cache}"
SETUP_CMD="${INPUT_SETUP_COMMAND:-}"
SCIP_SWIFT_ARGS="${INPUT_SCIP_SWIFT_ARGS:-}"
SCIP_SWIFT_VERSION="${INPUT_INDEXER_VERSION:-0.3.0}"
INDEXER_NAME="${CODEINTEL_INDEXER_NAME:-scip-swift}"
SERVER_ADDR="${INPUT_SERVER_ADDR:-api.gitslice.io:443}"
GS_BIN_INPUT="${INPUT_GS_BIN:-}"
SCIP_SWIFT_RELEASES_BASE="${CODEINTEL_SCIP_SWIFT_RELEASES_BASE:-https://github.com/jarvis-intelligence/scip-swift/releases}"
SCIP_SWIFT_API_LATEST="${CODEINTEL_SCIP_SWIFT_API_LATEST:-https://api.github.com/repos/jarvis-intelligence/scip-swift/releases/latest}"

FORCE_FULL=0
case "${INPUT_FULL_INDEX:-${CODEINTEL_FULL_INDEX:-0}}" in
  1|true|TRUE|yes|YES) FORCE_FULL=1 ;;
esac

INDEX_ONLY=0
case "${INPUT_INDEX_ONLY:-${CODEINTEL_INDEX_ONLY:-0}}" in
  1|true|TRUE|yes|YES) INDEX_ONLY=1 ;;
esac

if [ -n "$SLICE" ] && [[ ! "$SLICE" =~ ^[A-Za-z0-9_-]+[/:][A-Za-z0-9_-]+$ ]]; then
  echo "invalid slice reference: $SLICE (expected account/slice)" >&2
  exit 2
fi
if [[ "$WORKDIR" = /* || "$WORKDIR" == *".."* ]]; then
  echo "workdir must be a relative path inside the checked-out folder (got: $WORKDIR)" >&2
  exit 2
fi
if [ ! -d "$WORKDIR" ]; then
  echo "workdir does not exist in checkout: $WORKDIR" >&2
  exit 2
fi
if [[ "$PATH_PREFIX" == *".."* ]]; then
  echo "path_prefix must not contain .. (got: $PATH_PREFIX)" >&2
  exit 2
fi
case "$BUILD_TOOL" in
  auto|swiftpm|xcodebuild) ;;
  *)
    echo "invalid build_tool: $BUILD_TOOL (expected auto, swiftpm, or xcodebuild)" >&2
    exit 2
    ;;
esac
case "$CONFIGURATION" in
  debug|release) ;;
  *)
    echo "invalid configuration: $CONFIGURATION (expected debug or release)" >&2
    exit 2
    ;;
esac
if [[ ! "$SCIP_SWIFT_VERSION" =~ ^[vV]?[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$ ]]; then
  echo "invalid indexer_version: $SCIP_SWIFT_VERSION" >&2
  exit 2
fi
if [ -n "$CACHE_DIR_INPUT" ] && [ "$CACHE_DIR_INPUT" != "none" ] && [[ "$CACHE_DIR_INPUT" == *".."* ]]; then
  echo "cache_dir must not contain .. (got: $CACHE_DIR_INPUT)" >&2
  exit 2
fi

CLEAN_VERSION="${SCIP_SWIFT_VERSION#v}"
CLEAN_VERSION="${CLEAN_VERSION#V}"

BRIDGE_URL="${GITSLICE_BRIDGE_URL:-}"
BRIDGE_URL="${BRIDGE_URL%/}"
HAS_GS_AUTO=0
if command -v gs-auto >/dev/null 2>&1; then
  HAS_GS_AUTO=1
fi
FALLBACK_TOKEN="${GS_CODEINTEL_TOKEN:-${GS_TOKEN:-}}"
DRY_RUN="${CODEINTEL_DRY_RUN:-0}"

if [ "$DRY_RUN" != "1" ] && [ -z "$BRIDGE_URL" ] && [ "$HAS_GS_AUTO" -eq 0 ] && [ -z "$FALLBACK_TOKEN" ]; then
  echo "not inside a Gitslice automation run and GS_CODEINTEL_TOKEN is not set; skipping SCIP upload"
  exit 0
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "python3 is required for codeintel-scip-swift planning and bridge helpers" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/codeintel-scip-swift.XXXXXX")"
WORK_ABS="$(cd "$WORKDIR" && pwd)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

cd "$WORK_ABS"

# Infer default path_prefix for diff matching when caller leaves it empty
# and we are running inside a subfolder checkout (e.g. GITSLICE_FOLDER=/org/repo/ios).
EFFECTIVE_DIFF_PREFIX="$PATH_PREFIX"
if [ -z "$EFFECTIVE_DIFF_PREFIX" ] && [ -n "${GITSLICE_FOLDER:-}" ]; then
  EFFECTIVE_DIFF_PREFIX="$(python3 - "${GITSLICE_FOLDER}" "$SLICE" "$WORKDIR" <<'PY'
import sys
folder = sys.argv[1].strip("/")
wd = sys.argv[3].strip("./")
parts = [p for p in folder.split("/") if p]
# Strip /<account>/<repo> prefix when present so diff paths align with slice-relative paths.
rel = "/".join(parts[2:]) if len(parts) > 2 else ""
if wd and wd != ".":
    rel = f"{rel}/{wd}".strip("/")
print(rel)
PY
)"
fi

set_output() {
  local key="$1"
  local val="$2"
  if [ -z "$val" ]; then
    return 0
  fi
  if [ -n "${GITSLICE_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$key" "$val" >> "$GITSLICE_OUTPUT"
  elif [ "$HAS_GS_AUTO" -eq 1 ]; then
    gs-auto set-output "$key" "$val" >/dev/null 2>&1 || true
  fi
}

url_encode() {
  python3 - "$1" <<'PY'
import sys, urllib.parse
sys.stdout.write(urllib.parse.quote(sys.argv[1], safe=""))
PY
}

run_with_retry() {
  local label="$1"
  shift
  local max_attempts="${CODEINTEL_DOWNLOAD_ATTEMPTS:-3}"
  local attempt=1
  local rc=0
  while [ "$attempt" -le "$max_attempts" ]; do
    rc=0
    "$@" && return 0 || rc=$?
    if [ "$attempt" -ge "$max_attempts" ]; then
      return "$rc"
    fi
    local delay="${CODEINTEL_DOWNLOAD_RETRY_DELAY:-$((attempt * 5))}"
    echo "== ${label} failed (attempt ${attempt}/${max_attempts}, exit ${rc}); retrying in ${delay}s" >&2
    if [ "$delay" -gt 0 ]; then
      sleep "$delay"
    fi
    attempt=$((attempt + 1))
  done
}

emit_index_outputs_from_json() {
  local raw_json="$1"
  local log_upload="${2:-1}"
  if [ -z "$raw_json" ]; then
    return 0
  fi
  local parsed
  parsed="$(python3 - "$raw_json" <<'PY'
import json, sys
try:
    data = json.loads(sys.argv[1])
except Exception:
    sys.exit(0)
obj = data.get("codeintel") if isinstance(data, dict) and isinstance(data.get("codeintel"), dict) else data
if not isinstance(obj, dict):
    sys.exit(0)
for f in ("id", "slice", "commit_id", "indexer_name", "document_count", "symbol_count", "occurrence_count"):
    v = obj.get(f)
    print("" if v is None else str(v))
PY
)"
  if [ -z "$parsed" ]; then
    return 0
  fi
  local id="" slice="" commit="" idx_name="" docs="" syms="" occs=""
  {
    IFS= read -r id || true
    IFS= read -r slice || true
    IFS= read -r commit || true
    IFS= read -r idx_name || true
    IFS= read -r docs || true
    IFS= read -r syms || true
    IFS= read -r occs || true
  } <<< "$parsed"

  set_output index_id "$id"
  set_output slice "$slice"
  set_output commit_id "$commit"
  set_output indexer_name "${idx_name:-$INDEXER_NAME}"
  set_output document_count "$docs"
  set_output symbol_count "$syms"
  set_output occurrence_count "$occs"

  if [ "$log_upload" = "1" ] && [ -n "$id" ]; then
    echo "uploaded SCIP index ${id} for ${slice:-${SLICE:-slice}} @ ${commit:0:19} (${docs:-0} files, ${syms:-0} symbols, ${occs:-0} occurrences, indexer=${idx_name:-$INDEXER_NAME})"
  fi
}

# 0. Plan early-cutoff noop / delete-only vs full rebuild via GET $BRIDGE_URL/codeintel
#    (runs before setup_command or scip-swift so noop / delete-only commits finish fast).
PLAN_MODE="full"
PLAN_REASON="default full index"
PLAN_BASE_INDEX_ID=""
PLAN_DELETE_PATHS=()

LATEST_JSON_FILE="$TMP_DIR/latest-codeintel.json"
if [ -n "${CODEINTEL_LATEST_JSON_FILE:-}" ] && [ -f "${CODEINTEL_LATEST_JSON_FILE}" ]; then
  cp "${CODEINTEL_LATEST_JSON_FILE}" "$LATEST_JSON_FILE"
elif [ "$FORCE_FULL" -eq 0 ] && [ "$DRY_RUN" != "1" ] && [ -n "$BRIDGE_URL" ] && command -v curl >/dev/null 2>&1; then
  latest_q="?indexer=$(url_encode "$INDEXER_NAME")"
  if [ -n "$PATH_PREFIX" ]; then
    latest_q="${latest_q}&path_prefix=$(url_encode "$PATH_PREFIX")"
  fi
  if [ -n "$SLICE" ]; then
    latest_q="${latest_q}&slice=$(url_encode "$SLICE")"
  fi
  latest_code="$(curl --noproxy '*' -sS -o "$LATEST_JSON_FILE" -w '%{http_code}' "${BRIDGE_URL}/codeintel${latest_q}" 2>/dev/null || true)"
  [ -n "$latest_code" ] || latest_code="000"
  if [ "$latest_code" != "200" ]; then
    rm -f "$LATEST_JSON_FILE"
    PLAN_REASON="latest index endpoint returned HTTP ${latest_code}; falling back to full index"
  fi
elif [ "$FORCE_FULL" -eq 1 ]; then
  PLAN_REASON="full_index requested"
fi

PLAN_OUT="$TMP_DIR/plan.json"
python3 - "$LATEST_JSON_FILE" "$EFFECTIVE_DIFF_PREFIX" "$FORCE_FULL" > "$PLAN_OUT" <<'PY'
import json
import os
import sys

latest_path = sys.argv[1]
diff_prefix = (sys.argv[2] or "").strip("/")
force_full = sys.argv[3] == "1"

def emit(plan):
    sys.stdout.write(json.dumps(plan) + "\n")
    sys.exit(0)

if force_full or not os.path.isfile(latest_path) or os.path.getsize(latest_path) == 0:
    emit({"mode": "full", "reason": "full_index requested" if force_full else "no previous index metadata"})

try:
    with open(latest_path, "r", encoding="utf-8") as f:
        payload = json.load(f)
except Exception:
    emit({"mode": "full", "reason": "could not parse latest index JSON"})

if not isinstance(payload, dict):
    emit({"mode": "full", "reason": "unexpected latest index JSON shape"})

base_index = payload.get("index")
if payload.get("found") is False or not isinstance(base_index, dict) or not base_index.get("id"):
    emit({"mode": "full", "reason": "no previous SCIP index for Swift workspace"})

diff_obj = payload.get("diff") if isinstance(payload.get("diff"), dict) else None
base_commit = (base_index.get("commit_id") or (diff_obj.get("base_commit_id") if diff_obj else "") or "").strip()
target_commit = ((diff_obj.get("head_commit_id") if diff_obj else "") or payload.get("target_commit_id") or "").strip()
if base_commit and target_commit and base_commit == target_commit:
    emit({
        "mode": "noop",
        "base_index": base_index,
        "reason": f"index {base_index['id']} already covers {target_commit[:12]}",
    })

if diff_obj is not None:
    if diff_obj.get("truncated"):
        emit({"mode": "full", "reason": "server diff truncated; falling back to full index"})
    changed_paths = diff_obj.get("changed_paths")
    deleted_paths = diff_obj.get("deleted_paths")
    api_changed_raw = diff_obj.get("api_changed_paths")
    api_unchanged_raw = diff_obj.get("api_unchanged_paths")
else:
    if not payload.get("diff_available"):
        emit({"mode": "full", "reason": "server did not return changed/deleted path diff"})
    if payload.get("truncated"):
        emit({"mode": "full", "reason": "server diff truncated; falling back to full index"})
    changed_paths = payload.get("changed_paths")
    deleted_paths = payload.get("deleted_paths")
    api_changed_raw = payload.get("api_changed_paths")
    api_unchanged_raw = payload.get("api_unchanged_paths")

if not isinstance(changed_paths, list) or not isinstance(deleted_paths, list):
    emit({"mode": "full", "reason": "unexpected diff payload shape"})

has_early_cutoff = isinstance(api_changed_raw, list) and isinstance(api_unchanged_raw, list)

def strip_prefix(raw):
    p = str(raw or "").lstrip("/")
    if not diff_prefix:
        return p
    if p == diff_prefix:
        return ""
    if p.startswith(diff_prefix + "/"):
        return p[len(diff_prefix) + 1:]
    return None

def is_swift_config(rel):
    base = os.path.basename(rel)
    if base in (
        "Package.swift",
        "Package.resolved",
        "project.pbxproj",
        "contents.xcworkspacedata",
        ".swift-version",
        "Info.plist",
        "Podfile",
        "Podfile.lock",
        "project.yml",
        "Project.swift",
        "Workspace.swift",
    ):
        return True
    if base.endswith(".xcconfig") or base.endswith(".xcscheme") or base.endswith(".entitlements") or base.endswith(".modulemap"):
        return True
    if base.startswith("Package@swift-") and base.endswith(".swift"):
        return True
    return False

def is_swift_source(rel):
    base = os.path.basename(rel)
    if not rel.endswith(".swift"):
        return False
    if is_swift_config(rel):
        return False
    return True

api_changed_set = set()
api_unchanged_set = set()
if has_early_cutoff:
    for raw in api_changed_raw:
        rel = strip_prefix(raw)
        if rel is not None and rel:
            api_changed_set.add(rel)
    for raw in api_unchanged_raw:
        rel = strip_prefix(raw)
        if rel is not None and rel:
            api_unchanged_set.add(rel)

changed_swift = []
api_dirty_swift = []
deleted_swift = []

for raw in changed_paths:
    rel = strip_prefix(raw)
    if rel is None or not rel:
        continue
    if is_swift_config(rel):
        emit({"mode": "full", "reason": f"Swift/Xcode config changed: {rel}"})
    if not is_swift_source(rel):
        continue
    changed_swift.append(rel)
    is_api_unchanged = has_early_cutoff and (rel in api_unchanged_set) and (rel not in api_changed_set)
    if not is_api_unchanged:
        api_dirty_swift.append(rel)

for raw in deleted_paths:
    rel = strip_prefix(raw)
    if rel is None or not rel:
        continue
    if is_swift_config(rel):
        emit({"mode": "full", "reason": f"Swift/Xcode config deleted: {rel}"})
    if is_swift_source(rel):
        deleted_swift.append(rel)

if not changed_swift and not deleted_swift:
    emit({
        "mode": "noop",
        "base_index": base_index,
        "reason": "no Swift/Xcode files changed since base index",
    })

if not changed_swift and deleted_swift:
    uniq_del = sorted(set(deleted_swift))
    emit({
        "mode": "delete_only",
        "base_index_id": base_index["id"],
        "delete_paths": uniq_del,
        "reason": f"deleting {len(uniq_del)} removed Swift file(s) from base index {base_index['id']}",
    })

if changed_swift and not deleted_swift and has_early_cutoff and not api_dirty_swift:
    emit({
        "mode": "noop",
        "base_index": base_index,
        "reason": f"early-cutoff: all {len(changed_swift)} changed Swift file(s) are body-only (api_unchanged) atop {base_index['id']}",
    })

if deleted_swift:
    emit({
        "mode": "full",
        "reason": f"{len(changed_swift)} Swift file(s) changed and {len(deleted_swift)} deleted; rebuilding index",
    })

if has_early_cutoff:
    sample = ", ".join(api_dirty_swift[:3])
    if len(api_dirty_swift) > 3:
        sample += f" (+{len(api_dirty_swift) - 3} more)"
    emit({
        "mode": "full",
        "reason": f"{len(api_dirty_swift)} Swift file(s) changed public API/signatures ({sample}); rebuilding index",
    })

emit({
    "mode": "full",
    "reason": f"{len(changed_swift)} Swift file(s) changed since base index {base_index['id']}; rebuilding index",
})
PY

read_plan_field() {
  python3 - "$PLAN_OUT" "$1" <<'PY'
import json, sys
p = json.load(open(sys.argv[1], "r", encoding="utf-8"))
v = p.get(sys.argv[2], "")
if isinstance(v, list):
    for item in v:
        print(item)
elif isinstance(v, dict):
    print(json.dumps(v))
else:
    print(v)
PY
}

PLAN_MODE="$(read_plan_field mode)"
PLAN_REASON="$(read_plan_field reason)"
PLAN_BASE_INDEX_ID="$(read_plan_field base_index_id)"
PLAN_BASE_INDEX_JSON="$(read_plan_field base_index)"
while IFS= read -r p; do
  [ -n "$p" ] && PLAN_DELETE_PATHS+=("$p")
done < <(read_plan_field delete_paths)

echo "== codeintel plan: mode=${PLAN_MODE} (${PLAN_REASON})"

if [ "$PLAN_MODE" = "noop" ]; then
  if [ -n "$PLAN_BASE_INDEX_JSON" ]; then
    emit_index_outputs_from_json "$PLAN_BASE_INDEX_JSON" 0
  else
    set_output indexer_name "$INDEXER_NAME"
  fi
  set_output mode noop
  exit 0
fi

upload_delta_via_bridge() {
  local base_id="$1"
  local upload_file="$2"
  shift 2
  local -a del_paths=("$@")

  local q="?base_index_id=$(url_encode "$base_id")&indexer=$(url_encode "$INDEXER_NAME")"
  if [ -n "$PATH_PREFIX" ]; then
    q="${q}&path_prefix=$(url_encode "$PATH_PREFIX")"
  fi
  if [ -n "$SLICE" ]; then
    q="${q}&slice=$(url_encode "$SLICE")"
  fi
  for dp in "${del_paths[@]+"${del_paths[@]}"}"; do
    [ -n "$dp" ] && q="${q}&delete_path=$(url_encode "$dp")"
  done

  local body_file="$TMP_DIR/delta-resp.json"
  local err_file="$TMP_DIR/delta-err.txt"
  local http_code=""
  : > "$body_file"
  : > "$err_file"
  if [ -n "$upload_file" ]; then
    http_code="$(curl --noproxy '*' -sS -H "Expect:" -o "$body_file" -w '%{http_code}' \
      -X POST \
      -H "Content-Type: application/gzip" \
      --data-binary "@$upload_file" \
      "${BRIDGE_URL}/codeintel${q}" 2>"$err_file" || true)"
  else
    http_code="$(curl --noproxy '*' -sS -H "Expect:" -o "$body_file" -w '%{http_code}' \
      -X POST \
      "${BRIDGE_URL}/codeintel${q}" 2>"$err_file" || true)"
  fi
  [ -n "$http_code" ] || http_code="000"

  if [ "$http_code" -ge 200 ] && [ "$http_code" -lt 300 ]; then
    emit_index_outputs_from_json "$(cat "$body_file")"
    return 0
  fi
  if [ "$http_code" = "404" ] || [ "$http_code" = "412" ]; then
    echo "== delta upload base unavailable (HTTP ${http_code}); falling back to full index" >&2
    return 2
  fi
  local detail
  detail="$(cat "$body_file" 2>/dev/null || true)"
  if [ -z "$detail" ]; then
    detail="$(cat "$err_file" 2>/dev/null || true)"
  fi
  echo "delta SCIP upload failed (HTTP ${http_code}): ${detail}" >&2
  return 1
}

if [ "$PLAN_MODE" = "delete_only" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    echo "== CODEINTEL_DRY_RUN=1 (delete_only); skipping upload"
    set_output mode delete_only
    exit 0
  fi
  if [ -n "$BRIDGE_URL" ] && command -v curl >/dev/null 2>&1; then
    echo "== uploading delete-only SCIP delta (${#PLAN_DELETE_PATHS[@]} deleted paths) via Gitslice run bridge"
    rc=0
    upload_delta_via_bridge "$PLAN_BASE_INDEX_ID" "" "${PLAN_DELETE_PATHS[@]+"${PLAN_DELETE_PATHS[@]}"}" || rc=$?
    if [ "$rc" -eq 0 ]; then
      set_output mode delete_only
      exit 0
    elif [ "$rc" -ne 2 ]; then
      exit "$rc"
    fi
  fi
  PLAN_MODE="full"
  PLAN_BASE_INDEX_ID=""
  PLAN_DELETE_PATHS=()
fi

# 1. Optional setup_command (e.g. codegen, SPM package prep, or xcode-select).
if [ -n "$SETUP_CMD" ] && [ "$SETUP_CMD" != "none" ] && [ "${CODEINTEL_SKIP_SETUP:-0}" != "1" ]; then
  echo "+ $SETUP_CMD"
  bash -euo pipefail -c "$SETUP_CMD"
fi

# 2. Provision scip-swift: prefer configured override / PATH / cached binary,
#    otherwise download official universal macOS binary from GitHub Releases.
is_usable_scip_swift() {
  local bin="$1"
  [ -n "$bin" ] && [ -x "$bin" ] && "$bin" --version >/dev/null 2>&1
}

SCIP_SWIFT_BIN="${CODEINTEL_SCIP_SWIFT_BIN:-}"
if [ -n "$SCIP_SWIFT_BIN" ] && ! is_usable_scip_swift "$SCIP_SWIFT_BIN"; then
  echo "configured CODEINTEL_SCIP_SWIFT_BIN is not executable or failed --version: $SCIP_SWIFT_BIN" >&2
  exit 1
fi

if [ -z "$SCIP_SWIFT_BIN" ]; then
  for cand in \
    "$(command -v scip-swift 2>/dev/null || true)" \
    "/opt/homebrew/bin/scip-swift" \
    "/usr/local/bin/scip-swift"; do
    if [ -n "$cand" ] && is_usable_scip_swift "$cand"; then
      SCIP_SWIFT_BIN="$cand"
      break
    fi
  done
fi

if [ -z "$SCIP_SWIFT_BIN" ]; then
  RAW_OS="${CODEINTEL_UNAME_S:-$(uname -s)}"
  if [ "$RAW_OS" != "Darwin" ]; then
    echo "scip-swift requires macOS with Xcode / Swift toolchain (xcrun + libIndexStore.dylib); detected OS: ${RAW_OS}." >&2
    echo "Run this automation on a macOS self-hosted runner (gs runner start --allow-host-exec --label macos) or upload from macOS CI via 'gs codeintel upload'." >&2
    exit 1
  fi

  TOOL_CACHE_DIR="${CODEINTEL_SCIP_SWIFT_CACHE_DIR:-$WORK_ABS/.scip-swift-tool-cache}"
  if ! mkdir -p "$TOOL_CACHE_DIR" 2>/dev/null || [ ! -w "$TOOL_CACHE_DIR" ]; then
    TOOL_CACHE_DIR="$TMP_DIR/scip-swift-tool-cache"
    mkdir -p "$TOOL_CACHE_DIR"
  fi
  TOOL_CACHE_DIR="$(cd "$TOOL_CACHE_DIR" && pwd)"
  CACHED_BIN="$TOOL_CACHE_DIR/scip-swift"
  VER_FILE="$TOOL_CACHE_DIR/.version"
  CACHED_VER=""
  [ -f "$VER_FILE" ] && CACHED_VER="$(cat "$VER_FILE" 2>/dev/null || true)"

  if is_usable_scip_swift "$CACHED_BIN" && { [ "$CACHED_VER" = "$CLEAN_VERSION" ] || { [ "$CLEAN_VERSION" = "latest" ] && [ -n "$CACHED_VER" ]; }; }; then
    echo "== reusing cached scip-swift@${CACHED_VER} from ${TOOL_CACHE_DIR}"
    SCIP_SWIFT_BIN="$CACHED_BIN"
  else
    if ! command -v curl >/dev/null 2>&1; then
      echo "curl is required to download scip-swift" >&2
      exit 1
    fi

    DL_VERSION="$CLEAN_VERSION"
    if [ "$DL_VERSION" = "latest" ]; then
      LATEST_META="$TMP_DIR/scip-swift-release.json"
      run_with_retry "query scip-swift latest release" curl -fsSL "$SCIP_SWIFT_API_LATEST" -o "$LATEST_META"
      DL_VERSION="$(python3 - "$LATEST_META" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
tag = str(data.get("tag_name") or "").strip().lstrip("vV")
print(tag)
PY
)"
      if [ -z "$DL_VERSION" ]; then
        echo "failed to resolve latest scip-swift release tag from ${SCIP_SWIFT_API_LATEST}" >&2
        exit 1
      fi
    fi

    DL_URL="${SCIP_SWIFT_RELEASES_BASE%/}/download/v${DL_VERSION}/scip-swift-${DL_VERSION}.tar.gz"
    echo "== installing scip-swift@${DL_VERSION} (macOS universal) into ${TOOL_CACHE_DIR}"
    rm -rf "$TMP_DIR/scip-swift-extract" "$TMP_DIR/scip-swift.tar.gz" "$CACHED_BIN.tmp"
    mkdir -p "$TMP_DIR/scip-swift-extract"
    run_with_retry "download scip-swift@${DL_VERSION}" curl -fsSL "$DL_URL" -o "$TMP_DIR/scip-swift.tar.gz"
    tar -xzf "$TMP_DIR/scip-swift.tar.gz" -C "$TMP_DIR/scip-swift-extract"

    EXTRACTED_BIN=""
    if [ -f "$TMP_DIR/scip-swift-extract/scip-swift" ]; then
      EXTRACTED_BIN="$TMP_DIR/scip-swift-extract/scip-swift"
    else
      EXTRACTED_BIN="$(find "$TMP_DIR/scip-swift-extract" -type f -name scip-swift | head -n 1 || true)"
    fi
    if [ -z "$EXTRACTED_BIN" ] || [ ! -f "$EXTRACTED_BIN" ]; then
      echo "downloaded archive did not contain scip-swift binary: ${DL_URL}" >&2
      exit 1
    fi

    cp "$EXTRACTED_BIN" "$CACHED_BIN.tmp"
    chmod +x "$CACHED_BIN.tmp"
    if ! "$CACHED_BIN.tmp" --version >/dev/null 2>&1; then
      echo "downloaded scip-swift failed --version check" >&2
      rm -f "$CACHED_BIN.tmp"
      exit 1
    fi
    mv "$CACHED_BIN.tmp" "$CACHED_BIN"
    printf '%s\n' "$DL_VERSION" > "$VER_FILE"
    SCIP_SWIFT_BIN="$CACHED_BIN"
  fi
fi

SCIP_SWIFT_VERSION_RAW="$("$SCIP_SWIFT_BIN" --version 2>/dev/null | head -n 1 || true)"
echo "== using scip-swift: ${SCIP_SWIFT_VERSION_RAW:-$SCIP_SWIFT_BIN}"
DETECTED_INDEXER_VERSION="$(python3 - "$SCIP_SWIFT_VERSION_RAW" "$CLEAN_VERSION" <<'PY'
import re, sys
raw = (sys.argv[1] or "").strip()
fallback = (sys.argv[2] or "").strip()
m = re.search(r'(\d+\.\d+\.\d+(?:[._+-][A-Za-z0-9]+)?)', raw)
if m:
    print(m.group(1))
elif fallback and fallback != "latest":
    print(fallback)
PY
)"

# 3. Build scip-swift index invocation and gzip the generated SCIP index.
CMD_ARGS=(index .)
SCIP_RAW="$TMP_DIR/index.scip"
UPLOAD_FILE="$TMP_DIR/codeintel-swift.scip.gz"
rm -f "$SCIP_RAW" "$UPLOAD_FILE"

CMD_ARGS+=(--output "$SCIP_RAW")
CMD_ARGS+=(--configuration "$CONFIGURATION")

if [ "$BUILD_TOOL" != "auto" ]; then
  CMD_ARGS+=(--build-tool "$BUILD_TOOL")
fi
if [ -n "$SCHEME" ]; then
  CMD_ARGS+=(--scheme "$SCHEME")
fi
if [ -n "$DESTINATION" ]; then
  CMD_ARGS+=(--destination "$DESTINATION")
fi

CACHE_ABS=""
if [ -n "$CACHE_DIR_INPUT" ] && [ "$CACHE_DIR_INPUT" != "none" ]; then
  case "$CACHE_DIR_INPUT" in
    /*) CACHE_ABS="$CACHE_DIR_INPUT" ;;
    *)  CACHE_ABS="$WORK_ABS/$CACHE_DIR_INPUT" ;;
  esac
  mkdir -p "$CACHE_ABS"
  if [ "$FORCE_FULL" -eq 1 ] && [ "$INDEX_ONLY" -eq 0 ]; then
    # On full_index, invalidate per-file SCIP document cache while preserving
    # warm build-scratch / derived-data checkouts.
    rm -rf "$CACHE_ABS/docs" "$CACHE_ABS/manifest.json"
  fi
  CMD_ARGS+=(--cache-dir "$CACHE_ABS")
fi

if [ "$INDEX_ONLY" -eq 1 ]; then
  CMD_ARGS+=(--index-only)
fi

if [ -n "$SCIP_SWIFT_ARGS" ]; then
  EXTRA_ARGS=()
  read -r -a EXTRA_ARGS <<< "$SCIP_SWIFT_ARGS"
  for arg in "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}"; do
    [ -n "$arg" ] && CMD_ARGS+=("$arg")
  done
fi

echo "== indexing Swift workspace with scip-swift (build_tool=${BUILD_TOOL}, configuration=${CONFIGURATION}${SCHEME:+, scheme=${SCHEME}}${DESTINATION:+, destination=${DESTINATION}})"
"$SCIP_SWIFT_BIN" "${CMD_ARGS[@]}"

if [ ! -s "$SCIP_RAW" ]; then
  echo "SCIP index file was not generated or is empty: $SCIP_RAW" >&2
  exit 1
fi

MAGIC="$(od -An -tx1 -N2 "$SCIP_RAW" 2>/dev/null | tr -d ' \n' || true)"
if [ "$MAGIC" = "1f8b" ]; then
  cp "$SCIP_RAW" "$UPLOAD_FILE"
else
  gzip -c "$SCIP_RAW" > "$UPLOAD_FILE"
fi

raw_bytes="$(wc -c < "$SCIP_RAW" | tr -d ' ')"
gz_bytes="$(wc -c < "$UPLOAD_FILE" | tr -d ' ')"
echo "== generated SCIP index: raw=$((raw_bytes / 1024)) KiB, gzip=$((gz_bytes / 1024)) KiB"

if [ "$DRY_RUN" = "1" ]; then
  if [ -n "${CODEINTEL_DRY_RUN_OUT:-}" ]; then
    cp "$UPLOAD_FILE" "$CODEINTEL_DRY_RUN_OUT"
  fi
  echo "== CODEINTEL_DRY_RUN=1 (full); skipping upload"
  set_output mode full
  exit 0
fi

# 4. Upload via Gitslice run bridge, gs-auto artifact fallback, or gs CLI fallback.
upload_full_via_bridge() {
  local upload_file="$1"
  local q="?indexer=$(url_encode "$INDEXER_NAME")"
  if [ -n "$DETECTED_INDEXER_VERSION" ]; then
    q="${q}&indexer_version=$(url_encode "$DETECTED_INDEXER_VERSION")"
  fi
  if [ -n "$PATH_PREFIX" ]; then
    q="${q}&path_prefix=$(url_encode "$PATH_PREFIX")"
  fi
  if [ -n "$SLICE" ]; then
    q="${q}&slice=$(url_encode "$SLICE")"
  fi
  local body_file="$TMP_DIR/upload-resp.json"
  local err_file="$TMP_DIR/upload-err.txt"
  local http_code=""
  local detail=""

  if [ -n "$BRIDGE_URL" ] && command -v curl >/dev/null 2>&1; then
    : > "$body_file"
    : > "$err_file"
    http_code="$(curl --noproxy '*' -sS -H "Expect:" -o "$body_file" -w '%{http_code}' \
      -X POST \
      -H "Content-Type: application/gzip" \
      --data-binary "@$upload_file" \
      "${BRIDGE_URL}/codeintel${q}" 2>"$err_file" || true)"
    [ -n "$http_code" ] || http_code="000"
    if [ "$http_code" -ge 200 ] && [ "$http_code" -lt 300 ]; then
      emit_index_outputs_from_json "$(cat "$body_file")"
      return 0
    fi
    detail="$(cat "$body_file" 2>/dev/null || true)"
    [ -n "$detail" ] || detail="$(cat "$err_file" 2>/dev/null || true)"
    if [ "$http_code" != "404" ] && [ "$http_code" != "000" ]; then
      echo "run-scoped SCIP upload failed (HTTP ${http_code}): ${detail}" >&2
      return 1
    fi
    if [ "$http_code" = "000" ] && [ -n "$detail" ]; then
      echo "== /codeintel bridge POST failed (${detail}); trying fallback" >&2
    fi
  fi

  local art_name="codeintel-swift.scip.gz"
  if [ "$HAS_GS_AUTO" -eq 1 ]; then
    local out
    out="$(gs-auto artifact upload "$art_name" "$upload_file")"
    emit_index_outputs_from_json "$out"
    return 0
  fi

  if [ -n "$BRIDGE_URL" ] && command -v curl >/dev/null 2>&1; then
    : > "$body_file"
    : > "$err_file"
    http_code="$(curl --noproxy '*' -sS -H "Expect:" -o "$body_file" -w '%{http_code}' \
      -X PUT \
      -H "Content-Type: application/octet-stream" \
      --data-binary "@$upload_file" \
      "${BRIDGE_URL}/artifacts/${art_name}${q}" 2>"$err_file" || true)"
    [ -n "$http_code" ] || http_code="000"
    if [ "$http_code" -ge 200 ] && [ "$http_code" -lt 300 ]; then
      emit_index_outputs_from_json "$(cat "$body_file")"
      return 0
    fi
    detail="$(cat "$body_file" 2>/dev/null || true)"
    [ -n "$detail" ] || detail="$(cat "$err_file" 2>/dev/null || true)"
    echo "SCIP artifact upload failed (HTTP ${http_code}): ${detail}" >&2
    return 1
  fi

  return 1
}

if [ -n "$BRIDGE_URL" ] || [ "$HAS_GS_AUTO" -eq 1 ]; then
  echo "== uploading full SCIP index via Gitslice run bridge (zero-token)"
  upload_full_via_bridge "$UPLOAD_FILE"
  set_output mode full
  exit 0
fi

# External/local CLI fallback when GS_CODEINTEL_TOKEN or GS_TOKEN is supplied.
GS_BIN="${GS_BIN_INPUT:-$(command -v gs || true)}"
if [ -z "$GS_BIN" ] || [ ! -x "$GS_BIN" ]; then
  echo "gs CLI not found in PATH for fallback upload" >&2
  exit 1
fi
UPLOAD_ARGS=(codeintel upload "$UPLOAD_FILE" --no-compress --json --indexer "$INDEXER_NAME")
if [ -n "$DETECTED_INDEXER_VERSION" ]; then
  UPLOAD_ARGS+=(--indexer-version "$DETECTED_INDEXER_VERSION")
fi
if [ -n "$SLICE" ]; then
  UPLOAD_ARGS+=(--slice "$SLICE")
fi
if [ -n "${GITSLICE_COMMIT:-}" ]; then
  UPLOAD_ARGS+=(--commit "$GITSLICE_COMMIT")
fi
if [ -n "$PATH_PREFIX" ]; then
  UPLOAD_ARGS+=(--path-prefix "$PATH_PREFIX")
fi
UPLOAD_OUT="$(GS_TOKEN="$FALLBACK_TOKEN" GS_SERVER_ADDR="$SERVER_ADDR" "$GS_BIN" "${UPLOAD_ARGS[@]}")"
emit_index_outputs_from_json "$UPLOAD_OUT"
set_output mode full
