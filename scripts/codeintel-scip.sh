#!/usr/bin/env bash
# First-party reusable automation: //gitslice/automations/codeintel-scip
# (also shared by //gitslice/automations/codeintel-scip-ts)
#
# Generates a Sourcegraph SCIP code intelligence index (Go, TypeScript/JS,
# Python, Rust, or custom command) and uploads it to Gitslice CodeIntelService
# with ZERO user-configured API tokens or folder secrets via the automatic
# per-run automation bridge (GITSLICE_BRIDGE_URL / gs-auto).
#
# When invoked outside a Gitslice automation run (no bridge / gs-auto present),
# falls back to `gs codeintel upload` using GS_CODEINTEL_TOKEN (exiting 0
# gracefully if unset, never printing the secret).
set -euo pipefail

INDEXER="${INPUT_INDEXER:-go}"
SLICE="${INPUT_SLICE:-}"
WORKDIR="${INPUT_WORKDIR:-.}"
PATH_PREFIX="${INPUT_PATH_PREFIX:-}"
SCIP_ARGS="${INPUT_SCIP_ARGS:-}"
CUSTOM_CMD="${INPUT_COMMAND:-}"
INSTALL_CMD="${INPUT_INSTALL_COMMAND:-}"
SCIP_FILE="${INPUT_SCIP_FILE:-index.scip}"
INDEXER_VERSION="${INPUT_INDEXER_VERSION:-auto}"
SERVER_ADDR="${INPUT_SERVER_ADDR:-api.gitslice.io:443}"
GS_BIN_INPUT="${INPUT_GS_BIN:-}"
WORKSPACE_MODE="${INPUT_WORKSPACE_MODE:-auto}"
NODE_HEAP_MB="${INPUT_NODE_HEAP_MB:-${CODEINTEL_NODE_HEAP_MB:-}}"
MAX_DELTA_PACKAGES="${INPUT_MAX_DELTA_PACKAGES:-${CODEINTEL_MAX_DELTA_PACKAGES:-6}}"
FORCE_FULL=0
case "${INPUT_FULL_INDEX:-${CODEINTEL_FULL_INDEX:-0}}" in
  1|true|TRUE|yes|YES) FORCE_FULL=1 ;;
esac
EXCLUDE_TESTS=0
case "${INPUT_EXCLUDE_TESTS:-${CODEINTEL_EXCLUDE_TESTS:-0}}" in
  1|true|TRUE|yes|YES) EXCLUDE_TESTS=1 ;;
esac

case "$INDEXER" in
  go|typescript|python|rust|custom) ;;
  *)
    echo "unsupported indexer: $INDEXER (expected go, typescript, python, rust, or custom)" >&2
    exit 2
    ;;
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

