#!/usr/bin/env bash
# Reusable GitHub Actions CI bridge script for the /gitslice/automations/github-actions-ci
# standalone automation template.
#
# Triggered on `changeset.mirrored` (after Gitslice mirrors a draft changeset to
# refs/heads/<prefix><short-id> on GitHub), this script creates a Gitslice check
# run in `running` state, polls GitHub's Check Runs API for event.mirror.git_sha,
# and updates the Gitslice check to `passed` or `failed` (with GitHub's check
# details URL) so it can natively block `gs submit` via `required_checks`.
set -euo pipefail

CHECK_NAME="${INPUT_CHECK_NAME:-github-ci}"
REQUIRED_CHECKS="${INPUT_CHECKS:-}"
REPO_OVERRIDE="${INPUT_REPO:-}"
POLL_INTERVAL="${INPUT_POLL_INTERVAL_SECONDS:-15}"
STARTUP_TIMEOUT="${INPUT_STARTUP_TIMEOUT_SECONDS:-120}"
TOTAL_TIMEOUT="${INPUT_TIMEOUT_SECONDS:-840}"
IF_NO_CHECKS="${INPUT_IF_NO_CHECKS:-fail}"
SEVERITY="${INPUT_SEVERITY:-error}"
GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}"
GITHUB_API_URL="${GITHUB_API_URL%/}"
GITHUB_WEB_URL="${GITHUB_WEB_URL:-https://github.com}"
GITHUB_WEB_URL="${GITHUB_WEB_URL%/}"

# Validate numeric inputs.
is_pos_int() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ]; }
if ! is_pos_int "$POLL_INTERVAL" || [ "$POLL_INTERVAL" -gt 120 ]; then
  echo "invalid poll_interval_seconds: $POLL_INTERVAL (expected integer 1..120)" >&2
  exit 2
fi
if ! is_pos_int "$STARTUP_TIMEOUT" || [ "$STARTUP_TIMEOUT" -gt 600 ]; then
  echo "invalid startup_timeout_seconds: $STARTUP_TIMEOUT (expected integer 1..600)" >&2
  exit 2
fi
if ! is_pos_int "$TOTAL_TIMEOUT" || [ "$TOTAL_TIMEOUT" -gt 900 ]; then
  echo "invalid timeout_seconds: $TOTAL_TIMEOUT (expected integer 1..900)" >&2
  exit 2
fi

case "$IF_NO_CHECKS" in
  fail|pass) ;;
  *)
    echo "invalid if_no_checks: $IF_NO_CHECKS (expected 'fail' or 'pass')" >&2
    exit 2
    ;;
esac

case "$SEVERITY" in
  error|warn) ;;
  *)
    echo "invalid severity: $SEVERITY (expected 'error' or 'warn')" >&2
    exit 2
    ;;
esac

if [ -z "${GITSLICE_EVENT_FILE:-}" ] || [ ! -f "$GITSLICE_EVENT_FILE" ]; then
  echo "GITSLICE_EVENT_FILE is missing; github-actions-ci must be triggered by changeset.mirrored" >&2
  exit 1
fi

GIT_SHA="$(jq -r '.mirror.git_sha // empty' "$GITSLICE_EVENT_FILE")"
MIRROR_REF="$(jq -r '.mirror.ref // empty' "$GITSLICE_EVENT_FILE")"
OWNER="$(jq -r '.mirror.owner // empty' "$GITSLICE_EVENT_FILE")"
REPO="$(jq -r '.mirror.repo // empty' "$GITSLICE_EVENT_FILE")"

if [ -n "$REPO_OVERRIDE" ]; then
  OWNER="${REPO_OVERRIDE%%/*}"
  REPO="${REPO_OVERRIDE#*/}"
fi

if [ -z "$GIT_SHA" ]; then
  echo "event.mirror.git_sha is empty; ensure this automation listens to on: [changeset.mirrored]" >&2
  exit 1
fi
if [ -z "$OWNER" ] || [ -z "$REPO" ]; then
  echo "could not determine GitHub owner/repo from event.mirror (set input repo: owner/repo if needed)" >&2
  exit 1
fi

SHORT_SHA="${GIT_SHA:0:12}"
COMMIT_CHECKS_URL="${GITHUB_WEB_URL}/${OWNER}/${REPO}/commit/${GIT_SHA}/checks"
CHECK_RUN_ID=""
CHECK_FINALIZED=0

