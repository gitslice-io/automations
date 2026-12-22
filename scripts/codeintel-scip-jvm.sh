#!/usr/bin/env bash
# First-party reusable automation: //gitslice/automations/codeintel-scip-jvm
#
# Generates and uploads a compiler-grade Java/Kotlin/Android SCIP code
# intelligence index via scip-java (Gradle + Kotlin Analysis API) with zero
# user-configured tokens via the per-run Gitslice bridge.
#
# Supports incremental multi-module delta updates via GET/POST
# $GITSLICE_BRIDGE_URL/codeintel (re-indexing only affected Gradle modules and
# their transitive reverse dependents) with automatic fallback to a full rebuild
# whenever no base index exists, root Gradle configs change, too many modules
# are affected, or the server predates delta support.
set -euo pipefail

SLICE="${INPUT_SLICE:-}"
WORKDIR="${INPUT_WORKDIR:-.}"
PATH_PREFIX="${INPUT_PATH_PREFIX:-}"
SCIP_JAVA_VERSION="${INPUT_INDEXER_VERSION:-0.0.0-SNAPSHOT}"
INDEXER_NAME="${CODEINTEL_INDEXER_NAME:-scip-java}"
MAX_DELTA_MODULES="${INPUT_MAX_DELTA_MODULES:-${CODEINTEL_MAX_DELTA_MODULES:-6}}"
GRADLE_TASKS_OVERRIDE="${INPUT_GRADLE_TASKS:-}"
SETUP_CMD="${INPUT_SETUP_COMMAND:-}"
SERVER_ADDR="${INPUT_SERVER_ADDR:-api.gitslice.io:443}"
GS_BIN_INPUT="${INPUT_GS_BIN:-}"
COURSIER_URL="${CODEINTEL_COURSIER_URL:-https://github.com/coursier/launchers/raw/master/coursier}"
SNAPSHOT_REPO="${CODEINTEL_SNAPSHOT_REPO:-https://central.sonatype.com/repository/maven-snapshots}"

FORCE_FULL=0
case "${INPUT_FULL_INDEX:-${CODEINTEL_FULL_INDEX:-0}}" in
  1|true|TRUE|yes|YES) FORCE_FULL=1 ;;
esac