if [[ "$SCIP_FILE" = /* || "$SCIP_FILE" == *".."* || -z "$SCIP_FILE" ]]; then
  echo "scip_file must be a non-empty relative path (got: $SCIP_FILE)" >&2
  exit 2
fi

if [[ ! "$INDEXER_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$ ]]; then
  echo "invalid indexer_version: $INDEXER_VERSION" >&2
  exit 2
fi

if [ -n "$NODE_HEAP_MB" ] && [[ ! "$NODE_HEAP_MB" =~ ^[1-9][0-9]{2,4}$ ]]; then
  echo "invalid node_heap_mb: $NODE_HEAP_MB (expected integer MiB between 100 and 99999)" >&2
  exit 2
fi

if [ "$INDEXER" = "custom" ] && [ -z "$CUSTOM_CMD" ]; then
  echo "command input is required when indexer is 'custom'" >&2
  exit 2
fi

# Determine upload transport early so we can gracefully skip outside Gitslice
# when neither the run bridge nor GS_CODEINTEL_TOKEN is configured.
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

TMP_DIR="$(mktemp -d)"
GENERATED_CFGS=()
cleanup_temp() {
  for f in "${GENERATED_CFGS[@]:-}"; do
    [ -n "$f" ] && rm -f "$f"
  done
  rm -rf "$TMP_DIR"
}
trap cleanup_temp EXIT
mkdir -p "$TMP_DIR/bin"

set_output() {
  local key="$1" val="$2"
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
  local raw="$1"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$raw" | jq -sRr @uri
  elif command -v node >/dev/null 2>&1; then
    node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$raw"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import sys,urllib.parse; sys.stdout.write(urllib.parse.quote(sys.argv[1], safe=""))' "$raw"
  else
    printf '%s' "$raw"
  fi
}

# Parse optional extra SCIP indexer arguments without eval.
EXTRA_ARGS=()
if [ -n "$SCIP_ARGS" ]; then
  read -r -a EXTRA_ARGS <<< "$SCIP_ARGS"
fi

# Resolve absolute destination path for the generated SCIP index.
WORK_ABS="$(cd "$WORKDIR" && pwd)"
SCIP_OUT="$TMP_DIR/index.scip"
if [ "$INDEXER" = "custom" ]; then
  SCIP_OUT="$WORK_ABS/$SCIP_FILE"
fi

cd "$WORK_ABS"

run_npm_with_retry() {
  local label="$1"
  shift
  local max_attempts="${CODEINTEL_NPM_DOWNLOAD_ATTEMPTS:-3}"
  local -a retry_delays=(2 5)
  if [ -n "${CODEINTEL_NPM_DOWNLOAD_RETRY_DELAYS:-}" ]; then
    read -r -a retry_delays <<< "$CODEINTEL_NPM_DOWNLOAD_RETRY_DELAYS"
  fi
  local attempt=1
  local err_file="$TMP_DIR/npm-download.err"
  local transient_re='FETCH_ERROR|invalid json response body|EINTEGRITY|Z_DATA_ERROR|ERR_PNPM_TARBALL_INTEGRITY|ECONNRESET|ETIMEDOUT|EAI_AGAIN|ECONNREFUSED|ERR_SOCKET_TIMEOUT|socket hang up|502 Bad Gateway|503 Service Unavailable|504 Gateway Timeout|429 Too Many Requests'
  local corrupt_re='FETCH_ERROR|invalid json response body|EINTEGRITY|Z_DATA_ERROR|ERR_PNPM_TARBALL_INTEGRITY'
  while true; do
    : > "$err_file"
    local rc=0
    "$@" 2>"$err_file" || rc=$?
    if [ -s "$err_file" ]; then
      cat "$err_file" >&2
    fi
    if [ "$rc" -eq 0 ]; then
      return 0
    fi
    if [ "$attempt" -ge "$max_attempts" ] || ! grep -Eq "$transient_re" "$err_file"; then
      return "$rc"
    fi
    if grep -Eq "$corrupt_re" "$err_file" && command -v npm >/dev/null 2>&1; then
      echo "== ${label} hit corrupted/truncated registry response; cleaning npm cache before retry" >&2
      npm cache clean --force >/dev/null 2>&1 || true
    fi
    local delay_idx=$((attempt - 1))
    local delay="${retry_delays[$delay_idx]:-5}"
    echo "== ${label} failed transiently (attempt ${attempt}/${max_attempts}, exit ${rc}); retrying in ${delay}s" >&2
    if [ "$delay" -gt 0 ]; then
      sleep "$delay"
    fi
    attempt=$((attempt + 1))
  done
}

emit_index_outputs_from_json() {
  local raw_json="$1"
  if [ -z "$raw_json" ]; then
    return 0
  fi
  local id="" slice="" commit="" idx_name="" docs="" syms="" occs=""
  if command -v jq >/dev/null 2>&1; then
    local obj
    obj="$(printf '%s' "$raw_json" | jq -c '.codeintel // .' 2>/dev/null || true)"
    if [ -z "$obj" ] || [ "$obj" = "null" ]; then
      return 0
    fi
    id="$(printf '%s' "$obj" | jq -r '.id // empty' 2>/dev/null || true)"
    slice="$(printf '%s' "$obj" | jq -r '.slice // empty' 2>/dev/null || true)"
    commit="$(printf '%s' "$obj" | jq -r '.commit_id // empty' 2>/dev/null || true)"
    idx_name="$(printf '%s' "$obj" | jq -r '.indexer_name // empty' 2>/dev/null || true)"
    docs="$(printf '%s' "$obj" | jq -r 'if .document_count != null then (.document_count | tostring) else empty end' 2>/dev/null || true)"
    syms="$(printf '%s' "$obj" | jq -r 'if .symbol_count != null then (.symbol_count | tostring) else empty end' 2>/dev/null || true)"
    occs="$(printf '%s' "$obj" | jq -r 'if .occurrence_count != null then (.occurrence_count | tostring) else empty end' 2>/dev/null || true)"
  elif command -v node >/dev/null 2>&1; then
    local parsed
    parsed="$(node -e '
      try {
        const d = JSON.parse(process.argv[1]);
        const o = (d && typeof d.codeintel === "object" && d.codeintel) ? d.codeintel : d;
        if (!o || typeof o !== "object") process.exit(0);
        for (const k of ["id","slice","commit_id","indexer_name","document_count","symbol_count","occurrence_count"]) {
          console.log(o[k] == null ? "" : String(o[k]));
        }
      } catch {}
    ' "$raw_json" 2>/dev/null || true)"
    [ -z "$parsed" ] && return 0
    {
      IFS= read -r id || true
      IFS= read -r slice || true
      IFS= read -r commit || true
      IFS= read -r idx_name || true
      IFS= read -r docs || true
      IFS= read -r syms || true
      IFS= read -r occs || true
    } <<< "$parsed"
  else
    return 0
  fi

  set_output index_id "$id"
  set_output slice "$slice"
  set_output commit_id "$commit"
  set_output indexer_name "$idx_name"
  set_output document_count "$docs"
  set_output symbol_count "$syms"
  set_output occurrence_count "$occs"

  if [ -n "$id" ]; then
    echo "uploaded SCIP index ${id} for ${slice:-${SLICE:-slice}} @ ${commit:0:19} (${docs:-0} files, ${syms:-0} symbols, ${occs:-0} occurrences, indexer=${idx_name:-$INDEXER})"
  fi
}

upload_delta_via_bridge() {
  local base_id="$1"
  local indexer_name="$2"
  local upload_file="$3"
  shift 3
  local -a del_paths=("$@")

  local q="?base_index_id=$(url_encode "$base_id")&indexer=$(url_encode "$indexer_name")"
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
  echo "delta SCIP upload failed (HTTP ${http_code}): $(cat "$body_file")" >&2
  return 1
}

# For TypeScript monorepos (pnpm-workspace.yaml or package.json#workspaces),
# plan incremental delta vs full rebuild BEFORE install_command so noop and
# delete-only commits finish in seconds without reinstalling node_modules.
TS_IS_MONOREPO=0
TS_PLAN_MODE="full"
TS_PLAN_REASON="default full index"
TS_PLAN_BASE_INDEX_ID=""
TS_PLAN_TARGET_DIRS=()
TS_PLAN_DELETE_PATHS=()
TS_ALL_WORKSPACE_DIRS=()

if [ "$INDEXER" = "typescript" ] && [ "$WORKSPACE_MODE" != "single" ] && command -v node >/dev/null 2>&1; then
  TS_WS_DISCOVERY="$TMP_DIR/ts-workspaces.json"
  node - "$WORKSPACE_MODE" > "$TS_WS_DISCOVERY" <<'NODE'
const fs = require("fs");
const path = require("path");

const mode = process.argv[2] || "auto";

function parsePnpmWorkspaceGlobs(file) {
  const lines = fs.readFileSync(file, "utf8").split(/\r?\n/);
  const out = [];
  let inPackages = false;
  for (const raw of lines) {
    const line = raw.replace(/#.*$/, "");
    if (/^\s*packages\s*:\s*$/.test(line)) {
      inPackages = true;
      continue;
    }
    if (inPackages) {
      if (/^\S/.test(line) && line.trim() !== "") {
        inPackages = false;
        continue;
      }
      const m = line.match(/^\s*-\s*["']?([^"'\s]+)["']?\s*$/);
      if (m && !m[1].startsWith("!")) out.push(m[1]);
    }
  }
  return out;
}

let globs = [];
if (fs.existsSync("pnpm-workspace.yaml")) {
  globs = parsePnpmWorkspaceGlobs("pnpm-workspace.yaml");
} else if (fs.existsSync("package.json")) {
  try {
    const pkg = JSON.parse(fs.readFileSync("package.json", "utf8"));
    if (Array.isArray(pkg.workspaces)) {
      globs = pkg.workspaces.filter((g) => typeof g === "string" && !g.startsWith("!"));
    } else if (pkg.workspaces && Array.isArray(pkg.workspaces.packages)) {
      globs = pkg.workspaces.packages.filter((g) => typeof g === "string" && !g.startsWith("!"));
    }
  } catch {}
}

function expandWorkspaceGlob(pattern) {
  const clean = pattern.replace(/^\.\//, "").replace(/\/+$/, "");
  if (!clean || clean.includes("..")) return [];
  if (!clean.includes("*")) {
    return fs.existsSync(clean) && fs.statSync(clean).isDirectory() ? [clean] : [];
  }
  const parts = clean.split("/");
  let dirs = ["."];
  for (const part of parts) {
    const next = [];
    for (const d of dirs) {
      if (part === "*") {
        let entries = [];
        try { entries = fs.readdirSync(d, { withFileTypes: true }); } catch {}
        for (const e of entries) {
          if (e.isDirectory() && e.name !== "node_modules" && !e.name.startsWith(".")) {
            next.push(d === "." ? e.name : path.posix.join(d, e.name));
          }
        }
      } else if (part === "**") {
        // Bounded 2-level search for ** workspace patterns.
        const walk = (base, depth) => {
          next.push(base);
          if (depth >= 2) return;
          let entries = [];
          try { entries = fs.readdirSync(base, { withFileTypes: true }); } catch {}
          for (const e of entries) {
            if (e.isDirectory() && e.name !== "node_modules" && !e.name.startsWith(".")) {
              walk(base === "." ? e.name : path.posix.join(base, e.name), depth + 1);
            }
          }
        };
        walk(d, 0);
      } else {
        const cand = d === "." ? part : path.posix.join(d, part);
        if (fs.existsSync(cand) && fs.statSync(cand).isDirectory()) next.push(cand);
      }
    }
    dirs = next;
  }
  return dirs;
}

const seen = new Set();
const wsDirs = [];
for (const g of globs) {
  for (const d of expandWorkspaceGlob(g)) {
    if (seen.has(d)) continue;
    if (fs.existsSync(path.join(d, "tsconfig.json"))) {
      seen.add(d);
      wsDirs.push(d);
    }
  }
}
wsDirs.sort();
const isMonorepo = mode === "monorepo" ? wsDirs.length > 0 : (globs.length > 0 && wsDirs.length > 0);
process.stdout.write(JSON.stringify({ is_monorepo: isMonorepo, workspace_dirs: wsDirs }) + "\n");
NODE

  if [ "$(node -e 'console.log(require(process.argv[1]).is_monorepo ? "1" : "0")' "$TS_WS_DISCOVERY")" = "1" ]; then
    TS_IS_MONOREPO=1
    while IFS= read -r d; do
      [ -n "$d" ] && TS_ALL_WORKSPACE_DIRS+=("$d")
    done < <(node -e 'for (const d of require(process.argv[1]).workspace_dirs) console.log(d);' "$TS_WS_DISCOVERY")

    TS_DIFF_PREFIX="$PATH_PREFIX"
    if [ -z "$TS_DIFF_PREFIX" ] && [ -n "${GITSLICE_FOLDER:-}" ]; then
      TS_DIFF_PREFIX="$(node -e '
        const parts = (process.argv[1] || "").replace(/^\/+|\/+$/g, "").split("/").filter(Boolean);
        const wd = (process.argv[2] || "").replace(/^\.\/+|\/+$/g, "");
        let rel = parts.length > 2 ? parts.slice(2).join("/") : "";
        if (wd && wd !== ".") rel = rel ? (rel + "/" + wd) : wd;
        process.stdout.write(rel);
      ' "${GITSLICE_FOLDER}" "$WORKDIR")"
    fi

    LATEST_JSON_FILE="$TMP_DIR/latest-codeintel.json"
    if [ -n "${CODEINTEL_LATEST_JSON_FILE:-}" ] && [ -f "${CODEINTEL_LATEST_JSON_FILE}" ]; then
      cp "${CODEINTEL_LATEST_JSON_FILE}" "$LATEST_JSON_FILE"
    elif [ "$FORCE_FULL" -eq 0 ] && [ "$DRY_RUN" != "1" ] && [ -n "$BRIDGE_URL" ] && command -v curl >/dev/null 2>&1; then
      latest_q="?indexer=$(url_encode "scip-typescript")"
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
        TS_PLAN_REASON="latest index endpoint returned HTTP ${latest_code}; falling back to full index"
      fi
    elif [ "$FORCE_FULL" -eq 1 ]; then
      TS_PLAN_REASON="full_index requested"
    fi

    if [ "$FORCE_FULL" -eq 0 ] && [ -s "$LATEST_JSON_FILE" ]; then
      TS_PLAN_OUT="$TMP_DIR/ts-plan.json"
      node - "$LATEST_JSON_FILE" "$TS_WS_DISCOVERY" "$MAX_DELTA_PACKAGES" "$TS_DIFF_PREFIX" > "$TS_PLAN_OUT" <<'NODE'
const fs = require("fs");
const path = require("path");

const latestPath = process.argv[2];
const wsDirs = require(process.argv[3]).workspace_dirs || [];
const maxDelta = Math.max(1, parseInt(process.argv[4] || "6", 10) || 6);
const diffPrefix = (process.argv[5] || "").replace(/^\/+|\/+$/g, "");

function emit(plan) {
  process.stdout.write(JSON.stringify(plan) + "\n");
  process.exit(0);
}

let payload;
try {
  payload = JSON.parse(fs.readFileSync(latestPath, "utf8"));
} catch {
  emit({ mode: "full", reason: "could not parse latest index JSON" });
}

const baseIndex = payload && typeof payload === "object" ? payload.index : null;
if (!payload || typeof payload !== "object" || payload.found === false || !baseIndex || typeof baseIndex !== "object" || !baseIndex.id) {
  emit({ mode: "full", reason: "no previous SCIP index for TypeScript workspace" });
}
const diffObj = payload.diff && typeof payload.diff === "object" ? payload.diff : null;
const baseCommit = String(baseIndex.commit_id || (diffObj && diffObj.base_commit_id) || "").trim();
const targetCommit = String((diffObj && diffObj.head_commit_id) || payload.target_commit_id || "").trim();
if (baseCommit && targetCommit && baseCommit === targetCommit) {
  emit({ mode: "noop", reason: `index ${baseIndex.id} already covers ${targetCommit.slice(0, 12)}` });
}
if (diffObj) {
  if (diffObj.truncated) {
    emit({ mode: "full", reason: "server diff truncated; falling back to full index" });
  }
  if (!Array.isArray(diffObj.changed_paths) || !Array.isArray(diffObj.deleted_paths)) {
    emit({ mode: "full", reason: "server did not return changed/deleted path diff" });
  }
} else {
  if (!payload.diff_available || !Array.isArray(payload.changed_paths) || !Array.isArray(payload.deleted_paths)) {
    emit({ mode: "full", reason: "server did not return changed/deleted path diff" });
  }
  if (payload.truncated) {
    emit({ mode: "full", reason: "server diff truncated; falling back to full index" });
  }
}

const changedPaths = diffObj ? diffObj.changed_paths : payload.changed_paths;
const deletedPaths = diffObj ? diffObj.deleted_paths : payload.deleted_paths;
const apiChangedRaw = diffObj ? diffObj.api_changed_paths : payload.api_changed_paths;
const apiUnchangedRaw = diffObj ? diffObj.api_unchanged_paths : payload.api_unchanged_paths;
const hasEarlyCutoff = Array.isArray(apiChangedRaw) && Array.isArray(apiUnchangedRaw);

const nameToDir = new Map();
const pkgDeps = new Map();
for (const dir of wsDirs) {
  const pkgPath = path.join(dir, "package.json");
  if (!fs.existsSync(pkgPath)) continue;
  try {
    const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8"));
    if (pkg.name) nameToDir.set(pkg.name, dir);
    const deps = new Set([
      ...Object.keys(pkg.dependencies || {}),
      ...Object.keys(pkg.devDependencies || {}),
      ...Object.keys(pkg.peerDependencies || {}),
    ]);
    pkgDeps.set(dir, deps);
  } catch {}
}

const reverseDeps = new Map();
for (const dir of wsDirs) reverseDeps.set(dir, new Set());
for (const [dir, deps] of pkgDeps.entries()) {
  for (const depName of deps) {
    const targetDir = nameToDir.get(depName);
    if (targetDir && targetDir !== dir) {
      reverseDeps.get(targetDir).add(dir);
    }
  }
}

const sortedDirs = [...wsDirs].sort((a, b) => b.length - a.length);
function stripPrefix(raw) {
  const p = String(raw || "").replace(/^\/+/, "");
  if (!diffPrefix) return p;
  if (p === diffPrefix) return "";
  if (p.startsWith(diffPrefix + "/")) return p.slice(diffPrefix.length + 1);
  return null;
}
function isRootConfig(rel) {
  return (
    rel === "package.json" ||
    rel === "pnpm-lock.yaml" ||
    rel === "pnpm-workspace.yaml" ||
    rel === "package-lock.json" ||
    rel === "yarn.lock" ||
    /^tsconfig[^/]*\.json$/.test(rel)
  );
}
function isCodeExt(rel) {
  return /\.(ts|tsx|mts|cts|js|jsx|mjs|cjs)$/i.test(rel);
}
function isRelevant(rel) {
  return isCodeExt(rel) || /(^|\/)(package\.json|tsconfig[^/]*\.json)$/i.test(rel);
}
function findOwner(rel) {
  for (const dir of sortedDirs) {
    if (rel === dir || rel.startsWith(dir + "/")) return dir;
  }
  return null;
}

const apiChangedSet = new Set();
const apiUnchangedSet = new Set();
if (hasEarlyCutoff) {
  for (const raw of apiChangedRaw) {
    const rel = stripPrefix(raw);
    if (rel !== null && rel) apiChangedSet.add(rel);
  }
  for (const raw of apiUnchangedRaw) {
    const rel = stripPrefix(raw);
    if (rel !== null && rel) apiUnchangedSet.add(rel);
  }
}

const dirty = new Set();
const expandDirty = new Set();
const deletedCodeOwners = new Set();
const deleteList = [];

for (const raw of changedPaths) {
  const rel = stripPrefix(raw);
  if (rel === null || !rel) continue;
  if (isRootConfig(rel)) emit({ mode: "full", reason: `root workspace config changed: ${rel}` });
  if (!isRelevant(rel)) continue;
  const owner = findOwner(rel);
  if (!owner) emit({ mode: "full", reason: `unmapped TypeScript file changed: ${rel}` });
  dirty.add(owner);
  const isApiUnchanged = hasEarlyCutoff && isCodeExt(rel) && apiUnchangedSet.has(rel) && !apiChangedSet.has(rel);
  if (!isApiUnchanged) {
    expandDirty.add(owner);
  }
}

for (const raw of deletedPaths) {
  const rel = stripPrefix(raw);
  if (rel === null || !rel) continue;
  if (isRootConfig(rel)) emit({ mode: "full", reason: `root workspace config deleted: ${rel}` });
  if (isCodeExt(rel)) {
    deleteList.push(rel);
    const owner = findOwner(rel);
    if (owner) deletedCodeOwners.add(owner);
  } else if (isRelevant(rel)) {
    const owner = findOwner(rel);
    if (owner) {
      dirty.add(owner);
      expandDirty.add(owner);
    }
  }
}

if (dirty.size === 0 && deleteList.length === 0) {
  emit({ mode: "noop", reason: "no TypeScript workspace files changed since base index" });
}
if (dirty.size === 0 && deleteList.length > 0) {
  emit({
    mode: "delete_only",
    base_index_id: baseIndex.id,
    delete_paths: [...new Set(deleteList)].sort(),
    reason: `deleting ${new Set(deleteList).size} removed file(s) from base index ${baseIndex.id}`,
  });
}

for (const owner of deletedCodeOwners) {
  dirty.add(owner);
  expandDirty.add(owner);
}

const affected = new Set(dirty);
const queue = Array.from(expandDirty);
while (queue.length > 0) {
  const cur = queue.shift();
  for (const dep of reverseDeps.get(cur) || []) {
    if (!affected.has(dep)) {
      affected.add(dep);
      queue.push(dep);
    }
  }
}

let skippedDependents = 0;
if (hasEarlyCutoff && expandDirty.size < dirty.size) {
  const withoutCutoff = new Set(dirty);
  const qAll = Array.from(dirty);
  while (qAll.length > 0) {
    const cur = qAll.shift();
    for (const dep of reverseDeps.get(cur) || []) {
      if (!withoutCutoff.has(dep)) {
        withoutCutoff.add(dep);
        qAll.push(dep);
      }
    }
  }
  for (const dep of withoutCutoff) {
    if (!affected.has(dep)) skippedDependents++;
  }
}

if (affected.size > maxDelta) {
  emit({ mode: "full", reason: `${affected.size} affected workspaces exceed delta threshold (${maxDelta})` });
}

const sortedAffected = Array.from(affected).sort();
let reason = `incremental delta on ${affected.size}/${wsDirs.length} workspace(s) (${sortedAffected.join(", ")}) atop ${baseIndex.id}`;
if (skippedDependents > 0) {
  reason += `; ${dirty.size} changed package(s), early-cutoff skipped ${skippedDependents} downstream dependent(s)`;
}

emit({
  mode: "delta",
  base_index_id: baseIndex.id,
  target_dirs: sortedAffected,
  delete_paths: [...new Set(deleteList)].sort(),
  reason,
});
NODE

      TS_PLAN_MODE="$(node -e 'console.log(require(process.argv[1]).mode || "full")' "$TS_PLAN_OUT")"
      TS_PLAN_REASON="$(node -e 'console.log(require(process.argv[1]).reason || "")' "$TS_PLAN_OUT")"
      TS_PLAN_BASE_INDEX_ID="$(node -e 'console.log(require(process.argv[1]).base_index_id || "")' "$TS_PLAN_OUT")"
      while IFS= read -r d; do
        [ -n "$d" ] && TS_PLAN_TARGET_DIRS+=("$d")
      done < <(node -e 'for (const d of (require(process.argv[1]).target_dirs || [])) console.log(d);' "$TS_PLAN_OUT")
      while IFS= read -r p; do
        [ -n "$p" ] && TS_PLAN_DELETE_PATHS+=("$p")
      done < <(node -e 'for (const p of (require(process.argv[1]).delete_paths || [])) console.log(p);' "$TS_PLAN_OUT")
    fi

    echo "== codeintel plan: mode=${TS_PLAN_MODE} (${TS_PLAN_REASON})"

    if [ "$TS_PLAN_MODE" = "noop" ]; then
      set_output mode noop
      exit 0
    fi

    if [ "$TS_PLAN_MODE" = "delete_only" ] && [ "$DRY_RUN" != "1" ] && [ -n "$BRIDGE_URL" ]; then
      echo "== uploading delete-only SCIP delta (${#TS_PLAN_DELETE_PATHS[@]} deleted paths) via Gitslice run bridge"
      rc=0
      upload_delta_via_bridge "$TS_PLAN_BASE_INDEX_ID" "scip-typescript" "" "${TS_PLAN_DELETE_PATHS[@]}" || rc=$?
      if [ "$rc" -eq 0 ]; then
        set_output mode delete_only
        exit 0
      elif [ "$rc" -ne 2 ]; then
        exit "$rc"
      fi
      TS_PLAN_MODE="full"
      TS_PLAN_BASE_INDEX_ID=""
      TS_PLAN_TARGET_DIRS=()
      TS_PLAN_DELETE_PATHS=()
    fi
  fi
fi

if [ -n "$INSTALL_CMD" ] && [ "$INSTALL_CMD" != "none" ]; then
  echo "+ $INSTALL_CMD"
  run_npm_with_retry "install_command" \
    env \
      NPM_CONFIG_AUDIT="${NPM_CONFIG_AUDIT:-false}" \
      NPM_CONFIG_FUND="${NPM_CONFIG_FUND:-false}" \
      NPM_CONFIG_FETCH_RETRIES="${NPM_CONFIG_FETCH_RETRIES:-5}" \
      bash -euo pipefail -c "$INSTALL_CMD"
fi

RESOLVED_INDEXER_NAME=""
case "$INDEXER" in
  go)
    if ! command -v go >/dev/null 2>&1; then
      echo "go toolchain not found in PATH (use //gitslice/automations/codeintel-scip with runtime: go)" >&2
      exit 1
    fi
    RESOLVED_INDEXER_NAME="scip-go"
    # Upstream moved scip-go from github.com/sourcegraph/scip-go (v0.1.x,
    # Go 1.24+) to github.com/scip-code/scip-go (v0.2.x, Go 1.25+/1.26+).
    # Resolving github.com/sourcegraph/scip-go@latest hits v0.2.x, which both
    # triggers a Go 1.26 toolchain download on Go 1.24 containers and fails
    # module-path validation. Pick the matching module path and compatible
    # version automatically.
    GO_SCIP_PKG=""
    GO_SCIP_VER="$INDEXER_VERSION"
    GO_INSTALL_TOOLCHAIN="${GOTOOLCHAIN:-}"
    if [ "$GO_SCIP_VER" = "auto" ] || [ "$GO_SCIP_VER" = "latest" ]; then
      GO_VER_RAW="$(go env GOVERSION 2>/dev/null || go version 2>/dev/null || true)"
      GO_MINOR="$(printf '%s' "$GO_VER_RAW" | sed -nE 's/.*go1\.([0-9]+).*/\1/p' | head -n 1)"
      if [ -n "$GO_MINOR" ] && [ "$GO_MINOR" -lt 26 ]; then
        GO_SCIP_PKG="github.com/sourcegraph/scip-go/cmd/scip-go"
        GO_SCIP_VER="v0.1.26"
        GO_INSTALL_TOOLCHAIN="${GO_INSTALL_TOOLCHAIN:-local}"
      else
        GO_SCIP_PKG="github.com/scip-code/scip-go/cmd/scip-go"
        if [ "$GO_SCIP_VER" = "auto" ]; then
          GO_SCIP_VER="v0.2.10"
        fi
      fi
    elif [[ "$GO_SCIP_VER" == v0.1.* || "$GO_SCIP_VER" == v0.0.* ]]; then
      GO_SCIP_PKG="github.com/sourcegraph/scip-go/cmd/scip-go"
    else
      GO_SCIP_PKG="github.com/scip-code/scip-go/cmd/scip-go"
    fi
    run_go_download_with_retry() {
      local label="$1"
      shift
      local max_attempts="${CODEINTEL_GO_DOWNLOAD_ATTEMPTS:-3}"
      local -a retry_delays=(2 5)
      if [ -n "${CODEINTEL_GO_DOWNLOAD_RETRY_DELAYS:-}" ]; then
        read -r -a retry_delays <<< "$CODEINTEL_GO_DOWNLOAD_RETRY_DELAYS"
      fi
      local attempt=1
      local err_file="$TMP_DIR/go-download.err"
      while true; do
        : > "$err_file"
        local rc=0
        if [ "$attempt" -eq 1 ]; then
          "$@" 2>"$err_file" || rc=$?
        else
          local retry_godebug="${GODEBUG:-}"
          case ",${retry_godebug}," in
            *,http2client=*) ;;
            *) retry_godebug="${retry_godebug:+${retry_godebug},}http2client=0" ;;
          esac
          local retry_goproxy="${GOPROXY:-https://proxy.golang.org,direct}"
          GODEBUG="$retry_godebug" GOPROXY="$retry_goproxy" "$@" 2>"$err_file" || rc=$?
        fi
        if [ -s "$err_file" ]; then
          cat "$err_file" >&2
        fi
        if [ "$rc" -eq 0 ]; then
          return 0
        fi
        if [ "$attempt" -ge "$max_attempts" ]; then
          return "$rc"
        fi
        if grep -Eq 'flate: corrupt input|zip: not a valid zip file' "$err_file"; then
          echo "== ${label} hit corrupted archive; cleaning Go module cache before retry" >&2
          go clean -modcache >/dev/null 2>&1 || true
        fi
        local delay_idx=$((attempt - 1))
        local delay="${retry_delays[$delay_idx]:-5}"
        echo "== ${label} failed (attempt ${attempt}/${max_attempts}, exit ${rc}); retrying in ${delay}s with HTTP/1.1 (GODEBUG=http2client=0)" >&2
        if [ "$delay" -gt 0 ]; then
          sleep "$delay"
        fi
        attempt=$((attempt + 1))
      done
    }

    echo "== installing ${GO_SCIP_PKG}@${GO_SCIP_VER}"
    if [ -n "$GO_INSTALL_TOOLCHAIN" ]; then
      run_go_download_with_retry "go install ${GO_SCIP_PKG}@${GO_SCIP_VER}" \
        env GOBIN="$TMP_DIR/bin" GOTOOLCHAIN="$GO_INSTALL_TOOLCHAIN" go install "${GO_SCIP_PKG}@${GO_SCIP_VER}"
    else
      run_go_download_with_retry "go install ${GO_SCIP_PKG}@${GO_SCIP_VER}" \
        env GOBIN="$TMP_DIR/bin" go install "${GO_SCIP_PKG}@${GO_SCIP_VER}"
    fi

    write_scip_merge_go() {
      [ -f "$TMP_DIR/scip_merge.go" ] && return 0
      cat > "$TMP_DIR/scip_merge.go" <<'GOMERGE'
package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path"
	"strings"
)

