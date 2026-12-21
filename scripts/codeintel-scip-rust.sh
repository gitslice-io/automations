#!/usr/bin/env bash
# First-party reusable automation: //gitslice/automations/codeintel-scip-rust
#
# Generates and uploads a compiler-grade Rust/Cargo SCIP code intelligence index
# via `rust-analyzer scip` with zero user-configured tokens via the per-run
# Gitslice bridge.
#
# Supports CodeIntel v3 early-cutoff fast-path skipping via GET
# $GITSLICE_BRIDGE_URL/codeintel: skips re-indexing when a base rust-analyzer
# index exists and either no Rust/Cargo files changed or all changed .rs files
# are body-only edits (api_unchanged_paths) with no Cargo.toml/Cargo.lock,
# build.rs, rust-toolchain*, or .cargo/ edits.
set -euo pipefail

SLICE="${INPUT_SLICE:-}"
WORKDIR="${INPUT_WORKDIR:-.}"
PATH_PREFIX="${INPUT_PATH_PREFIX:-}"
SETUP_CMD="${INPUT_SETUP_COMMAND:-}"
RUST_ANALYZER_ARGS="${INPUT_RUST_ANALYZER_ARGS:-}"
RA_VERSION="${INPUT_INDEXER_VERSION:-2026-12-14}"
INDEXER_NAME="${CODEINTEL_INDEXER_NAME:-rust-analyzer}"
SERVER_ADDR="${INPUT_SERVER_ADDR:-api.gitslice.io:443}"
GS_BIN_INPUT="${INPUT_GS_BIN:-}"
RA_RELEASES_BASE="${CODEINTEL_RA_RELEASES_BASE:-https://github.com/rust-lang/rust-analyzer/releases}"

