#!/usr/bin/env bash
# Reusable GitHub Actions CI bridge script for the //gitslice/automations/github-actions-ci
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

MAX_LOG_BYTES="${GITHUB_ACTIONS_MAX_LOG_BYTES:-524288}"
MAX_FAILED_CHECK_DETAILS="${GITHUB_ACTIONS_MAX_FAILED_CHECKS:-10}"

scrub_secrets() {
  if [ -z "${GITHUB_TOKEN:-}" ]; then
    cat
    return 0
  fi
  SCRUB_TOKEN="$GITHUB_TOKEN" awk '
    BEGIN { tok = ENVIRON["SCRUB_TOKEN"]; tok_len = length(tok) }
    {
      line = $0
      if (tok_len > 0) {
        out = ""
        while ((idx = index(line, tok)) > 0) {
          out = out substr(line, 1, idx - 1) "***"
          line = substr(line, idx + tok_len)
        }
        line = out line
      }
      print line
    }
  '
}

sanitize_url() {
  local raw="$1"
  local clean="${raw%%\?*}"
  clean="${clean%%#*}"
  printf '%s' "$clean" | scrub_secrets
}

truncate_text() {
  local text="$1" max_len="$2"
  if [ "${#text}" -gt "$max_len" ]; then
    printf '%s...' "${text:0:$((max_len - 3))}"
  else
    printf '%s' "$text"
  fi
}

one_line_text() {
  local text="$1" max_len="$2"
  local cleaned
  cleaned="$(printf '%s' "$text" | tr '\r\n\t' '   ' | sed -E 's/  +/ /g; s/^ +//; s/ +$//' | scrub_secrets)"
  truncate_text "$cleaned" "$max_len"
}