func main() {
	listWork := flag.Bool("list-gowork", false, "parse go work edit -json from stdin")
	outPath := flag.String("out", "", "output merged .scip path")
	flag.Parse()

	if *listWork {
		var w struct {
			Use []struct {
				DiskPath string `json:"DiskPath"`
			} `json:"Use"`
		}
		if err := json.NewDecoder(os.Stdin).Decode(&w); err != nil {
			fmt.Fprintf(os.Stderr, "parse go.work json: %v\n", err)
			os.Exit(1)
		}
		for _, u := range w.Use {
			p := strings.TrimSpace(u.DiskPath)
			if p != "" {
				fmt.Println(p)
			}
		}
		return
	}

	if *outPath == "" {
		fmt.Fprintln(os.Stderr, "-out is required")
		os.Exit(2)
	}
	var out bytes.Buffer
	wroteMeta := false
	for _, arg := range flag.Args() {
		idx := strings.IndexByte(arg, '=')
		if idx < 0 {
			fmt.Fprintf(os.Stderr, "invalid input spec (expected prefix=path): %q\n", arg)
			os.Exit(2)
		}
		prefix := strings.Trim(strings.ReplaceAll(arg[:idx], "\\", "/"), "/")
		if prefix == "." {
			prefix = ""
		}
		raw, err := os.ReadFile(arg[idx+1:])
		if err != nil {
			fmt.Fprintf(os.Stderr, "read %s: %v\n", arg[idx+1:], err)
			os.Exit(1)
		}
		if err := appendSCIP(&out, raw, prefix, &wroteMeta); err != nil {
			fmt.Fprintf(os.Stderr, "merge %s: %v\n", arg[idx+1:], err)
			os.Exit(1)
		}
	}
	if err := os.WriteFile(*outPath, out.Bytes(), 0o644); err != nil {
		fmt.Fprintf(os.Stderr, "write %s: %v\n", *outPath, err)
		os.Exit(1)
	}
}

