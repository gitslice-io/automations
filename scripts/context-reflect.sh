#!/usr/bin/env bash
# Reusable self-improving context reflection script for the
# /gitslice/automations/context-reflect standalone automation template.
#
# Collects failed check diagnostics (from $GITSLICE_EVENT_FILE) or human review
# notes ($INPUT_REVIEW_NOTES), synthesizes a concise guardrail addition for the
# folder's AGENTS.md or CLAUDE.md (via pluggable AGENT_CMD or structured
# template fallback), and opens a DRAFT changeset with `gs create` (NEVER
# auto-submitting) so folder owners review and approve context updates like
# normal code.
set -euo pipefail

TARGET_FILE="${INPUT_TARGET_FILE:-AGENTS.md}"
DIRECTORY="${INPUT_DIRECTORY:-.}"
REVIEW_NOTES="${INPUT_REVIEW_NOTES:-}"
ONLY_ON_FAILURE="${INPUT_ONLY_ON_FAILURE:-true}"
SECTION_HEADING="${INPUT_SECTION_HEADING:-## Learned Guardrails}"
AGENT_CMD="${INPUT_AGENT_CMD:-${AGENT_CMD:-}}"
DRY_RUN="${INPUT_DRY_RUN:-false}"
GS_BIN_PATH="${GS_BIN:-gs}"

emit_output() {
  if command -v gs-auto >/dev/null 2>&1; then
    gs-auto set-output "$1" "$2" || true
  fi
}

case "$TARGET_FILE" in
  AGENTS.md|CLAUDE.md) ;;
  *)
    echo "invalid target_file: $TARGET_FILE (expected AGENTS.md or CLAUDE.md)" >&2
    exit 2
    ;;
esac

if [[ -z "$DIRECTORY" || "$DIRECTORY" = /* || "$DIRECTORY" == *..* ]]; then
  echo "invalid directory: $DIRECTORY (must be a relative path without '..')" >&2
  exit 2
fi

if [[ "$DIRECTORY" = "." || "$DIRECTORY" = "./" ]]; then
  TARGET_PATH="$TARGET_FILE"
else
  CLEAN_DIR="${DIRECTORY#./}"
  CLEAN_DIR="${CLEAN_DIR%/}"
  TARGET_PATH="${CLEAN_DIR}/${TARGET_FILE}"
fi

EVENT_KIND=""
CHECK_NAME=""
CHECK_STATUS=""
CHECK_SUMMARY=""
CS_HANDLE=""
CS_TITLE=""
CS_URL=""
CHANGED_PATHS=""

json_extract_string() {
  # Fallback scalar string extractor for flat/nested JSON when jq and python3 are
  # absent (e.g. minimal Go test containers). Matches the first `"key": "value"`.
  local key="$1"
  local file="$2"
  sed -nE "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\"([^\"]*)\".*/\1/p" "$file" | head -n 1
}

if [ -n "${GITSLICE_EVENT_FILE:-}" ] && [ -f "$GITSLICE_EVENT_FILE" ]; then
  if command -v jq >/dev/null 2>&1; then
    EVENT_KIND="$(jq -r '.event // empty' "$GITSLICE_EVENT_FILE")"
    CHECK_NAME="$(jq -r '.check_run.name // .data.name // empty' "$GITSLICE_EVENT_FILE")"
    CHECK_STATUS="$(jq -r '.check_run.status // .data.status // empty' "$GITSLICE_EVENT_FILE")"
    CHECK_SUMMARY="$(jq -r '.check_run.summary // .check_run.output // .data.summary // empty' "$GITSLICE_EVENT_FILE")"
    CS_HANDLE="$(jq -r '.changeset.handle // .changeset.id // empty' "$GITSLICE_EVENT_FILE")"
    CS_TITLE="$(jq -r '.changeset.title // empty' "$GITSLICE_EVENT_FILE")"
    CS_URL="$(jq -r '.changeset.url // empty' "$GITSLICE_EVENT_FILE")"
    CHANGED_PATHS="$(jq -r '(.commit.changed_paths // .changeset.changed_paths // []) | map(tostring) | .[0:10] | join(", ")' "$GITSLICE_EVENT_FILE")"
  elif command -v python3 >/dev/null 2>&1; then
    eval "$(python3 - "$GITSLICE_EVENT_FILE" <<'PYEOF'
import json, shlex, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
if not isinstance(d, dict):
    d = {}
cr = d.get("check_run") or {}
dt = d.get("data") or {}
cs = d.get("changeset") or {}
cm = d.get("commit") or {}
paths = cm.get("changed_paths") or cs.get("changed_paths") or []
vals = {
    "EVENT_KIND": d.get("event") or "",
    "CHECK_NAME": cr.get("name") or dt.get("name") or "",
    "CHECK_STATUS": cr.get("status") or dt.get("status") or "",
    "CHECK_SUMMARY": cr.get("summary") or cr.get("output") or dt.get("summary") or "",
    "CS_HANDLE": cs.get("handle") or cs.get("id") or "",
    "CS_TITLE": cs.get("title") or "",
    "CS_URL": cs.get("url") or "",
    "CHANGED_PATHS": ", ".join(str(p) for p in paths[:10]),
}
for k, v in vals.items():
    print(f"{k}={shlex.quote(str(v))}")
PYEOF
)"
  else
    EVENT_KIND="$(json_extract_string event "$GITSLICE_EVENT_FILE")"
    CHECK_NAME="$(json_extract_string name "$GITSLICE_EVENT_FILE")"
    CHECK_STATUS="$(json_extract_string status "$GITSLICE_EVENT_FILE")"
    CHECK_SUMMARY="$(json_extract_string summary "$GITSLICE_EVENT_FILE")"
    if [ -z "$CHECK_SUMMARY" ]; then
      CHECK_SUMMARY="$(json_extract_string output "$GITSLICE_EVENT_FILE")"
    fi
    CS_HANDLE="$(json_extract_string handle "$GITSLICE_EVENT_FILE")"
    if [ -z "$CS_HANDLE" ]; then
      CS_HANDLE="$(json_extract_string id "$GITSLICE_EVENT_FILE")"
    fi
    CS_TITLE="$(json_extract_string title "$GITSLICE_EVENT_FILE")"
    CS_URL="$(json_extract_string url "$GITSLICE_EVENT_FILE")"
  fi
