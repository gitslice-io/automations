#!/usr/bin/env bash
# First-party reusable automation: /gitslice/automations/codeintel-scip
# (also shared by /gitslice/automations/codeintel-scip-ts)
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

case "$INDEXER" in
  go|typescript|python|rust|custom) ;;
  *)
    echo "unsupported indexer: $INDEXER (expected go, typescript, python, rust, or custom)" >&2
    exit 2
    ;;
esac

if [ -n "$SLICE" ] && [[ ! "$SLICE" =~ ^[A-Za-z0-9_-]+[/:][A-Za-z0-9_-]+$ ]]; then
  echo "invalid slice reference: $SLICE (expected account/slice or account:slice)" >&2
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

if [ -z "$BRIDGE_URL" ] && [ "$HAS_GS_AUTO" -eq 0 ] && [ -z "$FALLBACK_TOKEN" ]; then
  echo "not inside a Gitslice automation run and GS_CODEINTEL_TOKEN is not set; skipping SCIP upload"
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
mkdir -p "$TMP_DIR/bin"

set_output() {
  local key="$1" val="$2"
  if [ "$HAS_GS_AUTO" -eq 1 ] && [ -n "$val" ]; then
    gs-auto set-output "$key" "$val" >/dev/null 2>&1 || true
  fi
}

url_encode() {
  local raw="$1"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$raw" | jq -sRr @uri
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
      echo "go toolchain not found in PATH (use /gitslice/automations/codeintel-scip with runtime: go)" >&2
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
      echo "node/npm/npx not found in PATH (use /gitslice/automations/codeintel-scip-ts with runtime: node)" >&2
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
    if [ -n "$TS_ENTRY" ]; then
      echo "== indexing TypeScript/JavaScript with cached @sourcegraph/scip-typescript"
      node "$TS_ENTRY" "${TS_ARGS[@]}" "${EXTRA_ARGS[@]}"
    else
      echo "== indexing TypeScript/JavaScript with @sourcegraph/scip-typescript@${TS_SCIP_VER}"
      run_npm_with_retry "npx @sourcegraph/scip-typescript@${TS_SCIP_VER}" \
        env \
          NPM_CONFIG_LEGACY_PEER_DEPS=true \
          NPM_CONFIG_AUDIT=false \
          NPM_CONFIG_FUND=false \
          NPM_CONFIG_FETCH_RETRIES="${NPM_CONFIG_FETCH_RETRIES:-5}" \
          npx --yes "@sourcegraph/scip-typescript@${TS_SCIP_VER}" "${TS_ARGS[@]}" "${EXTRA_ARGS[@]}"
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

emit_index_outputs_from_json() {
  local raw_json="$1"
  if ! command -v jq >/dev/null 2>&1 || [ -z "$raw_json" ]; then
    return 0
  fi
  local obj
  obj="$(printf '%s' "$raw_json" | jq -c '.codeintel // .' 2>/dev/null || true)"
  if [ -z "$obj" ] || [ "$obj" = "null" ]; then
    return 0
  fi
  local id slice commit idx_name docs syms occs
  id="$(printf '%s' "$obj" | jq -r '.id // empty' 2>/dev/null || true)"
  slice="$(printf '%s' "$obj" | jq -r '.slice // empty' 2>/dev/null || true)"
  commit="$(printf '%s' "$obj" | jq -r '.commit_id // empty' 2>/dev/null || true)"
  idx_name="$(printf '%s' "$obj" | jq -r '.indexer_name // empty' 2>/dev/null || true)"
  docs="$(printf '%s' "$obj" | jq -r 'if .document_count != null then (.document_count | tostring) else empty end' 2>/dev/null || true)"
  syms="$(printf '%s' "$obj" | jq -r 'if .symbol_count != null then (.symbol_count | tostring) else empty end' 2>/dev/null || true)"
  occs="$(printf '%s' "$obj" | jq -r 'if .occurrence_count != null then (.occurrence_count | tostring) else empty end' 2>/dev/null || true)"

  set_output index_id "$id"
  set_output slice "$slice"
  set_output commit_id "$commit"
  set_output indexer_name "$idx_name"
  set_output document_count "$docs"
  set_output symbol_count "$syms"
  set_output occurrence_count "$occs"

  if [ -n "$id" ]; then
    echo "uploaded SCIP index ${id} for ${slice:-slice} @ ${commit:0:19} (${docs:-0} files, ${syms:-0} symbols, ${occs:-0} occurrences, indexer=${idx_name:-$INDEXER})"
  fi
}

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
  local http_code=""

  # 1. Prefer the dedicated run-scoped /codeintel bridge endpoint when available.
  if [ -n "$BRIDGE_URL" ] && command -v curl >/dev/null 2>&1; then
    http_code="$(curl -sS -o "$body_file" -w '%{http_code}' \
      -X POST \
      -H "Content-Type: application/gzip" \
      --data-binary "@$UPLOAD_FILE" \
      "${BRIDGE_URL}/codeintel${suffix}" 2>/dev/null || echo "000")"
    if [ "$http_code" -ge 200 ] && [ "$http_code" -lt 300 ]; then
      emit_index_outputs_from_json "$(cat "$body_file")"
      return 0
    fi
    if [ "$http_code" != "404" ] && [ "$http_code" != "000" ]; then
      echo "run-scoped SCIP upload failed (HTTP ${http_code}): $(cat "$body_file")" >&2
      return 1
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
    http_code="$(curl -sS -o "$body_file" -w '%{http_code}' \
      -X PUT \
      -H "Content-Type: application/octet-stream" \
      --data-binary "@$UPLOAD_FILE" \
      "${BRIDGE_URL}/artifacts/${art_name}${suffix}")"
    if [ "$http_code" -ge 200 ] && [ "$http_code" -lt 300 ]; then
      emit_index_outputs_from_json "$(cat "$body_file")"
      return 0
    fi
    echo "SCIP artifact upload failed (HTTP ${http_code}): $(cat "$body_file")" >&2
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