func appendSCIP(out *bytes.Buffer, b []byte, prefix string, wroteMeta *bool) error {
	for i := 0; i < len(b); {
		fieldStart := i
		tag, n := binary.Uvarint(b[i:])
		if n <= 0 {
			return fmt.Errorf("invalid tag varint at %d", i)
		}
		i += n
		fn := tag >> 3
		wt := tag & 7
		valStart := i
		end, err := skipField(b, i, wt)
		if err != nil {
			return err
		}
		i = end
		switch fn {
		case 1: // metadata
			if !*wroteMeta {
				out.Write(b[fieldStart:end])
				*wroteMeta = true
			}
		case 2: // Document
			if wt != 2 {
				out.Write(b[fieldStart:end])
				continue
			}
			ln, m := binary.Uvarint(b[valStart:end])
			if m <= 0 || valStart+m+int(ln) != end {
				return fmt.Errorf("invalid document length")
			}
			rewritten, keep, err := rewriteDocument(b[valStart+m:end], prefix)
			if err != nil {
				return err
			}
			if !keep {
				continue
			}
			writeBytesField(out, 2, rewritten)
		default:
			out.Write(b[fieldStart:end])
		}
	}
	return nil
}

func rewriteDocument(doc []byte, prefix string) ([]byte, bool, error) {
	var out bytes.Buffer
	hasPath := false
	for i := 0; i < len(doc); {
		fieldStart := i
		tag, n := binary.Uvarint(doc[i:])
		if n <= 0 {
			return nil, false, fmt.Errorf("invalid doc tag at %d", i)
		}
		i += n
		fn := tag >> 3
		wt := tag & 7
		valStart := i
		end, err := skipField(doc, i, wt)
		if err != nil {
			return nil, false, err
		}
		i = end
		if fn == 1 && wt == 2 {
			ln, m := binary.Uvarint(doc[valStart:end])
			if m <= 0 || valStart+m+int(ln) != end {
				return nil, false, fmt.Errorf("invalid relative_path length")
			}
			rel := strings.ReplaceAll(string(doc[valStart+m:end]), "\\", "/")
			rel = strings.TrimPrefix(rel, "./")
			if rel == "" || strings.HasPrefix(rel, "/") {
				return nil, false, nil
			}
			for _, seg := range strings.Split(rel, "/") {
				if seg == ".." {
					return nil, false, nil
				}
			}
			if prefix != "" {
				rel = path.Join(prefix, rel)
			}
			writeBytesField(&out, 1, []byte(rel))
			hasPath = true
		} else {
			out.Write(doc[fieldStart:end])
		}
	}
	if !hasPath {
		return nil, false, nil
	}
	return out.Bytes(), true, nil
}