USE_LOCAL_CACHES=1
case "${INPUT_USE_LOCAL_CACHES:-true}" in
  0|false|FALSE|no|NO) USE_LOCAL_CACHES=0 ;;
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
if [[ ! "$SCIP_JAVA_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$ ]]; then
  echo "invalid indexer_version: $SCIP_JAVA_VERSION" >&2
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
  echo "python3 is required for codeintel-scip-jvm planning and bridge helpers" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
CREATED_DUMMY_GIT=0
DUMMY_GIT_ROOT=""
CHECKOUT_ROOT="$(pwd)"
WORK_ABS="$(cd "$WORKDIR" && pwd)"
cleanup() {
  if [ "$CREATED_DUMMY_GIT" -eq 1 ] && [ -n "$DUMMY_GIT_ROOT" ] && [ -d "$DUMMY_GIT_ROOT/.git" ]; then
    rm -rf "$DUMMY_GIT_ROOT/.git"
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

cd "$WORK_ABS"

# Infer default path_prefix for delta diff matching when caller leaves it empty
# and we are running inside a subfolder checkout (e.g. GITSLICE_FOLDER=/org/repo/android).
EFFECTIVE_DIFF_PREFIX="$PATH_PREFIX"
if [ -z "$EFFECTIVE_DIFF_PREFIX" ] && [ -n "${GITSLICE_FOLDER:-}" ]; then
  EFFECTIVE_DIFF_PREFIX="$(python3 - "${GITSLICE_FOLDER}" "$SLICE" "$WORKDIR" <<'PY'
import sys
folder = sys.argv[1].strip("/")
sl = sys.argv[2].strip("/").replace(":", "/")
wd = sys.argv[3].strip("./")
parts = folder.split("/")
# Strip /<account>/<repo> prefix when present so diff paths align with slice-relative paths.
rel = "/".join(parts[2:]) if len(parts) > 2 else ""
if wd:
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
    local delay=$((attempt * 5))
    echo "== ${label} failed (attempt ${attempt}/${max_attempts}, exit ${rc}); retrying in ${delay}s" >&2
    sleep "$delay"
    attempt=$((attempt + 1))
  done
}

emit_index_outputs_from_json() {
  local raw_json="$1"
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
  set_output indexer_name "$idx_name"
  set_output document_count "$docs"
  set_output symbol_count "$syms"
  set_output occurrence_count "$occs"

  if [ -n "$id" ]; then
    echo "uploaded SCIP index ${id} for ${slice:-${SLICE:-slice}} @ ${commit:0:19} (${docs:-0} files, ${syms:-0} symbols, ${occs:-0} occurrences, indexer=${idx_name:-$INDEXER_NAME})"
  fi
}

# 0. Plan incremental delta vs full rebuild via GET $BRIDGE_URL/codeintel
#    (runs before setup_command or Gradle so noop / delete-only commits finish fast).
PLAN_MODE="full"
PLAN_REASON="default full index"
PLAN_BASE_INDEX_ID=""
PLAN_TASKS=()
PLAN_DELETE_PATHS=()
FULL_TASKS=()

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
python3 - "$LATEST_JSON_FILE" "$MAX_DELTA_MODULES" "$EFFECTIVE_DIFF_PREFIX" "$FORCE_FULL" "$GRADLE_TASKS_OVERRIDE" > "$PLAN_OUT" <<'PY'
import json
import os
import re
import sys

latest_path = sys.argv[1]
max_delta = max(1, int(sys.argv[2] or "6"))
diff_prefix = (sys.argv[3] or "").strip("/")
force_full = sys.argv[4] == "1"
tasks_override = (sys.argv[5] or "").strip()

def read_text(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            return f.read()
    except Exception:
        return ""

# Discover Gradle modules (supports settings.gradle.kts, settings.gradle, or single-module root).
settings_text = read_text("settings.gradle.kts") or read_text("settings.gradle")
modules = []
seen_mods = set()
if settings_text:
    for m in re.finditer(r'include\s*\(([^)]*)\)', settings_text, re.DOTALL):
        for q in re.findall(r'''["']([^"']+)["']''', m.group(1)):
            mod = q if q.startswith(":") else ":" + q
            if mod in seen_mods:
                continue
            rel_dir = mod.lstrip(":").replace(":", "/")
            if os.path.isfile(os.path.join(rel_dir, "build.gradle.kts")) or os.path.isfile(os.path.join(rel_dir, "build.gradle")):
                seen_mods.add(mod)
                modules.append((mod, rel_dir))
    for m in re.finditer(r'''(?m)^\s*include\s+["']([^"']+)["']''', settings_text):
        q = m.group(1)
        mod = q if q.startswith(":") else ":" + q
        if mod in seen_mods:
            continue
        rel_dir = mod.lstrip(":").replace(":", "/")
        if os.path.isfile(os.path.join(rel_dir, "build.gradle.kts")) or os.path.isfile(os.path.join(rel_dir, "build.gradle")):
            seen_mods.add(mod)
            modules.append((mod, rel_dir))

mod_info = {}
reverse_deps = {mod: set() for mod, _ in modules}
known_mods = {mod for mod, _ in modules}

has_android = False
has_kotlin_jvm = False
has_java_only = False
has_android_tf = False
has_jvm_tf = False

def classify_build(text):
    is_android = bool(re.search(r'android\.application|android\.library|com\.android\.application|com\.android\.library', text))
    is_kotlin = bool(re.search(r'kotlin\.jvm|org\.jetbrains\.kotlin\.jvm|kotlin\("jvm"\)', text))
    is_java = bool(re.search(r'\bjava-library\b|\bjava\b|id\(["\']java', text))
    has_tf = bool(re.search(r'\btestFixtures\s*\{|java-test-fixtures', text))
    if is_android:
        return "android", has_tf
    if is_kotlin:
        return "kotlin-jvm", has_tf
    if is_java:
        return "java", has_tf
    return "other", has_tf

for mod, rel_dir in modules:
    text = read_text(os.path.join(rel_dir, "build.gradle.kts")) or read_text(os.path.join(rel_dir, "build.gradle"))
    kind, has_tf = classify_build(text)
    if kind == "android":
        has_android = True
        if has_tf:
            has_android_tf = True
    elif kind == "kotlin-jvm":
        has_kotlin_jvm = True
        if has_tf:
            has_jvm_tf = True
    elif kind == "java":
        has_java_only = True
        if has_tf:
            has_jvm_tf = True
    mod_info[mod] = {"dir": rel_dir, "kind": kind, "has_tf": has_tf}
    for dep in re.findall(r'''project\(\s*["'](:[^"']+)["']\s*\)''', text):
        if dep in known_mods and dep != mod:
            reverse_deps[dep].add(mod)

if not modules:
    root_text = read_text("build.gradle.kts") or read_text("build.gradle")
    kind, has_tf = classify_build(root_text)
    if kind == "android":
        has_android = True
        has_android_tf = has_tf
    elif kind == "kotlin-jvm":
        has_kotlin_jvm = True
        has_jvm_tf = has_tf
    else:
        has_java_only = True
        has_jvm_tf = has_tf

if tasks_override:
    full_tasks = tasks_override.split()
else:
    full_tasks = ["scipPrintDependencies"]
    if has_kotlin_jvm:
        full_tasks.extend(["compileKotlin", "compileTestKotlin"])
        if has_jvm_tf:
            full_tasks.append("compileTestFixturesKotlin")
    if has_java_only:
        full_tasks.extend(["compileJava", "compileTestJava"])
        if has_jvm_tf:
            full_tasks.append("compileTestFixturesJava")
    if has_android:
        full_tasks.extend(["compileDebugKotlin", "compileDebugUnitTestKotlin"])
        if has_android_tf:
            full_tasks.append("compileDebugTestFixturesKotlin")
    if len(full_tasks) == 1:
        full_tasks.extend(["compileTestJava", "compileTestKotlin"])

def emit(plan):
    plan["full_tasks"] = full_tasks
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
    emit({"mode": "full", "reason": "no previous SCIP index for JVM/Gradle project"})

diff_obj = payload.get("diff") if isinstance(payload.get("diff"), dict) else None
base_commit = (base_index.get("commit_id") or (diff_obj.get("base_commit_id") if diff_obj else "") or "").strip()
target_commit = ((diff_obj.get("head_commit_id") if diff_obj else "") or payload.get("target_commit_id") or "").strip()
if base_commit and target_commit and base_commit == target_commit:
    emit({"mode": "noop", "reason": f"index {base_index['id']} already covers {target_commit[:12]}"})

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

if not modules or tasks_override:
    emit({"mode": "full", "reason": "single-module build or custom gradle_tasks override"})

modules_by_dir = sorted(modules, key=lambda x: len(x[1]), reverse=True)

def strip_prefix(raw):
    p = str(raw or "").lstrip("/")
    if not diff_prefix:
        return p
    if p == diff_prefix:
        return ""
    if p.startswith(diff_prefix + "/"):
        return p[len(diff_prefix) + 1:]
    return None

def is_root_build_file(rel):
    return (
        rel in ("build.gradle.kts", "build.gradle", "settings.gradle.kts", "settings.gradle", "gradle.properties", "libs.versions.toml", "version.txt")
        or rel.startswith("gradle/")
    )

def is_code_ext(rel):
    return rel.endswith((".kt", ".java"))

def is_relevant_module_file(rel):
    return rel.endswith((".kt", ".kts", ".java", ".gradle", ".xml", ".aidl", ".proto"))

def find_owner_module(rel):
    for mod, rel_dir in modules_by_dir:
        if rel == rel_dir or rel.startswith(rel_dir + "/"):
            return mod
    return None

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

dirty = set()
expand_dirty = set()
deleted_code_owners = set()
delete_list = []

for raw in changed_paths:
    rel = strip_prefix(raw)
    if rel is None or not rel:
        continue
    if is_root_build_file(rel):
        emit({"mode": "full", "reason": f"root Gradle config changed: {rel}"})
    if not is_relevant_module_file(rel):
        continue
    owner = find_owner_module(rel)
    if not owner:
        emit({"mode": "full", "reason": f"unmapped JVM/Gradle file changed: {rel}"})
    dirty.add(owner)
    is_api_unchanged = has_early_cutoff and is_code_ext(rel) and (rel in api_unchanged_set) and (rel not in api_changed_set)
    if not is_api_unchanged:
        expand_dirty.add(owner)

for raw in deleted_paths:
    rel = strip_prefix(raw)
    if rel is None or not rel:
        continue
    if is_root_build_file(rel):
        emit({"mode": "full", "reason": f"root Gradle config deleted: {rel}"})
    if is_code_ext(rel):
        delete_list.append(rel)
        owner = find_owner_module(rel)
        if owner:
            deleted_code_owners.add(owner)
    elif is_relevant_module_file(rel):
        owner = find_owner_module(rel)
        if owner:
            dirty.add(owner)
            expand_dirty.add(owner)

if not dirty and not delete_list:
    emit({"mode": "noop", "reason": "no JVM/Kotlin/Gradle files changed since base index"})

if not dirty and delete_list:
    emit({
        "mode": "delete_only",
        "base_index_id": base_index["id"],
        "delete_paths": sorted(set(delete_list)),
        "reason": f"deleting {len(set(delete_list))} removed file(s) from base index {base_index['id']}",
    })

for owner in deleted_code_owners:
    dirty.add(owner)
    expand_dirty.add(owner)

affected = set(dirty)
queue = list(expand_dirty)
while queue:
    cur = queue.pop(0)
    for dep in reverse_deps.get(cur, ()):
        if dep not in affected:
            affected.add(dep)
            queue.append(dep)

skipped_dependents = 0
if has_early_cutoff and len(expand_dirty) < len(dirty):
    without_cutoff = set(dirty)
    q_all = list(dirty)
    while q_all:
        cur = q_all.pop(0)
        for dep in reverse_deps.get(cur, ()):
            if dep not in without_cutoff:
                without_cutoff.add(dep)
                q_all.append(dep)
    skipped_dependents = sum(1 for dep in without_cutoff if dep not in affected)

if len(affected) > max_delta:
    emit({
        "mode": "full",
        "reason": f"{len(affected)} affected Gradle modules exceed delta threshold ({max_delta})",
    })

tasks = ["scipPrintDependencies"]
for mod in sorted(affected):
    info = mod_info[mod]
    if info["kind"] == "android":
        tasks.append(f"{mod}:compileDebugKotlin")
        tasks.append(f"{mod}:compileDebugUnitTestKotlin")
        if info["has_tf"]:
            tasks.append(f"{mod}:compileDebugTestFixturesKotlin")
    elif info["kind"] == "kotlin-jvm":
        tasks.append(f"{mod}:compileKotlin")
        tasks.append(f"{mod}:compileTestKotlin")
        if info["has_tf"]:
            tasks.append(f"{mod}:compileTestFixturesKotlin")
    elif info["kind"] == "java":
        tasks.append(f"{mod}:compileJava")
        tasks.append(f"{mod}:compileTestJava")
        if info["has_tf"]:
            tasks.append(f"{mod}:compileTestFixturesJava")
    else:
        emit({"mode": "full", "reason": f"unknown Gradle module plugin type for {mod}"})

sorted_affected = sorted(affected)
reason = f"incremental delta on {len(affected)}/{len(modules)} Gradle module(s) ({', '.join(sorted_affected)}) atop {base_index['id']}"
if skipped_dependents > 0:
    reason += f"; {len(dirty)} changed module(s), early-cutoff skipped {skipped_dependents} downstream dependent(s)"

emit({
    "mode": "delta",
    "base_index_id": base_index["id"],
    "affected_modules": sorted_affected,
    "tasks": tasks,
    "delete_paths": sorted(set(delete_list)),
    "reason": reason,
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
else:
    print(v)
PY
}

PLAN_MODE="$(read_plan_field mode)"
PLAN_REASON="$(read_plan_field reason)"
PLAN_BASE_INDEX_ID="$(read_plan_field base_index_id)"
while IFS= read -r t; do
  [ -n "$t" ] && PLAN_TASKS+=("$t")
done < <(read_plan_field tasks)
while IFS= read -r p; do
  [ -n "$p" ] && PLAN_DELETE_PATHS+=("$p")
done < <(read_plan_field delete_paths)
while IFS= read -r t; do
  [ -n "$t" ] && FULL_TASKS+=("$t")
done < <(read_plan_field full_tasks)

echo "== codeintel plan: mode=${PLAN_MODE} (${PLAN_REASON})"

if [ "$PLAN_MODE" = "noop" ]; then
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
  [ -n "$detail" ] || detail="$(cat "$err_file" 2>/dev/null || true)"
  echo "delta SCIP upload failed (HTTP ${http_code}): ${detail}" >&2
  return 1
}

if [ "$PLAN_MODE" = "delete_only" ] && [ "$DRY_RUN" != "1" ] && [ -n "$BRIDGE_URL" ]; then
  echo "== uploading delete-only SCIP delta (${#PLAN_DELETE_PATHS[@]} deleted paths) via Gitslice run bridge"
  rc=0
  upload_delta_via_bridge "$PLAN_BASE_INDEX_ID" "" "${PLAN_DELETE_PATHS[@]}" || rc=$?
  if [ "$rc" -eq 0 ]; then
    set_output mode delete_only
    exit 0
  elif [ "$rc" -ne 2 ]; then
    exit "$rc"
  fi
  PLAN_MODE="full"
  PLAN_BASE_INDEX_ID=""
  PLAN_TASKS=()
  PLAN_DELETE_PATHS=()
fi

# 1. Isolate SDK/Gradle caches in CI containers when enabled, ensure git metadata
#    for Gradle builds that read `git rev-parse HEAD`, and run setup_command.
if [ "$USE_LOCAL_CACHES" -eq 1 ] && [ "${CODEINTEL_USE_HOST_ENV:-0}" != "1" ]; then
  export HOME="${CODEINTEL_HOME:-/tmp/gitslice-jvm-home}"
  export ANDROID_HOME="$WORK_ABS/.android-sdk"
  unset ANDROID_SDK_ROOT
  export GRADLE_USER_HOME="$WORK_ABS/.gradle-home"
  mkdir -p "$HOME" "$ANDROID_HOME" "$GRADLE_USER_HOME"
fi

# Propagate host/proxy CA bundles (SSL_CERT_FILE / CURL_CA_BUNDLE) into a
# temporary Java trustStore so Gradle wrapper, Gradle plugins, and scip-java
# trust the same CAs as curl/node/cargo even in non-root containers.
# Only certificates missing from the base cacerts (by DER SHA-256) are imported,
# keeping full-bundle checks under ~1s.
JVM_TRUSTSTORE=""
BASE_CACERTS=""
for cand in "/etc/ssl/certs/java/cacerts" "${JAVA_HOME:-}/lib/security/cacerts"; do
  if [ -n "$cand" ] && [ -r "$cand" ] && [ -s "$cand" ]; then
    BASE_CACERTS="$cand"
    break
  fi
done
EXTRA_CA_PEM="${SSL_CERT_FILE:-${CURL_CA_BUNDLE:-}}"
if [ -n "$EXTRA_CA_PEM" ] && [ -r "$EXTRA_CA_PEM" ] && [ -s "$EXTRA_CA_PEM" ] && [ -n "$BASE_CACERTS" ] && command -v keytool >/dev/null 2>&1; then
  CA_SPLIT_DIR="$TMP_DIR/extra-ca"
  mkdir -p "$CA_SPLIT_DIR"
  EXISTING_FP_FILE="$TMP_DIR/base-cacerts-fp.txt"
  keytool -list -keystore "$BASE_CACERTS" -storepass changeit > "$EXISTING_FP_FILE" 2>/dev/null || : > "$EXISTING_FP_FILE"
  MISSING_COUNT="$(python3 - "$EXTRA_CA_PEM" "$EXISTING_FP_FILE" "$CA_SPLIT_DIR" <<'PY' || echo 0
import base64, hashlib, os, re, sys
pem = open(sys.argv[1], "r", encoding="utf-8", errors="ignore").read()
listing = open(sys.argv[2], "r", encoding="utf-8", errors="ignore").read()
existing = set()
for m in re.findall(r"(?:[0-9A-Fa-f]{2}:){31}[0-9A-Fa-f]{2}", listing):
    existing.add(m.replace(":", "").lower())
blocks = re.findall(r"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----", pem, flags=re.S)
missing = 0
for idx, body in enumerate(blocks):
    try:
        der = base64.b64decode("".join(body.split()), validate=False)
    except Exception:
        continue
    fp = hashlib.sha256(der).hexdigest().lower()
    if fp in existing:
        continue
    existing.add(fp)
    with open(os.path.join(sys.argv[3], f"ca-{missing}.pem"), "w", encoding="utf-8") as f:
        f.write("-----BEGIN CERTIFICATE-----\n" + body.strip() + "\n-----END CERTIFICATE-----\n")
    missing += 1
print(missing)
PY
)"
  if [ "${MISSING_COUNT:-0}" -gt 0 ]; then
    TMP_CACERTS="$TMP_DIR/cacerts"
    cp "$BASE_CACERTS" "$TMP_CACERTS"
    chmod 0644 "$TMP_CACERTS"
    imported_ca=0
    for pem_file in "$CA_SPLIT_DIR"/ca-*.pem; do
      [ -f "$pem_file" ] || continue
      alias_name="gitslice-extra-$(basename "$pem_file" .pem)"
      if keytool -importcert -noprompt -trustcacerts \
        -keystore "$TMP_CACERTS" -storepass changeit \
        -alias "$alias_name" -file "$pem_file" >/dev/null 2>&1; then
        imported_ca=$((imported_ca + 1))
      fi
    done
    if [ "$imported_ca" -gt 0 ]; then
      JVM_TRUSTSTORE="$TMP_CACERTS"
      echo "== JVM TLS: imported ${imported_ca} missing CA cert(s) from ${EXTRA_CA_PEM} into temporary trustStore"
    fi
  fi
fi
if [ -z "$JVM_TRUSTSTORE" ] && [ -r "/etc/ssl/certs/java/cacerts" ] && [ -s "/etc/ssl/certs/java/cacerts" ]; then
  JVM_TRUSTSTORE="/etc/ssl/certs/java/cacerts"
fi
if [ -n "$JVM_TRUSTSTORE" ]; then
  case " ${GRADLE_OPTS:-} " in
    *"javax.net.ssl.trustStore"*) ;;
    *)
      if [ "$JVM_TRUSTSTORE" = "/etc/ssl/certs/java/cacerts" ]; then
        export GRADLE_OPTS="${GRADLE_OPTS:+${GRADLE_OPTS} }-Djavax.net.ssl.trustStore=${JVM_TRUSTSTORE}"
      else
        export GRADLE_OPTS="${GRADLE_OPTS:+${GRADLE_OPTS} }-Djavax.net.ssl.trustStore=${JVM_TRUSTSTORE} -Djavax.net.ssl.trustStorePassword=changeit"
      fi
      ;;
  esac
  if [ "$JVM_TRUSTSTORE" != "/etc/ssl/certs/java/cacerts" ]; then
    case " ${JAVA_TOOL_OPTIONS:-} " in
      *"javax.net.ssl.trustStore"*) ;;
      *)
        export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:+${JAVA_TOOL_OPTIONS} }-Djavax.net.ssl.trustStore=${JVM_TRUSTSTORE} -Djavax.net.ssl.trustStorePassword=changeit"
        ;;
    esac
  fi