set_output() {
  local key="$1" val="$2"
  if command -v gs-auto >/dev/null 2>&1; then
    gs-auto set-output "$key" "$val" >/dev/null 2>&1 || true
  fi
}

update_check() {
  local status="$1" summary="$2" details_url="$3"
  if [ -n "$CHECK_RUN_ID" ] && command -v gs-auto >/dev/null 2>&1; then
    local args=(check update "$CHECK_RUN_ID" --status "$status" --summary "$summary")
    if [ -n "$details_url" ]; then
      args+=(--details-url "$details_url")
    fi
    gs-auto "${args[@]}" >/dev/null
    CHECK_FINALIZED=1
  fi
}

cleanup_on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$CHECK_FINALIZED" -eq 0 ] && [ -n "$CHECK_RUN_ID" ]; then
    update_check "errored" "GitHub Actions CI bridge exited unexpectedly (code ${rc}) for ${OWNER}/${REPO}@${SHORT_SHA}" "$COMMIT_CHECKS_URL" || true
  fi
}
trap cleanup_on_exit EXIT

set_output "git_sha" "$GIT_SHA"
set_output "repo" "${OWNER}/${REPO}"
if [ -n "$MIRROR_REF" ]; then
  set_output "ref" "$MIRROR_REF"
fi

if command -v gs-auto >/dev/null 2>&1; then
  gs-auto set-details-url "$COMMIT_CHECKS_URL" >/dev/null 2>&1 || true
  CREATE_OUT="$(gs-auto check create \
    --name "$CHECK_NAME" \
    --status running \
    --summary "Waiting for GitHub Actions on ${OWNER}/${REPO}@${SHORT_SHA}" \
    --details-url "$COMMIT_CHECKS_URL")"
  CHECK_RUN_ID="$(printf '%s' "$CREATE_OUT" | jq -r '.id // empty')"
  if [ -z "$CHECK_RUN_ID" ]; then
    echo "gs-auto check create did not return a check run id: $CREATE_OUT" >&2
    exit 1
  fi
fi

echo "polling GitHub Actions check runs for ${OWNER}/${REPO}@${SHORT_SHA} (ref: ${MIRROR_REF:-unknown})"
if [ -n "$REQUIRED_CHECKS" ]; then
  echo "requiring checks: ${REQUIRED_CHECKS}"
fi

# Parse comma-separated required checks into a JSON array (trimmed, non-empty).
REQUIRED_JSON="$(jq -cn --arg raw "$REQUIRED_CHECKS" '$raw | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)) | unique')"

fetch_check_runs() {
  local page=1
  local all_runs='[]'
  local tmp_body
  tmp_body="$(mktemp)"

  while [ "$page" -le 10 ]; do
    local url="${GITHUB_API_URL}/repos/${OWNER}/${REPO}/commits/${GIT_SHA}/check-runs?per_page=100&page=${page}"
    local curl_args=(-sS -o "$tmp_body" -w '%{http_code}'
      -H 'Accept: application/vnd.github+json'
      -H 'X-GitHub-Api-Version: 2022-11-28'
      -H 'User-Agent: gitslice-github-actions-ci')
    if [ -n "${GITHUB_TOKEN:-}" ]; then
      curl_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    fi

    local http_code
    if ! http_code="$(curl "${curl_args[@]}" "$url")"; then
      rm -f "$tmp_body"
      return 1
    fi
    if ! [[ "$http_code" =~ ^[0-9]{3}$ ]]; then
      rm -f "$tmp_body"
      return 1
    fi

    if [ "$http_code" -lt 200 ] || [ "$http_code" -ge 300 ]; then
      local gh_msg
      gh_msg="$(jq -r '.message // empty' "$tmp_body" 2>/dev/null || true)"
      echo "GitHub API returned HTTP ${http_code} for ${OWNER}/${REPO}@${SHORT_SHA}${gh_msg:+: $gh_msg}" >&2
      rm -f "$tmp_body"
      return 2
    fi

    local page_runs page_count
    if ! page_runs="$(jq -c '.check_runs // []' "$tmp_body" 2>/dev/null)"; then
      echo "GitHub API returned invalid JSON for ${OWNER}/${REPO}@${SHORT_SHA} (retrying)" >&2
      rm -f "$tmp_body"
      return 1
    fi
    if ! page_count="$(printf '%s' "$page_runs" | jq 'length' 2>/dev/null)" || ! [[ "$page_count" =~ ^[0-9]+$ ]]; then
      rm -f "$tmp_body"
      return 1
    fi
    if ! all_runs="$(jq -cn --argjson a "$all_runs" --argjson b "$page_runs" '$a + $b' 2>/dev/null)"; then
      rm -f "$tmp_body"
      return 1
    fi

    if [ "$page_count" -lt 100 ]; then
      break
    fi
    page=$((page + 1))
  done

  rm -f "$tmp_body"
  printf '%s' "$all_runs"
}