func skipField(b []byte, i int, wt uint64) (int, error) {
	switch wt {
	case 0:
		_, n := binary.Uvarint(b[i:])
		if n <= 0 {
			return 0, io.ErrUnexpectedEOF
		}
		return i + n, nil
	case 1:
		if i+8 > len(b) {
			return 0, io.ErrUnexpectedEOF
		}
		return i + 8, nil
	case 2:
		ln, n := binary.Uvarint(b[i:])
		if n <= 0 || i+n+int(ln) > len(b) {
			return 0, io.ErrUnexpectedEOF
		}
		return i + n + int(ln), nil
	case 5:
		if i+4 > len(b) {
			return 0, io.ErrUnexpectedEOF
		}
		return i + 4, nil
	default:
		return 0, fmt.Errorf("unsupported wire type %d", wt)
	}
}

func writeBytesField(out *bytes.Buffer, fieldNum uint64, payload []byte) {
	var buf [20]byte
	n := binary.PutUvarint(buf[:], (fieldNum<<3)|2)
	out.Write(buf[:n])
	n = binary.PutUvarint(buf[:], uint64(len(payload)))
	out.Write(buf[:n])
	out.Write(payload)
}
GOMERGE
    }

    GO_WORK_MODULES=()
    if [ -f "$WORK_ABS/go.work" ]; then
      write_scip_merge_go
      while IFS= read -r mod_rel; do
        [ -z "$mod_rel" ] && continue
        mod_rel="${mod_rel#./}"
        [ -z "$mod_rel" ] && mod_rel="."
        if [[ "$mod_rel" = /* || "$mod_rel" == *".."* ]]; then
          continue
        fi
        if [ -f "$WORK_ABS/$mod_rel/go.mod" ]; then
          GO_WORK_MODULES+=("$mod_rel")
        fi
      done < <(go work edit -json | (cd "$TMP_DIR" && GOWORK=off go run scip_merge.go -list-gowork))
    else
      while IFS= read -r mod_file; do
        [ -z "$mod_file" ] && continue
        mod_rel="$(dirname "$mod_file")"
        mod_rel="${mod_rel#./}"
        [ -z "$mod_rel" ] && mod_rel="."
        if [[ "$mod_rel" = /* || "$mod_rel" == *".."* ]]; then
          continue
        fi
        GO_WORK_MODULES+=("$mod_rel")
      done < <(
        find . \
          \( -name .git -o -name .gs -o -name vendor -o -name testdata -o -name node_modules -o -name target -o -name dist -o -name build \) -prune \
          -o -name go.mod -print | LC_ALL=C sort
      )
    fi

    if [ "${#GO_WORK_MODULES[@]}" -gt 1 ] || { [ "${#GO_WORK_MODULES[@]}" -eq 1 ] && [ "${GO_WORK_MODULES[0]}" != "." ]; }; then
      write_scip_merge_go
      echo "== detected ${#GO_WORK_MODULES[@]} Go modules: ${GO_WORK_MODULES[*]}"
      MERGE_ARGS=()
      mod_idx=0
      for mod_rel in "${GO_WORK_MODULES[@]}"; do
        mod_idx=$((mod_idx + 1))
        mod_scip="$TMP_DIR/mod-${mod_idx}.scip"
        echo "== indexing Go module ${mod_rel} with scip-go (GOWORK=off)"
        (
          cd "$WORK_ABS/$mod_rel"
          if [ -f go.mod ]; then
            run_go_download_with_retry "go mod download (${mod_rel})" env GOWORK=off go mod download
          fi
          GOWORK=off "$TMP_DIR/bin/scip-go" --output "$mod_scip" "${EXTRA_ARGS[@]}"
        )
        if [ -s "$mod_scip" ]; then
          prefix="$mod_rel"
          [ "$prefix" = "." ] && prefix=""
          MERGE_ARGS+=("${prefix}=${mod_scip}")
        fi
      done
      echo "== merging ${#MERGE_ARGS[@]} Go module SCIP indexes"
      (cd "$TMP_DIR" && GOWORK=off go run scip_merge.go -out "$SCIP_OUT" "${MERGE_ARGS[@]}")
    else
      echo "== indexing Go code with scip-go"
      if [ -f go.mod ]; then
        run_go_download_with_retry "go mod download" env GOWORK=off go mod download
      fi
      GOWORK=off "$TMP_DIR/bin/scip-go" --output "$SCIP_OUT" "${EXTRA_ARGS[@]}"
    fi
    ;;

  typescript)
    if ! command -v node >/dev/null 2>&1 || { ! command -v npm >/dev/null 2>&1 && ! command -v npx >/dev/null 2>&1; }; then
      echo "node/npm/npx not found in PATH (use //gitslice/automations/codeintel-scip-ts with runtime: node)" >&2
      exit 1
    fi
    RESOLVED_INDEXER_NAME="scip-typescript"
    TS_SCIP_VER="$INDEXER_VERSION"
    if [ "$TS_SCIP_VER" = "auto" ]; then
      TS_SCIP_VER="0.6.2"
    fi
    TS_ARGS=(index --output "$SCIP_OUT")
    if [ ! -f tsconfig.json ] && [ ! -f jsconfig.json ]; then
      TS_ARGS+=(--infer-tsconfig)
    fi
    resolve_scip_ts_entry() {
      local pkg_dir="$1/node_modules/@sourcegraph/scip-typescript"
      if [ -f "$pkg_dir/dist/src/main.js" ]; then
        echo "$pkg_dir/dist/src/main.js"
        return 0
      fi
      if [ -f "$pkg_dir/package.json" ]; then
        local rel
        rel="$(node -e 'const p=require(process.argv[1]); const b=typeof p.bin==="string"?p.bin:(p.bin&&p.bin["scip-typescript"]); if(b) console.log(b);' "$pkg_dir/package.json" 2>/dev/null || true)"
        if [ -n "$rel" ] && [ -f "$pkg_dir/$rel" ]; then
          echo "$pkg_dir/$rel"
          return 0
        fi
      fi
      return 1
    }
    TS_CACHE_DIR="${CODEINTEL_TS_CACHE_DIR:-}"
    if [ -z "$TS_CACHE_DIR" ]; then
      if [ -d "/home/runner/.cache/codeintel-scip-ts" ] && [ -w "/home/runner/.cache/codeintel-scip-ts" ]; then
        TS_CACHE_DIR="/home/runner/.cache/codeintel-scip-ts"
      elif [ "${HOME:-}" = "/home/runner" ] && [ -d "/home/runner" ] && [ -w "/home/runner" ]; then
        TS_CACHE_DIR="/home/runner/.cache/codeintel-scip-ts"
      fi
    fi
    TS_ENTRY=""
    if [ -n "$TS_CACHE_DIR" ] && command -v npm >/dev/null 2>&1; then
      mkdir -p "$TS_CACHE_DIR"
      TS_VER_FILE="$TS_CACHE_DIR/.version"
      CACHED_VER=""
      [ -f "$TS_VER_FILE" ] && CACHED_VER="$(cat "$TS_VER_FILE" 2>/dev/null || true)"
      TS_CANDIDATE="$(resolve_scip_ts_entry "$TS_CACHE_DIR" || true)"
      if [ -n "$TS_CANDIDATE" ] && [ -n "$CACHED_VER" ] && { [ "$CACHED_VER" = "$TS_SCIP_VER" ] || [ "$TS_SCIP_VER" = "latest" ]; }; then
        echo "== reusing cached @sourcegraph/scip-typescript@${CACHED_VER} from ${TS_CACHE_DIR}"
        TS_ENTRY="$TS_CANDIDATE"
      else
        echo "== installing @sourcegraph/scip-typescript@${TS_SCIP_VER} into ${TS_CACHE_DIR}"
        rm -rf "$TS_CACHE_DIR/node_modules" "$TS_CACHE_DIR/package.json" "$TS_CACHE_DIR/package-lock.json" "$TS_VER_FILE"
        run_npm_with_retry "npm install @sourcegraph/scip-typescript@${TS_SCIP_VER}" \
          env \
            NPM_CONFIG_LEGACY_PEER_DEPS=true \
            NPM_CONFIG_AUDIT=false \
            NPM_CONFIG_FUND=false \
            NPM_CONFIG_FETCH_RETRIES="${NPM_CONFIG_FETCH_RETRIES:-5}" \
            npm install --prefix "$TS_CACHE_DIR" --no-save --no-audit --no-fund --legacy-peer-deps "@sourcegraph/scip-typescript@${TS_SCIP_VER}"
        TS_CANDIDATE="$(resolve_scip_ts_entry "$TS_CACHE_DIR" || true)"
        if [ -n "$TS_CANDIDATE" ]; then
          printf '%s\n' "$TS_SCIP_VER" > "$TS_VER_FILE"
          TS_ENTRY="$TS_CANDIDATE"
        fi
      fi
    fi
    run_scip_ts_cmd() {
      local out_scip="$1"
      shift
      local -a cmd_args=("$@")
      local -a node_flags=()
      if [ -n "$NODE_HEAP_MB" ]; then
        node_flags=("--max-old-space-size=${NODE_HEAP_MB}")
      fi
      if [ -n "$TS_ENTRY" ]; then
        node "${node_flags[@]}" "$TS_ENTRY" index --output "$out_scip" "${cmd_args[@]}" "${EXTRA_ARGS[@]}"
      else
        local extra_node_opts="${NODE_OPTIONS:-}"
        if [ -n "$NODE_HEAP_MB" ]; then
          extra_node_opts="${extra_node_opts:+${extra_node_opts} }--max-old-space-size=${NODE_HEAP_MB}"
        fi
        run_npm_with_retry "npx @sourcegraph/scip-typescript@${TS_SCIP_VER}" \
          env \
            NODE_OPTIONS="$extra_node_opts" \
            NPM_CONFIG_LEGACY_PEER_DEPS=true \
            NPM_CONFIG_AUDIT=false \
            NPM_CONFIG_FUND=false \
            NPM_CONFIG_FETCH_RETRIES="${NPM_CONFIG_FETCH_RETRIES:-5}" \
            npx --yes "@sourcegraph/scip-typescript@${TS_SCIP_VER}" index --output "$out_scip" "${cmd_args[@]}" "${EXTRA_ARGS[@]}"
      fi
    }

    generate_monorepo_tsconfigs() {
      for f in "${GENERATED_CFGS[@]:-}"; do
        [ -n "$f" ] && rm -f "$f"
      done
      GENERATED_CFGS=()
      local -a dirs=("$@")
      local cfg_list="$TMP_DIR/monorepo-cfgs.txt"
      node - "$EXCLUDE_TESTS" "${dirs[@]}" > "$cfg_list" <<'NODE'
const fs = require("fs");
const path = require("path");

const excludeTests = process.argv[2] === "1";
const dirs = process.argv.slice(3).filter(Boolean);
const testGlobs = [
  "**/*.test.ts",
  "**/*.test.tsx",
  "**/*.spec.ts",
  "**/*.spec.tsx",
  "**/__tests__/**",
  "**/vitest.config.*",
  "**/jest.config.*",
];

for (const dir of dirs) {
  const basePath = path.join(dir, "tsconfig.json");
  if (!fs.existsSync(basePath)) continue;
  const outPath = path.join(dir, "tsconfig.codeintel.json");
  const cfg = {
    extends: "./tsconfig.json",
    compilerOptions: {
      noEmit: true,
      skipLibCheck: true,
    },
  };
  if (excludeTests) {
    cfg.exclude = ["node_modules", "dist", "build", ".next", ".turbo", ...testGlobs];
  }
  fs.writeFileSync(outPath, JSON.stringify(cfg, null, 2) + "\n", "utf8");
  console.log(outPath);
}
NODE
      while IFS= read -r cfg; do
        [ -n "$cfg" ] && GENERATED_CFGS+=("$cfg")
      done < "$cfg_list"
    }

    if [ "$TS_IS_MONOREPO" -eq 1 ]; then
      if [ "$TS_PLAN_MODE" = "delta" ] && [ "${#TS_PLAN_TARGET_DIRS[@]}" -gt 0 ]; then
        generate_monorepo_tsconfigs "${TS_PLAN_TARGET_DIRS[@]}"
        if [ "${#GENERATED_CFGS[@]}" -gt 0 ]; then
          rm -f "$SCIP_OUT"
          echo "== indexing ${#GENERATED_CFGS[@]} TypeScript workspace(s) (delta) with @sourcegraph/scip-typescript@${TS_SCIP_VER}"
          run_scip_ts_cmd "$SCIP_OUT" --no-global-caches --no-progress-bar "${GENERATED_CFGS[@]}"
          if [ ! -s "$SCIP_OUT" ]; then
            echo "SCIP index file was not generated or is empty: $SCIP_OUT" >&2
            exit 1
          fi
          DELTA_GZ="$TMP_DIR/codeintel-typescript-delta.scip.gz"
          gzip -c "$SCIP_OUT" > "$DELTA_GZ"
          if [ "$DRY_RUN" = "1" ]; then
            echo "== CODEINTEL_DRY_RUN=1 (delta); skipping upload"
            set_output mode delta
            exit 0
          fi
          if [ -n "$BRIDGE_URL" ] && command -v curl >/dev/null 2>&1; then
            echo "== uploading incremental SCIP delta atop ${TS_PLAN_BASE_INDEX_ID} via Gitslice run bridge"
            rc=0
            upload_delta_via_bridge "$TS_PLAN_BASE_INDEX_ID" "scip-typescript" "$DELTA_GZ" "${TS_PLAN_DELETE_PATHS[@]:-}" || rc=$?
            if [ "$rc" -eq 0 ]; then
              set_output mode delta
              exit 0
            elif [ "$rc" -ne 2 ]; then
              exit "$rc"
            fi
          fi
        fi
      fi

      generate_monorepo_tsconfigs "${TS_ALL_WORKSPACE_DIRS[@]}"
      if [ "${#GENERATED_CFGS[@]}" -eq 0 ]; then
        echo "no workspace tsconfig.json files found in monorepo" >&2
        exit 1
      fi
      rm -f "$SCIP_OUT"
      echo "== indexing ${#GENERATED_CFGS[@]} TypeScript workspace(s) (full) with @sourcegraph/scip-typescript@${TS_SCIP_VER}"
      run_scip_ts_cmd "$SCIP_OUT" --no-global-caches --no-progress-bar "${GENERATED_CFGS[@]}"
      set_output mode full
    else
      local_ts_args=()
      if [ ! -f tsconfig.json ] && [ ! -f jsconfig.json ]; then
        local_ts_args+=(--infer-tsconfig)
      fi
      if [ -n "$TS_ENTRY" ]; then
        echo "== indexing TypeScript/JavaScript with cached @sourcegraph/scip-typescript"
      else
        echo "== indexing TypeScript/JavaScript with @sourcegraph/scip-typescript@${TS_SCIP_VER}"
      fi
      run_scip_ts_cmd "$SCIP_OUT" "${local_ts_args[@]}"
    fi
    ;;

  python)
    if ! command -v npx >/dev/null 2>&1; then
      echo "npx/node not found in PATH (required to run @sourcegraph/scip-python)" >&2
      exit 1
    fi
    RESOLVED_INDEXER_NAME="scip-python"
    PY_SCIP_VER="$INDEXER_VERSION"
    if [ "$PY_SCIP_VER" = "auto" ]; then
      PY_SCIP_VER="latest"
    fi
    PY_ARGS=(index --output "$SCIP_OUT")
    echo "== indexing Python with @sourcegraph/scip-python@${PY_SCIP_VER}"
    run_npm_with_retry "npx @sourcegraph/scip-python@${PY_SCIP_VER}" \
      env \
        NPM_CONFIG_LEGACY_PEER_DEPS=true \
        NPM_CONFIG_AUDIT=false \
        NPM_CONFIG_FUND=false \
        NPM_CONFIG_FETCH_RETRIES="${NPM_CONFIG_FETCH_RETRIES:-5}" \
        npx --yes "@sourcegraph/scip-python@${PY_SCIP_VER}" "${PY_ARGS[@]}" "${EXTRA_ARGS[@]}"
    ;;

  rust)
    if ! command -v rust-analyzer >/dev/null 2>&1; then
      echo "rust-analyzer not found in PATH (install rust-analyzer or run inside a Rust container)" >&2
      exit 1
    fi
    RESOLVED_INDEXER_NAME="rust-analyzer"
    echo "== indexing Rust with rust-analyzer scip"
    rust-analyzer scip . --output "$SCIP_OUT" "${EXTRA_ARGS[@]}"
    ;;

  custom)
    echo "+ $CUSTOM_CMD"
    bash -euo pipefail -c "$CUSTOM_CMD"
    if [ ! -f "$SCIP_OUT" ] && [ -f "$SCIP_FILE" ]; then
      SCIP_OUT="$SCIP_FILE"
    fi
    ;;