fi

if ! git -C "$WORK_ABS" rev-parse HEAD >/dev/null 2>&1; then
  if command -v git >/dev/null 2>&1; then
    seed_file=""
    for candidate in gradle.properties settings.gradle.kts settings.gradle build.gradle.kts build.gradle; do
      if [ -f "$WORK_ABS/$candidate" ]; then
        seed_file="$candidate"
        break
      fi
    done
    if [ -n "$seed_file" ]; then
      git_seed_root="$WORK_ABS"
      git_seed_rel=""
      if [ -n "$EFFECTIVE_DIFF_PREFIX" ]; then
        cand_root="${WORK_ABS%"/$EFFECTIVE_DIFF_PREFIX"}"
        if [ "$cand_root" != "$WORK_ABS" ] && [ -n "$cand_root" ] && { [ "$cand_root" = "$CHECKOUT_ROOT" ] || [[ "$cand_root" == "$CHECKOUT_ROOT/"* ]]; } && [ -d "$cand_root" ] && [ -w "$cand_root" ] && [ ! -e "$cand_root/.git" ] && [ ! -e "$cand_root/.gs" ]; then
          git_seed_root="$cand_root"
          git_seed_rel="${EFFECTIVE_DIFF_PREFIX}/"
        fi
      fi
      if [ -w "$git_seed_root" ] && [ ! -e "$git_seed_root/.git" ] && [ ! -e "$git_seed_root/.gs" ]; then
        if (
          git -C "$git_seed_root" init -q &&
          git -C "$git_seed_root" config user.email ci@gitslice.io &&
          git -C "$git_seed_root" config user.name ci &&
          git -C "$git_seed_root" add "${git_seed_rel}${seed_file}" &&
          git -C "$git_seed_root" commit -q -m ci
        ) 2>/dev/null; then
          CREATED_DUMMY_GIT=1
          DUMMY_GIT_ROOT="$git_seed_root"
        fi
      fi
    fi
  fi