FORCE_FULL=0
case "${INPUT_FULL_INDEX:-${CODEINTEL_FULL_INDEX:-0}}" in
  1|true|TRUE|yes|YES) FORCE_FULL=1 ;;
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
if [[ ! "$RA_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$ ]]; then
  echo "invalid indexer_version: $RA_VERSION" >&2
  exit 2
fi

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
  echo "python3 is required for codeintel-scip-rust planning and bridge helpers" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
WORK_ABS="$(cd "$WORKDIR" && pwd)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

cd "$WORK_ABS"

# Infer default path_prefix for diff matching when caller leaves it empty
# and we are running inside a subfolder checkout (e.g. GITSLICE_FOLDER=/org/repo/crates).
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
#    (runs before setup_command or rust-analyzer so noop / delete-only commits finish fast).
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
    emit({"mode": "full", "reason": "no previous SCIP index for Rust/Cargo workspace"})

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

def is_rust_config(rel):
    base = os.path.basename(rel)
    if base in ("Cargo.toml", "Cargo.lock", "rust-toolchain", "rust-toolchain.toml", "build.rs"):
        return True
    if base.startswith("rust-toolchain."):
        return True
    if rel == ".cargo" or rel.startswith(".cargo/") or "/.cargo/" in rel:
        return True
    return False

def is_rust_source(rel):
    return rel.endswith(".rs") and os.path.basename(rel) != "build.rs"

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

changed_rs = []
api_dirty_rs = []
deleted_rs = []

for raw in changed_paths:
    rel = strip_prefix(raw)
    if rel is None or not rel:
        continue
    if is_rust_config(rel):
        emit({"mode": "full", "reason": f"Rust/Cargo config changed: {rel}"})
    if not is_rust_source(rel):
        continue
    changed_rs.append(rel)
    is_api_unchanged = has_early_cutoff and (rel in api_unchanged_set) and (rel not in api_changed_set)
    if not is_api_unchanged:
        api_dirty_rs.append(rel)

for raw in deleted_paths:
    rel = strip_prefix(raw)
    if rel is None or not rel:
        continue
    if is_rust_config(rel):
        emit({"mode": "full", "reason": f"Rust/Cargo config deleted: {rel}"})
    if is_rust_source(rel):
        deleted_rs.append(rel)

if not changed_rs and not deleted_rs:
    emit({
        "mode": "noop",
        "base_index": base_index,
        "reason": "no Rust/Cargo files changed since base index",
    })

if not changed_rs and deleted_rs:
    uniq_del = sorted(set(deleted_rs))
    emit({
        "mode": "delete_only",
        "base_index_id": base_index["id"],
        "delete_paths": uniq_del,
        "reason": f"deleting {len(uniq_del)} removed Rust file(s) from base index {base_index['id']}",
    })

if changed_rs and not deleted_rs and has_early_cutoff and not api_dirty_rs:
    emit({
        "mode": "noop",
        "base_index": base_index,
        "reason": f"early-cutoff: all {len(changed_rs)} changed Rust file(s) are body-only (api_unchanged) atop {base_index['id']}",
    })

if deleted_rs:
    emit({
        "mode": "full",
        "reason": f"{len(changed_rs)} Rust file(s) changed and {len(deleted_rs)} deleted; rebuilding index",
    })

if has_early_cutoff:
    sample = ", ".join(api_dirty_rs[:3])
    if len(api_dirty_rs) > 3:
        sample += f" (+{len(api_dirty_rs) - 3} more)"
    emit({
        "mode": "full",
        "reason": f"{len(api_dirty_rs)} Rust file(s) changed public API/signatures ({sample}); rebuilding index",
    })

emit({
    "mode": "full",
    "reason": f"{len(changed_rs)} Rust file(s) changed since base index {base_index['id']}; rebuilding index",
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
  for dp in "${del_paths[@]:-}"; do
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
    upload_delta_via_bridge "$PLAN_BASE_INDEX_ID" "" "${PLAN_DELETE_PATHS[@]}" || rc=$?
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

# 1. Smart Cargo cache isolation & optional setup_command.
ORIG_CARGO_HOME="${CARGO_HOME:-}"
if [ -z "${CARGO_HOME:-}" ]; then
  if [ -d "$WORK_ABS/.cargo-home" ] || [ -n "$BRIDGE_URL" ] || [ "$HAS_GS_AUTO" -eq 1 ]; then
    export CARGO_HOME="$WORK_ABS/.cargo-home"
    mkdir -p "$CARGO_HOME"
  fi
elif [ -d "$WORK_ABS/.cargo-home" ] && [ "${CODEINTEL_USE_HOST_CARGO_HOME:-0}" != "1" ]; then
  # Preserve toolchain binaries from the image's CARGO_HOME/bin while pointing
  # Cargo's registry/git cache at the restored workspace .cargo-home.
  case ":$PATH:" in
    *":$ORIG_CARGO_HOME/bin:"*) ;;
    *) [ -d "$ORIG_CARGO_HOME/bin" ] && export PATH="$ORIG_CARGO_HOME/bin:$PATH" ;;
  esac
  export CARGO_HOME="$WORK_ABS/.cargo-home"
fi

if [ -n "$SETUP_CMD" ] && [ "$SETUP_CMD" != "none" ] && [ "${CODEINTEL_SKIP_SETUP:-0}" != "1" ]; then
  echo "+ $SETUP_CMD"
  bash -euo pipefail -c "$SETUP_CMD"
fi

# 2. Provision rust-analyzer: prefer usable binary in PATH / CARGO_HOME / cache,
#    otherwise download official static release binary from GitHub Releases.
is_usable_rust_analyzer() {
  local bin="$1"
  [ -n "$bin" ] && [ -x "$bin" ] && "$bin" --version >/dev/null 2>&1
}

RA_BIN="${CODEINTEL_RUST_ANALYZER_BIN:-}"
if [ -n "$RA_BIN" ] && ! is_usable_rust_analyzer "$RA_BIN"; then
  echo "configured CODEINTEL_RUST_ANALYZER_BIN is not executable or failed --version: $RA_BIN" >&2
  exit 1
fi

if [ -z "$RA_BIN" ]; then
  for cand in \
    "$(command -v rust-analyzer 2>/dev/null || true)" \
    "${CARGO_HOME:+${CARGO_HOME}/bin/rust-analyzer}" \
    "${ORIG_CARGO_HOME:+${ORIG_CARGO_HOME}/bin/rust-analyzer}"; do
    if [ -n "$cand" ] && is_usable_rust_analyzer "$cand"; then
      RA_BIN="$cand"
      break
    fi
  done
fi

if [ -z "$RA_BIN" ]; then
  TOOL_CACHE_DIR="${CODEINTEL_RA_CACHE_DIR:-$WORK_ABS/.rust-analyzer-cache}"
  if ! mkdir -p "$TOOL_CACHE_DIR" 2>/dev/null || [ ! -w "$TOOL_CACHE_DIR" ]; then
    TOOL_CACHE_DIR="$TMP_DIR/rust-analyzer-cache"
    mkdir -p "$TOOL_CACHE_DIR"
  fi
  TOOL_CACHE_DIR="$(cd "$TOOL_CACHE_DIR" && pwd)"
  CACHED_RA="$TOOL_CACHE_DIR/rust-analyzer"
  VER_FILE="$TOOL_CACHE_DIR/.version"
  CACHED_VER=""
  [ -f "$VER_FILE" ] && CACHED_VER="$(cat "$VER_FILE" 2>/dev/null || true)"

  if is_usable_rust_analyzer "$CACHED_RA" && { [ "$CACHED_VER" = "$RA_VERSION" ] || { [ "$RA_VERSION" = "latest" ] && [ -n "$CACHED_VER" ]; }; }; then
    echo "== reusing cached rust-analyzer@${CACHED_VER} from ${TOOL_CACHE_DIR}"
    RA_BIN="$CACHED_RA"
  else
    if ! command -v curl >/dev/null 2>&1; then
      echo "curl is required to download rust-analyzer" >&2
      exit 1
    fi
    raw_os="$(uname -s)"
    raw_arch="$(uname -m)"
    case "$raw_os" in
      Linux)
        case "$raw_arch" in
          x86_64|amd64)  RA_TARGET="x86_64-unknown-linux-gnu" ;;
          aarch64|arm64) RA_TARGET="aarch64-unknown-linux-gnu" ;;
          *)
            echo "unsupported Linux architecture for rust-analyzer download: $raw_arch" >&2
            exit 1
            ;;
        esac
        ;;
      Darwin)
        case "$raw_arch" in
          x86_64|amd64)  RA_TARGET="x86_64-apple-darwin" ;;
          aarch64|arm64) RA_TARGET="aarch64-apple-darwin" ;;
          *)
            echo "unsupported macOS architecture for rust-analyzer download: $raw_arch" >&2
            exit 1
            ;;
        esac
        ;;
      *)
        echo "unsupported OS for rust-analyzer download: $raw_os" >&2
        exit 1
        ;;
    esac

    if [ "$RA_VERSION" = "latest" ]; then
      RA_URL="${RA_RELEASES_BASE%/}/latest/download/rust-analyzer-${RA_TARGET}.gz"
    else
      RA_URL="${RA_RELEASES_BASE%/}/download/${RA_VERSION}/rust-analyzer-${RA_TARGET}.gz"
    fi

    echo "== installing rust-analyzer@${RA_VERSION} (${RA_TARGET}) into ${TOOL_CACHE_DIR}"
    rm -f "$CACHED_RA.tmp" "$TMP_DIR/rust-analyzer.gz"
    run_with_retry "download rust-analyzer@${RA_VERSION}" curl -fsSL "$RA_URL" -o "$TMP_DIR/rust-analyzer.gz"
    gzip -dc "$TMP_DIR/rust-analyzer.gz" > "$CACHED_RA.tmp"
    chmod +x "$CACHED_RA.tmp"
    if ! "$CACHED_RA.tmp" --version >/dev/null 2>&1; then
      echo "downloaded rust-analyzer failed --version check" >&2
      rm -f "$CACHED_RA.tmp"
      exit 1
    fi
    mv "$CACHED_RA.tmp" "$CACHED_RA"
    printf '%s\n' "$RA_VERSION" > "$VER_FILE"
    RA_BIN="$CACHED_RA"
  fi