esac

if [ ! -s "$SCIP_OUT" ]; then
  echo "SCIP index file was not generated or is empty: $SCIP_OUT" >&2
  exit 1
fi

# Always gzip before upload unless already gzip-compressed (magic bytes 1f 8b).
UPLOAD_FILE="$TMP_DIR/codeintel-${INDEXER}.scip.gz"
MAGIC="$(od -An -tx1 -N2 "$SCIP_OUT" 2>/dev/null | tr -d ' \n' || true)"
if [ "$MAGIC" = "1f8b" ]; then
  cp "$SCIP_OUT" "$UPLOAD_FILE"
else
  gzip -c "$SCIP_OUT" > "$UPLOAD_FILE"
fi

if [ "$DRY_RUN" = "1" ]; then
  echo "== CODEINTEL_DRY_RUN=1; skipping upload"
  exit 0
fi

upload_via_bridge() {
  local qs=""
  add_q() {
    local k="$1" v="$2"
    [ -z "$v" ] && return 0
    if [ -n "$qs" ]; then qs="${qs}&"; fi
    qs="${qs}${k}=$(url_encode "$v")"
  }
  add_q "slice" "$SLICE"
  add_q "path_prefix" "$PATH_PREFIX"
  if [ "$INDEXER" = "custom" ] && [ -n "$RESOLVED_INDEXER_NAME" ]; then
    add_q "indexer" "$RESOLVED_INDEXER_NAME"
  fi
  local suffix=""
  [ -n "$qs" ] && suffix="?${qs}"

  local body_file="$TMP_DIR/upload-resp.json"
  local err_file="$TMP_DIR/upload-err.txt"
  local http_code=""
  local detail=""

  # 1. Prefer the dedicated run-scoped /codeintel bridge endpoint when available.
  if [ -n "$BRIDGE_URL" ] && command -v curl >/dev/null 2>&1; then
    : > "$body_file"
    : > "$err_file"
    http_code="$(curl --noproxy '*' -sS -H "Expect:" -o "$body_file" -w '%{http_code}' \
      -X POST \
      -H "Content-Type: application/gzip" \
      --data-binary "@$UPLOAD_FILE" \
      "${BRIDGE_URL}/codeintel${suffix}" 2>"$err_file" || true)"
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

  # 2. Fall back to the built-in artifact bridge (works immediately on all
  #    Cloudflare Containers and self-hosted runners without image rebuilds).
  local art_name="codeintel-${INDEXER}.scip.gz"
  if [ "$HAS_GS_AUTO" -eq 1 ]; then
    local out
    out="$(gs-auto artifact upload "$art_name" "$UPLOAD_FILE")"
    emit_index_outputs_from_json "$out"
    return 0
  fi

  if [ -n "$BRIDGE_URL" ] && command -v curl >/dev/null 2>&1; then
    : > "$body_file"
    : > "$err_file"
    http_code="$(curl --noproxy '*' -sS -H "Expect:" -o "$body_file" -w '%{http_code}' \
      -X PUT \
      -H "Content-Type: application/octet-stream" \
      --data-binary "@$UPLOAD_FILE" \
      "${BRIDGE_URL}/artifacts/${art_name}${suffix}" 2>"$err_file" || true)"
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

resolve_gs_bin() {
  if [ -n "$GS_BIN_INPUT" ]; then
    echo "$GS_BIN_INPUT"
    return 0
  fi
  if command -v gs >/dev/null 2>&1; then
    command -v gs
    return 0
  fi
  if [ -d "$WORK_ABS/cmd/gs" ] && command -v go >/dev/null 2>&1; then
    go build -o "$TMP_DIR/bin/gs" ./cmd/gs
    echo "$TMP_DIR/bin/gs"
    return 0
  fi
  # Download latest gs CLI release binary cleanly into TMP_DIR.
  local base_url="${GS_RELEASE_BASE_URL:-https://gitslice.io/releases}"
  local raw_os raw_arch os arch tag archive dl
  raw_os="$(uname -s)"
  case "$raw_os" in
    Linux)  os="linux" ;;
    Darwin) os="darwin" ;;
    *)
      echo "unsupported OS for gs CLI download: $raw_os" >&2
      return 1
      ;;
  esac
  raw_arch="$(uname -m)"
  case "$raw_arch" in
    x86_64|amd64)  arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    *)
      echo "unsupported architecture for gs CLI download: $raw_arch" >&2
      return 1
      ;;
  esac
  tag="$(curl -fsSL --retry 3 --retry-delay 2 "${base_url}/latest.json" | sed -nE 's/.*"tag"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)"
  if [ -z "$tag" ]; then
    echo "failed to resolve latest gs release tag from ${base_url}/latest.json" >&2
    return 1
  fi
  archive="gs_${os}_${arch}.tar.gz"
  dl="${base_url}/download/${tag}"
  curl -fsSL --retry 3 --retry-delay 2 "${dl}/checksums.txt" -o "$TMP_DIR/checksums.txt"
  curl -fsSL --retry 3 --retry-delay 2 "${dl}/${archive}" -o "$TMP_DIR/${archive}"
  local want_sha got_sha
  want_sha="$(awk -v name="$archive" '$2 == name || $2 == "*" name {print $1; exit}' "$TMP_DIR/checksums.txt")"
  if command -v sha256sum >/dev/null 2>&1; then
    got_sha="$(sha256sum "$TMP_DIR/${archive}" | awk '{print $1}')"
  else
    got_sha="$(shasum -a 256 "$TMP_DIR/${archive}" | awk '{print $1}')"
  fi
  if [ -z "$want_sha" ] || [ "$got_sha" != "$want_sha" ]; then
    echo "checksum verification failed for ${archive}" >&2
    return 1
  fi
  tar -xzf "$TMP_DIR/${archive}" -C "$TMP_DIR/bin"
  if [ -x "$TMP_DIR/bin/gs" ]; then
    echo "$TMP_DIR/bin/gs"
    return 0
  fi
  find "$TMP_DIR/bin" -maxdepth 3 -type f -name gs -perm -u+x | head -n 1
}