fi

if [ -n "$SETUP_CMD" ] && [ "$SETUP_CMD" != "none" ] && [ "${CODEINTEL_SKIP_SETUP:-0}" != "1" ]; then
  echo "+ $SETUP_CMD"
  bash -euo pipefail -c "$SETUP_CMD"
fi

# 2. Install or reuse cached scip-java standalone binary.
SCIP_JAVA_BIN="${CODEINTEL_SCIP_JAVA_BIN:-}"
if [ -z "$SCIP_JAVA_BIN" ]; then
  TOOL_CACHE_DIR="${CODEINTEL_SCIP_JAVA_CACHE_DIR:-}"
  if [ -z "$TOOL_CACHE_DIR" ]; then
    if [ -d "$WORK_ABS/.scip-java-cache" ] && [ -w "$WORK_ABS/.scip-java-cache" ]; then
      TOOL_CACHE_DIR="$WORK_ABS/.scip-java-cache"
    elif [ -w "$WORK_ABS" ]; then
      TOOL_CACHE_DIR="$WORK_ABS/.scip-java-cache"
    elif [ -n "${GRADLE_USER_HOME:-}" ] && [ -w "${GRADLE_USER_HOME}" ]; then
      TOOL_CACHE_DIR="${GRADLE_USER_HOME}/.scip-java-cache"
    else
      TOOL_CACHE_DIR="$TMP_DIR/scip-java-cache"
    fi
  fi
  mkdir -p "$TOOL_CACHE_DIR"
  TOOL_CACHE_DIR="$(cd "$TOOL_CACHE_DIR" && pwd)"
  SCIP_JAVA_BIN="$TOOL_CACHE_DIR/scip-java"
  VER_FILE="$TOOL_CACHE_DIR/.version"
  CACHED_VER=""
  [ -f "$VER_FILE" ] && CACHED_VER="$(cat "$VER_FILE" 2>/dev/null || true)"

  if [ -x "$SCIP_JAVA_BIN" ] && [ "$CACHED_VER" = "$SCIP_JAVA_VERSION" ]; then
    echo "== reusing cached scip-java@${SCIP_JAVA_VERSION} from ${TOOL_CACHE_DIR}"
  else
    echo "== installing scip-java@${SCIP_JAVA_VERSION} into ${TOOL_CACHE_DIR}"
    rm -f "$SCIP_JAVA_BIN" "$SCIP_JAVA_BIN.tmp"
    if [[ "$SCIP_JAVA_VERSION" == *-SNAPSHOT ]]; then
      COURSIER_BIN="$TOOL_CACHE_DIR/coursier"
      if [ ! -x "$COURSIER_BIN" ]; then
        run_with_retry "download coursier" curl -fsSL "$COURSIER_URL" -o "$COURSIER_BIN"
        chmod +x "$COURSIER_BIN"
      fi
      run_with_retry "bootstrap scip-java@${SCIP_JAVA_VERSION}" \
        "$COURSIER_BIN" bootstrap --assembly \
          -r "$SNAPSHOT_REPO" \
          -o "$SCIP_JAVA_BIN.tmp" \
          "org.scip-code:scip-java:${SCIP_JAVA_VERSION}" \
          --main org.scip_code.scip_java.ScipJava
    else
      RELEASE_URL="https://github.com/scip-code/scip-java/releases/download/v${SCIP_JAVA_VERSION}/scip-java-v${SCIP_JAVA_VERSION}"
      run_with_retry "download scip-java@${SCIP_JAVA_VERSION}" curl -fsSL "$RELEASE_URL" -o "$SCIP_JAVA_BIN.tmp"
    fi
    chmod +x "$SCIP_JAVA_BIN.tmp"
    mv "$SCIP_JAVA_BIN.tmp" "$SCIP_JAVA_BIN"
    printf '%s\n' "$SCIP_JAVA_VERSION" > "$VER_FILE"
  fi