fi

if [ "$EVENT_KIND" = "check_run.completed" ] && [ "$ONLY_ON_FAILURE" = "true" ] && [ -z "$REVIEW_NOTES" ]; then
  LOWER_STATUS="$(printf '%s' "$CHECK_STATUS" | tr '[:upper:]' '[:lower:]')"
  case "$LOWER_STATUS" in
    fail|failed|error|timed_out|timeout) ;;
    *)
      echo "check '${CHECK_NAME:-unknown}' finished with status '${CHECK_STATUS:-unknown}' (not a failure); skipping reflection."
      emit_output target_file "$TARGET_PATH"
      emit_output skipped "true"
      emit_output draft_created "false"
      exit 0
      ;;
  esac
fi

if [ -z "$REVIEW_NOTES" ] && [ -z "$CHECK_NAME" ] && [ -z "$CHECK_SUMMARY" ]; then
  echo "no failed check diagnostics or review_notes provided; skipping reflection."
  emit_output target_file "$TARGET_PATH"
  emit_output skipped "true"
  emit_output draft_created "false"
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PROMPT_FILE="${TMP_DIR}/reflect-prompt.txt"
{
  echo "You are proposing a concise guardrail addition to ${TARGET_PATH}."
  echo "Output ONLY 1-3 short Markdown bullet points (no preamble, no code fences)."
  echo ""
  [ -n "$EVENT_KIND" ] && echo "Event: ${EVENT_KIND}"
  [ -n "$CS_HANDLE" ] && echo "Changeset: ${CS_HANDLE}"
  [ -n "$CS_TITLE" ] && echo "Changeset Title: ${CS_TITLE}"
  [ -n "$CS_URL" ] && echo "Changeset URL: ${CS_URL}"
  [ -n "$CHANGED_PATHS" ] && echo "Changed Paths: ${CHANGED_PATHS}"
  [ -n "$CHECK_NAME" ] && echo "Check Name: ${CHECK_NAME}"
  [ -n "$CHECK_STATUS" ] && echo "Check Status: ${CHECK_STATUS}"
  if [ -n "$CHECK_SUMMARY" ]; then
    echo "Check Diagnostics:"
    printf '%s\n' "$CHECK_SUMMARY"
  fi
  if [ -n "$REVIEW_NOTES" ]; then
    echo "Review Feedback:"
    printf '%s\n' "$REVIEW_NOTES"
  fi
} > "$PROMPT_FILE"

trim_single_line() {
  printf '%s' "$1" | tr '\r\n' '  ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//' | cut -c1-240
}