fetch_check_runs() {
  local page=1
  local all_runs='[]'
  local tmp_body
  tmp_body="$(mktemp)"

  while [ "$page" -le 10 ]; do
    local url="${GITHUB_API_URL}/repos/${OWNER}/${REPO}/commits/${GIT_SHA}/check-runs?per_page=100&page=${page}"
    local curl_args=(-sS --connect-timeout 10 --max-time 30 -o "$tmp_body" -w '%{http_code}'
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

fetch_github_json() {
  local url="$1" out_file="$2"
  local curl_args=(-sS --connect-timeout 5 --max-time 10 -o "$out_file" -w '%{http_code}'
    -H 'Accept: application/vnd.github+json'
    -H 'X-GitHub-Api-Version: 2022-11-28'
    -H 'User-Agent: gitslice-github-actions-ci')
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    curl_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  fi
  local http_code
  if ! http_code="$(curl "${curl_args[@]}" "$url" 2>/dev/null)"; then
    return 1
  fi
  if ! [[ "$http_code" =~ ^[0-9]{3}$ ]]; then
    return 1
  fi
  printf '%s' "$http_code"
}

LAST_HTTP_CODE=""
LAST_TRUNCATED=0
LAST_CURL_ERR=""

# Fetch a URL without following redirects, capping downloaded bytes to max_bytes.
# When send_auth="0", Authorization is never sent (used for redirect targets).
fetch_bounded_http() {
  local url="$1" send_auth="$2" out_headers="$3" out_body="$4" max_bytes="$5"
  LAST_HTTP_CODE=""
  LAST_TRUNCATED=0
  LAST_CURL_ERR=""

  local err_file
  err_file="$(mktemp)"
  local curl_args=(-sS --connect-timeout 5 --max-time 10 -D "$out_headers"
    -H 'User-Agent: gitslice-github-actions-ci')
  if [ "$send_auth" = "1" ]; then
    curl_args+=(-H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28')
    if [ -n "${GITHUB_TOKEN:-}" ]; then
      curl_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    fi
  fi

  local cap_plus_one=$((max_bytes + 1))
  local curl_rc=0
  set +e
  curl "${curl_args[@]}" "$url" 2>"$err_file" | head -c "$cap_plus_one" > "$out_body"
  curl_rc="${PIPESTATUS[0]}"
  set -e

  local body_size=0
  if [ -f "$out_body" ]; then
    body_size="$(wc -c < "$out_body" | tr -d '[:space:]')"
  fi

  if [ "$body_size" -gt "$max_bytes" ]; then
    LAST_TRUNCATED=1
    local tmp_trim
    tmp_trim="$(mktemp)"
    head -c "$max_bytes" "$out_body" > "$tmp_trim"
    mv "$tmp_trim" "$out_body"
    # curl exiting 23 (CURLE_WRITE_ERROR) or 141 (SIGPIPE) is expected when head stops reading.
    if [ "$curl_rc" -eq 23 ] || [ "$curl_rc" -eq 141 ]; then
      curl_rc=0
    fi
  fi

  if [ -f "$out_headers" ]; then
    LAST_HTTP_CODE="$(awk 'toupper($1) ~ /^HTTP\// { code = $2 } END { print code }' "$out_headers" | tr -d '\r[:space:]')"
  fi

  if [ "$curl_rc" -ne 0 ] && [ -z "$LAST_HTTP_CODE" ]; then
    LAST_CURL_ERR="$(head -n 1 "$err_file" 2>/dev/null | tr -d '\r' | cut -c 1-200 | scrub_secrets || true)"
    rm -f "$err_file"
    return 1
  fi

  rm -f "$err_file"
  if ! [[ "$LAST_HTTP_CODE" =~ ^[0-9]{3}$ ]]; then
    return 1
  fi
  return 0
}

extract_location_header() {
  local headers_file="$1"
  awk '
    {
      raw = $0
      sub(/\r$/, "", raw)
      low = tolower(raw)
      if (index(low, "location:") == 1) {
        val = substr(raw, 10)
        sub(/^[ \t]+/, "", val)
        loc = val
      }
    }
    END { print loc }
  ' "$headers_file"
}

format_job_log_excerpt() {
  local max_lines="${1:-100}"
  local tail_lines="${2:-35}"
  local esc
  esc="$(printf '\033')"
  tr -d '\r' \
    | LC_ALL=C sed -E \
      -e '1s/^\xef\xbb\xbf//' \
      -e "s/${esc}\[[0-9;?]*[ -\/]*[@-~]//g" \
      -e 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z ?//' \
    | scrub_secrets \
    | awk -v max_lines="$max_lines" -v tail_lines="$tail_lines" '
      {
        line = $0
        if (length(line) > 400) {
          line = substr(line, 1, 400) " ...[truncated]"
        }
        n++
        lines[n] = line
        if (line ~ /--- FAIL:/ ||
            line ~ /^FAIL([ \t:]|$)/ ||
            line ~ /##\[error\]/ ||
            line ~ /(^|[^A-Za-z0-9_])(Error|error|ERROR):/ ||
            line ~ /(^|[^A-Za-z0-9_])(panic|fatal error):/ ||
            line ~ /AssertionError|FAILURES|Process completed with exit code [1-9]/) {
          is_err[n] = 1
        }
      }
      END {
        if (n == 0) exit 0
        if (n <= max_lines) {
          for (i = 1; i <= n; i++) print lines[i]
          exit 0
        }

        tail_start = n - tail_lines + 1
        if (tail_start < 1) tail_start = 1
        for (i = tail_start; i <= n; i++) {
          keep[i] = 1
        }

        kept = n - tail_start + 1
        budget = max_lines - kept
        if (budget > 0) {
          for (i = 1; i < tail_start && budget > 0; i++) {
            if (is_err[i]) {
              lo = i - 2; if (lo < 1) lo = 1
              hi = i + 6; if (hi >= tail_start) hi = tail_start - 1
              for (j = lo; j <= hi && budget > 0; j++) {
                if (!keep[j]) {
                  keep[j] = 1
                  budget--
                }
              }
            }
          }
        }

        prev = 0
        for (i = 1; i <= n; i++) {
          if (keep[i]) {
            if (prev == 0 && i > 1) {
              printf "... (%d earlier lines omitted) ...\n", i - 1
            } else if (prev > 0 && i > prev + 1) {
              printf "... (%d lines omitted) ...\n", i - prev - 1
            }
            print lines[i]
            prev = i
          }
        }
      }
    '
}

FAILURE_SUMMARY_SNIPPET=""

append_summary_part() {
  local part="$1"
  if [ -z "$part" ]; then
    return 0
  fi
  if [ -z "$FAILURE_SUMMARY_SNIPPET" ]; then
    FAILURE_SUMMARY_SNIPPET="$part"
  elif [ "${#FAILURE_SUMMARY_SNIPPET}" -lt 550 ]; then
    FAILURE_SUMMARY_SNIPPET="${FAILURE_SUMMARY_SNIPPET} | ${part}"
  fi
}

# Print detailed diagnostics for failed check runs (steps, annotations, best-effort log tail)
# and populate FAILURE_SUMMARY_SNIPPET with a concise summary for `gs check`.
report_failed_check_runs() {
  local eval_json="$1"
  FAILURE_SUMMARY_SNIPPET=""

  local failed_runs_count
  failed_runs_count="$(printf '%s' "$eval_json" | jq -r '.failed_runs | length' 2>/dev/null || echo 0)"
  if ! [[ "$failed_runs_count" =~ ^[0-9]+$ ]] || [ "$failed_runs_count" -eq 0 ]; then
    return 0
  fi

  local limit="$failed_runs_count"
  if [ "$limit" -gt "$MAX_FAILED_CHECK_DETAILS" ]; then
    limit="$MAX_FAILED_CHECK_DETAILS"
  fi

  local i=0
  while [ "$i" -lt "$limit" ]; do
    local run_json job_id run_name run_conclusion run_url out_title out_summary out_text
    run_json="$(printf '%s' "$eval_json" | jq -c ".failed_runs[${i}]")"
    job_id="$(printf '%s' "$run_json" | jq -r '.id // empty')"
    run_name="$(printf '%s' "$run_json" | jq -r '.name // "unknown"')"
    run_conclusion="$(printf '%s' "$run_json" | jq -r '.conclusion // "unknown"')"
    run_url="$(printf '%s' "$run_json" | jq -r '.html_url // empty')"
    out_title="$(printf '%s' "$run_json" | jq -r '.output_title // empty')"
    out_summary="$(printf '%s' "$run_json" | jq -r '.output_summary // empty')"
    out_text="$(printf '%s' "$run_json" | jq -r '.output_text // empty')"

    echo "========================================================================" >&2
    printf 'Failed GitHub Actions check: %s [%s]\n' "$run_name" "$run_conclusion" >&2
    if [ -n "$run_url" ]; then
      printf 'URL: %s\n' "$(sanitize_url "$run_url")" >&2
    fi
    if [ -n "$out_title" ]; then
      printf 'Output title: %s\n' "$(one_line_text "$out_title" 256)" >&2
    fi
    if [ -n "$out_summary" ]; then
      printf 'Output summary:\n%s\n' "$(printf '%s' "$out_summary" | scrub_secrets | head -c 1024)" >&2
    fi
    if [ -n "$out_text" ]; then
      printf 'Output text:\n%s\n' "$(printf '%s' "$out_text" | scrub_secrets | head -c 2048)" >&2
    fi

    local job_step_snippet=""
    local job_ann_snippet=""
    local job_log_snippet=""

    if [[ "$job_id" =~ ^[0-9]+$ ]]; then
      # 1. Fetch failed step names & numbers from /actions/jobs/{job_id}.
      local tmp_job job_code
      tmp_job="$(mktemp)"
      if job_code="$(fetch_github_json "${GITHUB_API_URL}/repos/${OWNER}/${REPO}/actions/jobs/${job_id}" "$tmp_job")"; then
        if [ "$job_code" -ge 200 ] && [ "$job_code" -lt 300 ]; then
          local failed_steps_fmt failed_step_names
          failed_steps_fmt="$(jq -r '
            (.steps // [])
            | map(select((.conclusion // "") != "" and ((.conclusion // "") | IN("success", "neutral", "skipped") | not)))
            | map("  - #\(.number // "?") \(.name // "unnamed") [\(.conclusion // "unknown")]")
            | join("\n")
          ' "$tmp_job" 2>/dev/null || true)"
          failed_step_names="$(jq -r '
            (.steps // [])
            | map(select((.conclusion // "") != "" and ((.conclusion // "") | IN("success", "neutral", "skipped") | not)))
            | map(.name // "unnamed")
            | .[:3]
            | join(", ")
          ' "$tmp_job" 2>/dev/null || true)"
          if [ -n "$failed_steps_fmt" ]; then
            echo "Failed steps:" >&2
            printf '%s\n' "$failed_steps_fmt" | scrub_secrets >&2
            job_step_snippet="$(one_line_text "$failed_step_names" 140)"
          fi
        else
          printf 'Job step details unavailable (HTTP %s)\n' "$job_code" >&2
        fi
      else
        echo "Job step details unavailable (request failed)" >&2
      fi
      rm -f "$tmp_job"

      # 2. Fetch failure/warning annotations from /check-runs/{check_run_id}/annotations.
      local tmp_ann ann_code
      tmp_ann="$(mktemp)"
      if ann_code="$(fetch_github_json "${GITHUB_API_URL}/repos/${OWNER}/${REPO}/check-runs/${job_id}/annotations?per_page=30" "$tmp_ann")"; then
        if [ "$ann_code" -ge 200 ] && [ "$ann_code" -lt 300 ]; then
          local ann_fmt ann_summary_raw
          ann_fmt="$(jq -r '
            if type == "array" then . else [] end
            | map(select((.annotation_level // "") | IN("failure", "warning")))
            | sort_by(if .annotation_level == "failure" then 0 else 1 end)
            | .[:30]
            | map(
                (if ((.path // "") != "" and (.path // "") != ".github") then
                  "\(.path)" + (if (((.start_line // 0) | tonumber? // 0) > 0) then ":\(.start_line)" else "" end) + " "
                else "" end) as $loc |
                (if (.title // "") != "" then "(\(.title)) " else "" end) as $title |
                ((.message // "") | gsub("\r"; "") | if length > 500 then .[0:497] + "..." else . end) as $msg |
                "  - [\(.annotation_level)] \($loc)\($title)\($msg)"
              )
            | join("\n")
          ' "$tmp_ann" 2>/dev/null || true)"
          ann_summary_raw="$(jq -r '
            if type == "array" then . else [] end
            | map(select((.annotation_level // "") | IN("failure", "warning")))
            | sort_by(if .annotation_level == "failure" then 0 else 1 end)
            | .[:2]
            | map(
                (if (.title // "") != "" then "\(.title): " else "" end) +
                ((.message // "") | gsub("[\r\n]+"; " ") | if length > 140 then .[0:137] + "..." else . end)
              )
            | join("; ")
          ' "$tmp_ann" 2>/dev/null || true)"
          if [ -n "$ann_fmt" ]; then
            echo "Annotations:" >&2
            printf '%s\n' "$ann_fmt" | scrub_secrets >&2
            job_ann_snippet="$(one_line_text "$ann_summary_raw" 260)"
          fi
        else
          printf 'Check-run annotations unavailable (HTTP %s)\n' "$ann_code" >&2
        fi
      else
        echo "Check-run annotations unavailable (request failed)" >&2
      fi
      rm -f "$tmp_ann"

      # 3. Best-effort fetch of /actions/jobs/{job_id}/logs (bounded timeout & bytes,
      #    explicit redirect without Authorization, never printing SAS query params).
      local tmp_hdr tmp_log logs_url redirect_count=0
      tmp_hdr="$(mktemp)"
      tmp_log="$(mktemp)"
      logs_url="${GITHUB_API_URL}/repos/${OWNER}/${REPO}/actions/jobs/${job_id}/logs"
      local cur_url="$logs_url"
      local send_auth="1"
      local log_ok=0
      local log_diag=""

      while [ "$redirect_count" -le 2 ]; do
        : > "$tmp_hdr"
        : > "$tmp_log"
        if ! fetch_bounded_http "$cur_url" "$send_auth" "$tmp_hdr" "$tmp_log" "$MAX_LOG_BYTES"; then
          if [ "$redirect_count" -gt 0 ]; then
            log_diag="redirect to $(sanitize_url "$cur_url") failed${LAST_CURL_ERR:+: ${LAST_CURL_ERR}}"
          else
            log_diag="request failed${LAST_CURL_ERR:+: ${LAST_CURL_ERR}}"
          fi
          break
        fi

        case "$LAST_HTTP_CODE" in
          2??)
            log_ok=1
            break
            ;;
          301|302|303|307|308)
            local next_loc
            next_loc="$(extract_location_header "$tmp_hdr")"
            if [ -z "$next_loc" ]; then
              log_diag="HTTP ${LAST_HTTP_CODE} without Location header"
              break
            fi
            if ! [[ "$next_loc" =~ ^https?:// ]]; then
              log_diag="HTTP ${LAST_HTTP_CODE} with unsupported redirect scheme"
              break
            fi
            cur_url="$next_loc"
            # Never forward Authorization: Bearer $GITHUB_TOKEN to redirect targets.
            send_auth="0"
            redirect_count=$((redirect_count + 1))
            if [ "$redirect_count" -gt 2 ]; then
              log_diag="too many redirects (last: $(sanitize_url "$cur_url"))"
              break
            fi
            ;;
          *)
            local err_detail=""
            if [ -s "$tmp_log" ]; then
              local raw_err
              raw_err="$(jq -r '.message // empty' "$tmp_log" 2>/dev/null || true)"
              if [ -z "$raw_err" ]; then
                raw_err="$(head -c 200 "$tmp_log" 2>/dev/null || true)"
              fi
              err_detail="$(one_line_text "$raw_err" 160)"
            fi
            if [ "$redirect_count" -gt 0 ]; then
              log_diag="redirect to $(sanitize_url "$cur_url") returned HTTP ${LAST_HTTP_CODE}${err_detail:+: ${err_detail}}"
            else
              log_diag="HTTP ${LAST_HTTP_CODE}${err_detail:+: ${err_detail}}"
            fi
            break
            ;;
        esac
      done

      if [ "$log_ok" -eq 1 ] && [ -s "$tmp_log" ]; then
        local excerpt
        excerpt="$(format_job_log_excerpt 100 35 < "$tmp_log" || true)"
        if [ -n "$excerpt" ]; then
          if [ "$LAST_TRUNCATED" -eq 1 ]; then
            printf 'Failure log excerpt (download capped at %s bytes):\n' "$MAX_LOG_BYTES" >&2
          else
            echo "Failure log excerpt:" >&2
          fi
          printf '%s\n' "$excerpt" >&2
          if [ -z "$job_ann_snippet" ]; then
            local key_line
            key_line="$(printf '%s\n' "$excerpt" | awk '
              /--- FAIL:|^FAIL([ \t:]|$)|##\[error\]|(^|[^A-Za-z0-9_])(Error|error|ERROR|panic|fatal error):|AssertionError/ {
                print; exit
              }
            ' || true)"
            if [ -z "$key_line" ]; then
              key_line="$(printf '%s\n' "$excerpt" | awk 'NF { last = $0 } END { print last }' || true)"
            fi
            job_log_snippet="$(one_line_text "$key_line" 200)"
          fi
        fi
      elif [ -n "$log_diag" ]; then
        printf 'Job log unavailable (%s)\n' "$log_diag" >&2
      fi
      rm -f "$tmp_hdr" "$tmp_log"
    fi

    # Build concise summary snippet for this failed check run.
    local run_snippet=""
    if [ -n "$job_step_snippet" ]; then
      run_snippet="step: ${job_step_snippet}"
    fi
    if [ -n "$job_ann_snippet" ]; then
      run_snippet="${run_snippet:+${run_snippet}; }${job_ann_snippet}"
    elif [ -n "$job_log_snippet" ]; then
      run_snippet="${run_snippet:+${run_snippet}; }${job_log_snippet}"
    elif [ -n "$out_title" ]; then
      run_snippet="${run_snippet:+${run_snippet}; }$(one_line_text "$out_title" 140)"
    fi
    if [ -n "$run_snippet" ]; then
      if [ "$failed_runs_count" -gt 1 ]; then
        append_summary_part "${run_name}: ${run_snippet}"
      else
        append_summary_part "$run_snippet"
      fi
    fi

    i=$((i + 1))
  done

  if [ "$failed_runs_count" -gt "$limit" ]; then
    printf '... (%d additional failed check runs omitted)\n' "$((failed_runs_count - limit))" >&2
  fi
  echo "========================================================================" >&2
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
      failed_runs: ($failed | sort_by(.name) | map({
        id: .id,
        name: .name,
        conclusion: (.conclusion // "unknown"),
        html_url: (.html_url // .details_url // ""),
        output_title: ((.output.title // "") | if length > 512 then .[0:512] else . end),
        output_summary: ((.output.summary // "") | if length > 1536 then .[0:1536] else . end),
        output_text: ((.output.text // "") | if length > 2560 then .[0:2560] else . end)
      })),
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
    else
      DETAILS_URL="$(sanitize_url "$DETAILS_URL")"
    fi
    report_failed_check_runs "$EVAL_JSON" || true
    SUMMARY="GitHub Actions failed (${FAILED_COUNT}/${TOTAL} failed: ${FAILED_DETAILS})"
    if [ -n "$FAILURE_SUMMARY_SNIPPET" ]; then
      SUMMARY="$(truncate_text "${SUMMARY} | ${FAILURE_SUMMARY_SNIPPET}" 800)"
    fi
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
    if [ "$FAILED_COUNT" -gt 0 ]; then
      report_failed_check_runs "$EVAL_JSON" || true
    fi
    SUMMARY="Timed out after ${ELAPSED}s waiting for GitHub Actions checks: ${PENDING_NAMES}"
    if [ -n "$FAILURE_SUMMARY_SNIPPET" ]; then
      SUMMARY="$(truncate_text "${SUMMARY} | ${FAILURE_SUMMARY_SNIPPET}" 800)"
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

  PENDING_NAMES="$(printf '%s' "$EVAL_JSON" | jq -r '.pending_names | join(", ")')"
  echo "waiting (${ELAPSED}s/${TOTAL_TIMEOUT}s): ${PASSED_COUNT} passed, ${FAILED_COUNT} failed, ${PENDING_COUNT} pending (${PENDING_NAMES})"
  sleep "$POLL_INTERVAL"
done