fi

run_scip_index() {
  local out_gz="$1"
  shift
  local -a gradle_tasks=("$@")

  local scip_raw="$TMP_DIR/index.scip"
  local scip_targetroot="$TMP_DIR/scip-targetroot"
  rm -rf "$scip_raw" "$out_gz" "$scip_targetroot"

  echo "== indexing JVM/Gradle (${#gradle_tasks[@]} task(s)) with scip-java@${SCIP_JAVA_VERSION}"
  "$SCIP_JAVA_BIN" index \
    --targetroot "$scip_targetroot" \
    --output "$scip_raw" \
    -- "${gradle_tasks[@]}" --parallel

  if [ ! -s "$scip_raw" ]; then
    echo "SCIP index file was not generated or is empty: $scip_raw" >&2
    exit 1
  fi

  gzip -c "$scip_raw" > "$out_gz"
  local raw_bytes gz_bytes
  raw_bytes="$(wc -c < "$scip_raw" | tr -d ' ')"
  gz_bytes="$(wc -c < "$out_gz" | tr -d ' ')"
  echo "== generated SCIP index: raw=$((raw_bytes / 1024)) KiB, gzip=$((gz_bytes / 1024)) KiB"
}

upload_full_via_bridge() {
  local upload_file="$1"
  local q="?indexer=$(url_encode "$INDEXER_NAME")"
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

  local art_name="codeintel-jvm.scip.gz"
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

UPLOAD_FILE="$TMP_DIR/codeintel-jvm.scip.gz"

# 3. Try incremental delta index & upload when planned.
if [ "$PLAN_MODE" = "delta" ] && [ "${#PLAN_TASKS[@]}" -gt 0 ]; then
  run_scip_index "$UPLOAD_FILE" "${PLAN_TASKS[@]}"
  if [ "$DRY_RUN" = "1" ]; then
    if [ -n "${CODEINTEL_DRY_RUN_OUT:-}" ]; then
      cp "$UPLOAD_FILE" "$CODEINTEL_DRY_RUN_OUT"
    fi
    echo "== CODEINTEL_DRY_RUN=1 (delta); skipping upload"
    exit 0
  fi
  if [ -n "$BRIDGE_URL" ] && command -v curl >/dev/null 2>&1; then
    echo "== uploading incremental SCIP delta atop ${PLAN_BASE_INDEX_ID} via Gitslice run bridge"
    rc=0
    upload_delta_via_bridge "$PLAN_BASE_INDEX_ID" "$UPLOAD_FILE" "${PLAN_DELETE_PATHS[@]:-}" || rc=$?
    if [ "$rc" -eq 0 ]; then
      set_output mode delta
      exit 0
    elif [ "$rc" -ne 2 ]; then
      exit "$rc"
    fi
  fi
fi

# 4. Full multi-module index & upload.
run_scip_index "$UPLOAD_FILE" "${FULL_TASKS[@]}"

if [ "$DRY_RUN" = "1" ]; then
  if [ -n "${CODEINTEL_DRY_RUN_OUT:-}" ]; then
    cp "$UPLOAD_FILE" "$CODEINTEL_DRY_RUN_OUT"
  fi
  echo "== CODEINTEL_DRY_RUN=1 (full); skipping upload"
  exit 0
fi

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
UPLOAD_ARGS=(codeintel upload "$UPLOAD_FILE" --no-compress --json)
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