START_TS="$(date +%s)"
CONSECUTIVE_ERRORS=0

while true; do
  NOW_TS="$(date +%s)"
  ELAPSED=$((NOW_TS - START_TS))

  if RUNS_JSON="$(fetch_check_runs)"; then
    CONSECUTIVE_ERRORS=0
  else
    rc=$?
    CONSECUTIVE_ERRORS=$((CONSECUTIVE_ERRORS + 1))
    if [ "$CONSECUTIVE_ERRORS" -ge 5 ] || [ "$ELAPSED" -ge "$TOTAL_TIMEOUT" ]; then
      SUMMARY="Failed to query GitHub Actions check runs for ${OWNER}/${REPO}@${SHORT_SHA} after ${CONSECUTIVE_ERRORS} attempts"
      echo "$SUMMARY" >&2
      set_output "outcome" "errored"
      update_check "errored" "$SUMMARY" "$COMMIT_CHECKS_URL"
      exit 1
    fi
    sleep "$POLL_INTERVAL"
    continue
  fi

  # Keep only the latest check run (highest .id) per check name, then apply any
  # required-check filter and summarize pending/passed/failed counts.
  EVAL_JSON="$(jq -cn \
    --argjson runs "$RUNS_JSON" \
    --argjson req "$REQUIRED_JSON" '
    ($runs | sort_by(.id) | reduce .[] as $r ({}; .[$r.name] = $r) | [.[]]) as $latest |
    (if ($req | length) > 0 then
      ($latest | map(select(.name as $n | $req | index($n) != null)))
    else
      $latest
    end) as $selected |
    ($req | map(select(. as $n | ($selected | map(.name) | index($n)) == null))) as $missing |
    ($selected | map(select(.status != "completed"))) as $pending |
    ($selected | map(select(.status == "completed" and ((.conclusion // "") | IN("success", "neutral", "skipped"))))) as $passed |
    ($selected | map(select(.status == "completed" and ((.conclusion // "") | IN("success", "neutral", "skipped") | not)))) as $failed |
    {
      total: ($selected | length),
      missing: $missing,
      pending_count: ($pending | length),
      pending_names: ($pending | map(.name) | sort),
      passed_count: ($passed | length),
      passed_names: ($passed | map(.name) | sort),
      failed_count: ($failed | length),
      failed_details: ($failed | sort_by(.name) | map("\(.name) [\(.conclusion // "unknown")]")),
      first_failed_url: (($failed | sort_by(.name) | .[0] | (.html_url // .details_url // "")) // ""),
      first_url: (($selected | sort_by(.name) | .[0] | (.html_url // .details_url // "")) // "")
    }
  ')"

  TOTAL="$(printf '%s' "$EVAL_JSON" | jq -r '.total')"
  MISSING_COUNT="$(printf '%s' "$EVAL_JSON" | jq -r '.missing | length')"
  PENDING_COUNT="$(printf '%s' "$EVAL_JSON" | jq -r '.pending_count')"
  PASSED_COUNT="$(printf '%s' "$EVAL_JSON" | jq -r '.passed_count')"
  FAILED_COUNT="$(printf '%s' "$EVAL_JSON" | jq -r '.failed_count')"

  # Case 1: Nothing registered yet (or named required checks haven't appeared yet).
  if [ "$TOTAL" -eq 0 ] || [ "$MISSING_COUNT" -gt 0 ]; then
    if [ "$ELAPSED" -ge "$STARTUP_TIMEOUT" ]; then
      if [ "$TOTAL" -eq 0 ] && [ "$IF_NO_CHECKS" = "pass" ]; then
        SUMMARY="No GitHub Actions check runs triggered for ${OWNER}/${REPO}@${SHORT_SHA} (if_no_checks=pass)"
        echo "$SUMMARY"
        set_output "outcome" "passed"
        set_output "total_checks" "0"
        set_output "failed_checks" "0"
        update_check "passed" "$SUMMARY" "$COMMIT_CHECKS_URL"
        exit 0
      fi
      if [ "$MISSING_COUNT" -gt 0 ]; then
        MISSING_LIST="$(printf '%s' "$EVAL_JSON" | jq -r '.missing | join(", ")')"
        SUMMARY="Timed out after ${ELAPSED}s waiting for required GitHub Actions checks to start: ${MISSING_LIST}"
      else
        SUMMARY="No GitHub Actions check runs appeared for ${OWNER}/${REPO}@${SHORT_SHA} within ${STARTUP_TIMEOUT}s"
      fi
      echo "$SUMMARY" >&2
      set_output "total_checks" "$TOTAL"
      set_output "failed_checks" "$FAILED_COUNT"
      if [ "$SEVERITY" = "warn" ]; then
        set_output "outcome" "warn"
        update_check "passed" "Warning: ${SUMMARY}" "$COMMIT_CHECKS_URL"
        exit 0
      fi
      set_output "outcome" "failed"
      update_check "failed" "$SUMMARY" "$COMMIT_CHECKS_URL"
      exit 1
    fi
    echo "waiting for GitHub Actions to start (${ELAPSED}s/${STARTUP_TIMEOUT}s, found=${TOTAL}, missing=${MISSING_COUNT})..."
    sleep "$POLL_INTERVAL"
    continue
  fi

  # Case 2: All target check runs are present and completed.
  if [ "$PENDING_COUNT" -eq 0 ]; then
    set_output "total_checks" "$TOTAL"
    set_output "failed_checks" "$FAILED_COUNT"

    if [ "$FAILED_COUNT" -eq 0 ]; then
      PASSED_NAMES="$(printf '%s' "$EVAL_JSON" | jq -r '.passed_names | join(", ")')"
      SUMMARY="GitHub Actions passed (${PASSED_COUNT}/${TOTAL}: ${PASSED_NAMES})"
      echo "$SUMMARY"
      set_output "outcome" "passed"
      update_check "passed" "$SUMMARY" "$COMMIT_CHECKS_URL"
      exit 0
    fi

    FAILED_DETAILS="$(printf '%s' "$EVAL_JSON" | jq -r '.failed_details | join(", ")')"
    DETAILS_URL="$(printf '%s' "$EVAL_JSON" | jq -r '.first_failed_url')"
    if [ -z "$DETAILS_URL" ]; then
      DETAILS_URL="$COMMIT_CHECKS_URL"
    fi
    SUMMARY="GitHub Actions failed (${FAILED_COUNT}/${TOTAL} failed: ${FAILED_DETAILS})"
    echo "$SUMMARY" >&2
    if [ "$SEVERITY" = "warn" ]; then
      set_output "outcome" "warn"
      update_check "passed" "Warning: ${SUMMARY}" "$DETAILS_URL"
      exit 0
    fi
    set_output "outcome" "failed"
    update_check "failed" "$SUMMARY" "$DETAILS_URL"
    exit 1
  fi

  # Case 3: Still waiting for in-progress check runs.
  if [ "$ELAPSED" -ge "$TOTAL_TIMEOUT" ]; then
    PENDING_NAMES="$(printf '%s' "$EVAL_JSON" | jq -r '.pending_names | join(", ")')"
    SUMMARY="Timed out after ${ELAPSED}s waiting for GitHub Actions checks: ${PENDING_NAMES}"
    echo "$SUMMARY" >&2
    set_output "total_checks" "$TOTAL"
    set_output "failed_checks" "$FAILED_COUNT"
    if [ "$SEVERITY" = "warn" ]; then
      set_output "outcome" "warn"
      update_check "passed" "Warning: ${SUMMARY}" "$COMMIT_CHECKS_URL"
      exit 0
    fi
    set_output "outcome" "failed"
    update_check "failed" "$SUMMARY" "$COMMIT_CHECKS_URL"
    exit 1
  fi

  PENDING_NAMES="$(printf '%s' "$EVAL_JSON" | jq -r '.pending_names | join(", ")')"
  echo "waiting (${ELAPSED}s/${TOTAL_TIMEOUT}s): ${PASSED_COUNT} passed, ${FAILED_COUNT} failed, ${PENDING_COUNT} pending (${PENDING_NAMES})"
  sleep "$POLL_INTERVAL"
done