fi

RA_VERSION_RAW="$("$RA_BIN" --version 2>/dev/null | head -n 1 || true)"
echo "== using rust-analyzer: ${RA_VERSION_RAW:-$RA_BIN}"
DETECTED_INDEXER_VERSION="$(python3 - "$RA_VERSION_RAW" "$RA_VERSION" <<'PY'
import re, sys
raw = (sys.argv[1] or "").strip()
fallback = (sys.argv[2] or "").strip()
m = re.match(r'^rust-analyzer\s+([^\s(]+)', raw)
if m:
    print(m.group(1))
elif fallback and fallback != "latest":
    print(fallback)
PY
)"

# 3. Run rust-analyzer scip and gzip the generated SCIP index.
EXTRA_ARGS=()
if [ -n "$RUST_ANALYZER_ARGS" ]; then
  read -r -a EXTRA_ARGS <<< "$RUST_ANALYZER_ARGS"
fi

# Bound Salsa query cache memory to avoid OOM kills on large multi-crate Cargo
# workspaces while preserving full cross-crate precision.
export RA_LRU_CAP="${RA_LRU_CAP:-64}"
RA_SCIP_HELP="$("$RA_BIN" scip --help 2>&1 || true)"
HAS_CONFIG_PATH=0
HAS_EXCLUDE_VENDORED=0
for arg in "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}"; do
  case "$arg" in
    --config-path|--config-path=*) HAS_CONFIG_PATH=1 ;;
    --exclude-vendored-libraries) HAS_EXCLUDE_VENDORED=1 ;;
  esac
done
if [ "$HAS_EXCLUDE_VENDORED" -eq 0 ] && printf '%s\n' "$RA_SCIP_HELP" | grep -q -- '--exclude-vendored-libraries'; then
  EXTRA_ARGS+=(--exclude-vendored-libraries)
fi
if [ "$HAS_CONFIG_PATH" -eq 0 ] && printf '%s\n' "$RA_SCIP_HELP" | grep -q -- '--config-path'; then
  RA_CONFIG_JSON="$TMP_DIR/ra-scip-config.json"
  case "$RA_LRU_CAP" in
    ''|*[!0-9]*) RA_LRU_CAP=64 ;;
  esac
  printf '{"lru":{"capacity":%s}}\n' "$RA_LRU_CAP" > "$RA_CONFIG_JSON"
  EXTRA_ARGS+=(--config-path "$RA_CONFIG_JSON")
fi

SCIP_RAW="$TMP_DIR/index.scip"
UPLOAD_FILE="$TMP_DIR/codeintel-rust.scip.gz"
rm -f "$SCIP_RAW" "$UPLOAD_FILE"

echo "== indexing Rust workspace with rust-analyzer scip (RA_LRU_CAP=${RA_LRU_CAP})"
if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
  "$RA_BIN" scip . --output "$SCIP_RAW" "${EXTRA_ARGS[@]}"
else
  "$RA_BIN" scip . --output "$SCIP_RAW"
fi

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

  local art_name="codeintel-rust.scip.gz"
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