if [ -n "$BRIDGE_URL" ] || [ "$HAS_GS_AUTO" -eq 1 ]; then
  echo "== uploading SCIP index via run-scoped automation bridge (zero-token)"
  upload_via_bridge
else
  echo "== uploading SCIP index via gs CLI"
  GS_BIN="$(resolve_gs_bin)"
  if [ -z "$GS_BIN" ] || [ ! -x "$GS_BIN" ]; then
    echo "could not locate or install gs CLI for SCIP upload" >&2
    exit 1
  fi
  UPLOAD_ARGS=(codeintel upload "$UPLOAD_FILE" --json)
  if [ -n "$SLICE" ]; then
    UPLOAD_ARGS+=(--slice "$SLICE")
  fi
  if [ -n "${GITSLICE_COMMIT:-}" ]; then
    UPLOAD_ARGS+=(--commit "$GITSLICE_COMMIT")
  fi
  if [ -n "$PATH_PREFIX" ]; then
    UPLOAD_ARGS+=(--path-prefix "$PATH_PREFIX")
  fi
  if [ -n "$RESOLVED_INDEXER_NAME" ]; then
    UPLOAD_ARGS+=(--indexer "$RESOLVED_INDEXER_NAME")
  fi
  UPLOAD_OUT="$(GS_TOKEN="$FALLBACK_TOKEN" GS_SERVER_ADDR="$SERVER_ADDR" "$GS_BIN" "${UPLOAD_ARGS[@]}")"
  emit_index_outputs_from_json "$UPLOAD_OUT"
fi
