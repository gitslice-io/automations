#!/usr/bin/env bash
# First-party reusable automation: //gitslice/automations/cloudflare-deploy
#
# Builds and deploys a Cloudflare Worker project from the caller's folder
# checkout inside the curated `node` container runtime using HTTP-Gate.
# CLOUDFLARE_API_TOKEN arrives sealed and is unwrapped exclusively for
# api.cloudflare.com (no `reveal:` or `egress: direct` required).
set -euo pipefail

account_id="${INPUT_ACCOUNT_ID:?account_id input is required}"
[[ "$account_id" =~ ^[0-9a-fA-F]{32}$ ]] || {
  echo "account_id must be a 32-character hexadecimal Cloudflare account ID" >&2
  exit 1
}

directory="${INPUT_DIRECTORY:-.}"
if [[ "$directory" = /* || "$directory" == *".."* ]]; then
  echo "directory must be a relative path inside the caller folder (got: $directory)" >&2
  exit 1
fi
if [ ! -d "$directory" ]; then
  echo "directory does not exist in checkout: $directory" >&2
  exit 1
fi

mode="${INPUT_MODE:-deploy}"
install_cmd="${INPUT_INSTALL_COMMAND:-npm ci --no-audit --no-fund --loglevel=error}"
build_cmd="${INPUT_BUILD_COMMAND:-}"
env_name="${INPUT_ENVIRONMENT:-}"
config_file="${INPUT_CONFIG:-}"
deploy_msg="${INPUT_MESSAGE:-gitslice automation ${GITSLICE_AUTOMATION_ID:-cloudflare-deploy}}"
healthcheck_url="${INPUT_HEALTHCHECK_URL:-}"

export CLOUDFLARE_ACCOUNT_ID="$account_id"
export WRANGLER_SEND_METRICS=false
export CI=1

cd "$directory"

if [ -n "$install_cmd" ] && [ "$install_cmd" != "none" ]; then
  echo "+ $install_cmd"
  bash -euo pipefail -c "$install_cmd"
fi

if [ -n "$build_cmd" ]; then
  echo "+ $build_cmd"
  bash -euo pipefail -c "$build_cmd"
fi

args=()
if [ -n "$config_file" ]; then
  args+=(-c "$config_file")
fi
if [ -n "$env_name" ]; then
  args+=(--env "$env_name")
fi

run_wrangler() {
  local out status=0
  out="$(npx --no-install wrangler "$@" 2>&1)" || status=$?
  # Never leak any accidental token-bearing lines.
  echo "$out" | grep -v -i -E 'authorization:|bearer ' || true
  if [ "$status" -ne 0 ]; then
    return "$status"
  fi
  WRANGLER_LAST_OUTPUT="$out"
}

WRANGLER_LAST_OUTPUT=""
version_id=""
deployment_url=""

case "$mode" in
  deploy)
    run_wrangler deploy "${args[@]}" --message "$deploy_msg"
    version_id="$(echo "$WRANGLER_LAST_OUTPUT" | sed -n 's/.*Current Version ID: *\([0-9a-f-]\{36\}\).*/\1/p' | tail -1)"
    deployment_url="$(echo "$WRANGLER_LAST_OUTPUT" | grep -oE 'https://[A-Za-z0-9._-]+\.(workers\.dev|pages\.dev)[^ ]*' | tail -1 || true)"
    ;;
  versions-upload)
    run_wrangler versions upload "${args[@]}" --message "$deploy_msg"
    version_id="$(echo "$WRANGLER_LAST_OUTPUT" | sed -n 's/.*Worker Version ID: *\([0-9a-f-]\{36\}\).*/\1/p' | tail -1)"
    deployment_url="$(echo "$WRANGLER_LAST_OUTPUT" | grep -oE 'https://[A-Za-z0-9._-]+\.(workers\.dev|pages\.dev)[^ ]*' | tail -1 || true)"
    ;;
  dry-run)
    run_wrangler deploy "${args[@]}" --dry-run
    ;;
  *)
    echo "unsupported mode: $mode (expected deploy, versions-upload, or dry-run)" >&2
    exit 1
    ;;
esac

if [ -n "$healthcheck_url" ] && [ "$mode" = "deploy" ]; then
  if [[ "$healthcheck_url" != https://* ]]; then
    echo "healthcheck_url must start with https://" >&2
    exit 1
  fi
  echo "checking $healthcheck_url ..."
  curl -fsS -o /dev/null --retry 3 --retry-all-errors "$healthcheck_url"
  echo "$healthcheck_url answered OK"
  if [ -z "$deployment_url" ]; then
    deployment_url="$healthcheck_url"
  fi
fi

if command -v gs-auto >/dev/null 2>&1; then
  [ -n "$version_id" ] && gs-auto set-output version_id "$version_id" || true
  [ -n "$deployment_url" ] && gs-auto set-output deployment_url "$deployment_url" || true
  [ -n "$deployment_url" ] && gs-auto set-details-url "$deployment_url" || true
fi

echo "cloudflare-deploy ($mode) complete${version_id:+ (version $version_id)}"
