#!/usr/bin/env bash
# Reusable validation script for the //gitslice/automations/validate-config
# standalone automation template.
#
# Downloads a pinned (or latest) gs CLI release from gitslice.io/releases,
# verifies its SHA-256 checksum against checksums.txt, and validates all
# .gitslice/ configuration files in the checked-out folder as either errors
# (failing CI) or advisory warnings (passing CI).
set -euo pipefail

GS_VERSION="${INPUT_GS_VERSION:-v0.4.47}"
SEVERITY="${INPUT_SEVERITY:-error}"
TARGET="${INPUT_TARGET:-local}"
TARGET_PATH="${INPUT_PATH:-.}"
KIND="${INPUT_KIND:-all}"
STRICT_SERVER="${INPUT_STRICT_SERVER:-false}"
RELEASE_BASE_URL="${GS_RELEASE_BASE_URL:-https://gitslice.io/releases}"

VERSION_RE='^(latest|v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?)$'
if [[ ! "$GS_VERSION" =~ $VERSION_RE ]]; then
  echo "invalid gs_version: $GS_VERSION (expected 'latest' or vX.Y.Z)" >&2
  exit 2
fi

case "$SEVERITY" in
  error|warn) ;;
  *)
    echo "invalid severity: $SEVERITY (expected 'error' or 'warn')" >&2
    exit 2
    ;;
esac

case "$TARGET" in
  local|server|both) ;;
  *)
    echo "invalid target: $TARGET (expected 'local', 'server', or 'both')" >&2
    exit 2
    ;;
esac

case "$KIND" in
  all|automations|checks|owners|merge|template) ;;
  *)
    echo "invalid kind: $KIND (expected 'all', 'automations', 'checks', 'owners', 'merge', or 'template')" >&2
    exit 2
    ;;
esac

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    echo "neither sha256sum nor shasum is available to verify checksums" >&2
    exit 1
  fi
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

RESOLVED_VERSION="$GS_VERSION"
GS_BIN_PATH="${GS_BIN:-}"

if [ -z "$GS_BIN_PATH" ]; then
  if [ "$RESOLVED_VERSION" = "latest" ]; then
    LATEST_JSON="$(curl -fsSL --retry 3 --retry-delay 2 "${RELEASE_BASE_URL}/latest.json")"
    RESOLVED_VERSION="$(printf '%s' "$LATEST_JSON" | sed -nE 's/.*"tag"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)"
    if [ -z "$RESOLVED_VERSION" ] || [[ ! "$RESOLVED_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
      echo "could not resolve latest gs release tag from ${RELEASE_BASE_URL}/latest.json" >&2
      exit 1
    fi
  fi

  RAW_OS="$(uname -s)"
  case "$RAW_OS" in
    Linux)  OS="linux" ;;
    Darwin) OS="darwin" ;;
    *)
      echo "unsupported OS for validate-config template: $RAW_OS" >&2
      exit 1
      ;;
  esac

  RAW_ARCH="$(uname -m)"
  case "$RAW_ARCH" in
    x86_64|amd64)  ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *)
      echo "unsupported architecture for validate-config template: $RAW_ARCH" >&2
      exit 1
      ;;
  esac

  ARCHIVE="gs_${OS}_${ARCH}.tar.gz"
  BASE_DL="${RELEASE_BASE_URL}/download/${RESOLVED_VERSION}"

  echo "downloading gs ${RESOLVED_VERSION} (${OS}/${ARCH}) from ${BASE_DL}"
  curl -fsSL --retry 3 --retry-delay 2 "${BASE_DL}/checksums.txt" -o "${TMP_DIR}/checksums.txt"
  curl -fsSL --retry 3 --retry-delay 2 "${BASE_DL}/${ARCHIVE}" -o "${TMP_DIR}/${ARCHIVE}"

  WANT_SHA="$(awk -v name="$ARCHIVE" '$2 == name || $2 == "*" name {print $1; exit}' "${TMP_DIR}/checksums.txt")"
  if [ -z "$WANT_SHA" ]; then
    echo "checksum for ${ARCHIVE} not found in ${BASE_DL}/checksums.txt" >&2
    exit 1
  fi
  GOT_SHA="$(sha256_of "${TMP_DIR}/${ARCHIVE}")"
  if [ "$GOT_SHA" != "$WANT_SHA" ]; then
    echo "checksum mismatch for ${ARCHIVE}: got ${GOT_SHA}, want ${WANT_SHA}" >&2
    exit 1
  fi

  tar -xzf "${TMP_DIR}/${ARCHIVE}" -C "${TMP_DIR}"
  if [ -x "${TMP_DIR}/gs" ]; then
    GS_BIN_PATH="${TMP_DIR}/gs"
  else
    GS_BIN_PATH="$(find "${TMP_DIR}" -maxdepth 3 -type f -name gs -perm -u+x | head -n 1)"
  fi
  if [ -z "$GS_BIN_PATH" ] || [ ! -x "$GS_BIN_PATH" ]; then
    echo "gs executable not found inside ${ARCHIVE}" >&2
    exit 1
  fi
fi

if command -v gs-auto >/dev/null 2>&1; then
  gs-auto set-output gs_version "$RESOLVED_VERSION" || true
  gs-auto set-output severity "$SEVERITY" || true
  gs-auto set-output target "$TARGET" || true
fi

if ! "$GS_BIN_PATH" validate --help >/dev/null 2>&1; then
  echo "gs ${RESOLVED_VERSION} does not support 'gs validate' yet; pin a newer gs_version that includes unified config validation." >&2
  exit 1
fi

ARGS=(validate "--severity=${SEVERITY}" "--target=${TARGET}")
if [ "$KIND" != "all" ]; then
  ARGS+=("--kind=${KIND}")
fi
if [ "$STRICT_SERVER" = "true" ]; then
  ARGS+=("--strict-server")
fi
ARGS+=("$TARGET_PATH")

echo "running: gs ${ARGS[*]}"
"$GS_BIN_PATH" "${ARGS[@]}"