PROPOSAL=""
if [ -n "$AGENT_CMD" ]; then
  PROPOSAL="$(
    REFLECT_TARGET_FILE="$TARGET_PATH" \
    REFLECT_CHECK_NAME="$CHECK_NAME" \
    REFLECT_CHECK_STATUS="$CHECK_STATUS" \
    REFLECT_CHANGESET="$CS_HANDLE" \
    sh -c "$AGENT_CMD" < "$PROMPT_FILE"
  )"
else
  TODAY="$(date -u +%Y-%m-%d)"
  SOURCE_LABEL="review feedback"
  if [ -n "$CHECK_NAME" ]; then
    SOURCE_LABEL="failed check \`${CHECK_NAME}\`"
  fi
  if [ -n "$CS_HANDLE" ]; then
    SOURCE_LABEL="${SOURCE_LABEL} (${CS_HANDLE})"
  fi

  DETAIL=""
  if [ -n "$REVIEW_NOTES" ] && [ -n "$CHECK_SUMMARY" ]; then
    DETAIL="$(trim_single_line "$REVIEW_NOTES") (diagnostic: $(trim_single_line "$CHECK_SUMMARY"))"
  elif [ -n "$REVIEW_NOTES" ]; then
    DETAIL="$(trim_single_line "$REVIEW_NOTES")"
  elif [ -n "$CHECK_SUMMARY" ]; then
    DETAIL="$(trim_single_line "$CHECK_SUMMARY")"
  else
    DETAIL="Verify \`${CHECK_NAME}\` locally before creating or updating a changeset in this folder."
  fi

  PROPOSAL="- [${TODAY}] (${SOURCE_LABEL}): ${DETAIL}"
fi

PROPOSAL="$(printf '%s\n' "$PROPOSAL" | sed -e 's/[[:space:]]*$//' | awk 'NF {found=1} found {print}')"
if [ -z "$PROPOSAL" ]; then
  echo "reflection produced no proposed lines; skipping."
  emit_output target_file "$TARGET_PATH"
  emit_output skipped "true"
  emit_output draft_created "false"
  exit 0
fi

TARGET_DIR="$(dirname "$TARGET_PATH")"
if [ "$TARGET_DIR" != "." ]; then
  mkdir -p "$TARGET_DIR"
fi

if [ ! -f "$TARGET_PATH" ]; then
  {
    printf '# Agent Guide\n\n%s\n\n%s\n' "$SECTION_HEADING" "$PROPOSAL"
  } > "$TARGET_PATH"
elif grep -Fq -- "$PROPOSAL" "$TARGET_PATH"; then
  echo "proposed guardrail already exists in ${TARGET_PATH}; skipping duplicate edit."
  emit_output target_file "$TARGET_PATH"
  emit_output skipped "true"
  emit_output draft_created "false"
  exit 0
elif grep -Fq -- "$SECTION_HEADING" "$TARGET_PATH"; then
  {
    printf '\n%s\n' "$PROPOSAL"
  } >> "$TARGET_PATH"
else
  {
    printf '\n%s\n\n%s\n' "$SECTION_HEADING" "$PROPOSAL"
  } >> "$TARGET_PATH"
fi

emit_output target_file "$TARGET_PATH"
emit_output skipped "false"

if [ "$DRY_RUN" = "true" ]; then
  echo "dry_run=true: proposed addition for ${TARGET_PATH}:"
  printf '%s\n' "$PROPOSAL"
  emit_output draft_created "false"
  exit 0
fi

if ! command -v "$GS_BIN_PATH" >/dev/null 2>&1 && [ ! -x "$GS_BIN_PATH" ]; then
  echo "gs binary not found (${GS_BIN_PATH}); cannot open draft changeset" >&2
  exit 1
fi

CS_MESSAGE="docs(agents): reflect context update for ${TARGET_PATH}"
if [ -n "$CHECK_NAME" ]; then
  CS_MESSAGE="docs(agents): reflect ${CHECK_NAME} guardrail in ${TARGET_PATH}"
fi

# Always create a DRAFT changeset (NEVER pass --submit) so folder owners review
# and approve harness/guide updates like normal code.
echo "opening draft changeset: ${GS_BIN_PATH} create --all --if-changed --message \"${CS_MESSAGE}\""
"$GS_BIN_PATH" create --all --if-changed --message "$CS_MESSAGE"
emit_output draft_created "true"
echo "created draft changeset for ${TARGET_PATH} (awaiting human owner review; never auto-submitted)."
