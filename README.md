# Official First-Party Gitslice Automations (`gitslice/automations`)

Standalone reusable automation templates published by Gitslice so any folder
in any account can integrate with external platforms in a few lines of YAML—with
**sealed secrets** and **caller-bounded network allowlists** (zero `reveal:` or
`egress: direct` required).

Each template lives as a standalone `<name>.yaml` file directly in
`//gitslice/automations` (outside `.gitslice/`), with its worker modules under
`workers/` and container bash scripts under `scripts/`.

## Catalog (`@v2.0.0`)

| Template | Reference | Secret slot | Network hosts | Outputs |
| --- | --- | --- | --- | --- |
| **Slack Notify** | `//gitslice/automations/slack-notify@v2.0.0` | `SLACK_WEBHOOK_PATH` | `hooks.slack.com` | `delivered` |
| **GitHub Actions Dispatch** | `//gitslice/automations/github-dispatch@v2.0.0` | `GITHUB_TOKEN` | `api.github.com` | `dispatched_url`, `mode` |
| **GitHub Actions CI Bridge** | `//gitslice/automations/github-actions-ci@v2.0.0` | `GITHUB_TOKEN` | `api.github.com` | `git_sha`, `repo`, `ref`, `outcome`, `total_checks`, `failed_checks` |
| **Validate Config** | `//gitslice/automations/validate-config@v2.0.0` | _(none)_ | `gitslice.io`, `api.gitslice.io` | `gs_version`, `severity`, `target` |
| **Linear Issue Sync** | `//gitslice/automations/linear-sync@v2.0.0` | `LINEAR_API_KEY` | `api.linear.app` | `issue_keys`, `issue_urls`, `synced_count` |
| **Vercel Deploy** | `//gitslice/automations/vercel-deploy@v2.0.0` | `VERCEL_DEPLOY_HOOK_PATH` | `api.vercel.com` | `job_id`, `job_state` |
| **Cloudflare Deploy** | `//gitslice/automations/cloudflare-deploy@v2.0.0` | `CLOUDFLARE_API_TOKEN` | `api.cloudflare.com`, `registry.npmjs.org` | `version_id`, `deployment_url` |
| **Cloudflare Ops** | `//gitslice/automations/cloudflare-ops` | `CLOUDFLARE_API_TOKEN` | `api.cloudflare.com` | `worker_count`, `latest_version_id`, `deployment_id`, `deleted`, `purge_id` |
| **Forbid Dependencies** | `//gitslice/automations/forbid-deps` | _(none)_ | _(none)_ | `violations_count`, `checked_files`, `skipped_files`, `truncated`, `status` |
| **SCIP Code Intelligence (Go)** | `//gitslice/automations/codeintel-scip` | _(none — automatic per-run token)_ | `proxy.golang.org`, `sum.golang.org`, `storage.googleapis.com` | `index_id`, `slice`, `commit_id`, `indexer_name`, `document_count`, `symbol_count`, `occurrence_count` |
| **SCIP Code Intelligence (TypeScript/JS)** | `//gitslice/automations/codeintel-scip-ts` | _(none — automatic per-run token)_ | `registry.npmjs.org` | `index_id`, `slice`, `commit_id`, `indexer_name`, `document_count`, `symbol_count`, `occurrence_count`, `mode` |
| **SCIP Code Intelligence (Java/Kotlin/Android)** | `//gitslice/automations/codeintel-scip-jvm` | _(none — automatic per-run token)_ | _(container network)_ | `index_id`, `slice`, `commit_id`, `indexer_name`, `document_count`, `symbol_count`, `occurrence_count`, `mode` |
| **SCIP Code Intelligence (Rust/Cargo)** | `//gitslice/automations/codeintel-scip-rust` | _(none — automatic per-run token)_ | _(container network)_ | `index_id`, `slice`, `commit_id`, `indexer_name`, `document_count`, `symbol_count`, `occurrence_count`, `mode` |
| **SCIP Code Intelligence (Swift / Xcode)** | `//gitslice/automations/codeintel-scip-swift` | _(none — automatic per-run token)_ | _(macOS host runner)_ | `index_id`, `slice`, `commit_id`, `indexer_name`, `document_count`, `symbol_count`, `occurrence_count`, `mode` |

Inspect any template's full input schema, secrets, network hosts, and available
tags from the CLI:

```bash
gs auto inspect //gitslice/automations/slack-notify@v2.0.0
```

---

## Quick Examples

### 1. Slack Notify (`slack-notify`)

Store the path portion after `https://hooks.slack.com/services/` (for example
`T00000000/B00000000/XXXXXXXXXXXXXXXXXXXXXXXX`) in a folder secret named
`SLACK_WEBHOOK_PATH` (or map your own secret name in `secrets:`):

```yaml
# //acme/app/.gitslice/automations.yaml
version: 1
automations:
  notify-landings:
    on: [push]
    secrets: [SLACK_WEBHOOK_PATH]
    network: [hooks.slack.com]
    action:
      uses: //gitslice/automations/slack-notify@v2.0.0
      with:
        status: success
        include_files: true
```

### 2. GitHub Actions Dispatch (`github-dispatch`)

Trigger a GitHub Actions workflow or `repository_dispatch` from Gitslice with a
fine-grained PAT (`actions: write` or `contents: write`) stored in `GITHUB_TOKEN`:

```yaml
version: 1
automations:
  trigger-gh-release:
    on: [tag.created]
    secrets: [GITHUB_TOKEN]
    network: [api.github.com]
    action:
      uses: //gitslice/automations/github-dispatch@v2.0.0
      with:
        owner: acme
        repo: app-mirror
        mode: workflow_dispatch
        workflow: release.yml
        ref: main
```

### 3. GitHub Actions CI Bridge (`github-actions-ci`)

Wait for GitHub Actions check runs on a mirrored draft changeset commit and
report an automation-owned Gitslice check that can block `gs submit`:

```yaml
version: 1
automations:
  github-ci:
    on: [changeset.mirrored]
    checks: [github-ci]
    secrets:
      GITHUB_TOKEN: GITHUB_MIRROR_TOKEN
    network: [api.github.com]
    action:
      uses: //gitslice/automations/github-actions-ci@v2.0.0
      with:
        check_name: github-ci
        # checks: "test,lint"
```

### 4. Validate `.gitslice/` Config (`validate-config`)

Validate `.gitslice/` config files in CI using a pinned `gs` CLI release:

```yaml
version: 1
automations:
  validate-gitslice-config:
    on: [changeset.created, changeset.updated]
    paths: ["**/.gitslice/*.yaml"]
    network: [gitslice.io, api.gitslice.io]
    action:
      uses: //gitslice/automations/validate-config@v2.0.0
      with:
        severity: error
        target: local
```

### 5. Linear Issue Sync (`linear-sync`)

Automatically find Linear issue keys like `ENG-123` in changeset titles and
descriptions, attach the Gitslice changeset link, post a status comment, and
optionally move the issue to `In Review` or `Done`:

```yaml
version: 1
automations:
  linear-on-submit:
    on: [changeset.submitted]
    secrets: [LINEAR_API_KEY]
    network: [api.linear.app]
    action:
      uses: //gitslice/automations/linear-sync@v2.0.0
      with:
        team_prefix: ENG
        target_state: Done
```

### 6. Vercel Deploy (`vercel-deploy`)

Store the path after `https://api.vercel.com/v1/integrations/deploy/` (for
example `prj_xxxxxxxxxxxx/YYYYYYYYYY`) in `VERCEL_DEPLOY_HOOK_PATH`:

```yaml
version: 1
automations:
  deploy-frontend:
    on: [push]
    paths: [web/**]
    secrets: [VERCEL_DEPLOY_HOOK_PATH]
    network: [api.vercel.com]
    action:
      uses: //gitslice/automations/vercel-deploy@v2.0.0
      with:
        project_url: https://app.acme.com
```

### 7. Cloudflare Workers Deploy (`cloudflare-deploy`)

Build and deploy a Worker with `wrangler` inside Gitslice's curated `node`
container runtime:

```yaml
version: 1
automations:
  deploy-worker:
    on: [push, manual]
    secrets: [CLOUDFLARE_API_TOKEN]
    network: [api.cloudflare.com, registry.npmjs.org, api.acme.com]
    action:
      uses: //gitslice/automations/cloudflare-deploy@v2.0.0
      with:
        account_id: "0123456789abcdef0123456789abcdef"
        directory: worker
        build_command: npm run build
        environment: production
        healthcheck_url: https://api.acme.com/healthz
```

### 7b. Cloudflare Day-2 Operations (`cloudflare-ops`)

Run stateless Cloudflare REST API operations (`selftest`, `list-versions`,
`rollback-worker`, `delete-worker`, `purge-cache`) inside a fast zero-container
Dynamic Worker with a sealed `CLOUDFLARE_API_TOKEN`:

```yaml
version: 1
automations:
  delete-worker:
    on: [manual]
    manual:
      roles: [admin]
      confirm: "Permanently delete the retired Worker?"
    secrets: [CLOUDFLARE_API_TOKEN]
    network: [api.cloudflare.com]
    action:
      uses: //gitslice/automations/cloudflare-ops
      with:
        account_id: "0123456789abcdef0123456789abcdef"
        operation: delete-worker
        protected_workers: "acme-web,acme-api"
```

### 8. Forbid Dependencies (`forbid-deps`)

Enforce directory and package dependency boundaries on changed files across Go,
TypeScript/JavaScript, Python, Rust, and module manifests (`go.mod`,
`package.json`, `Cargo.toml`, `pyproject.toml`) inside a fast zero-container
Worker with inline line annotations. Canonical repo directories in `forbid`
automatically resolve Go module paths, npm package names, and Cargo crate names
from their nearest enclosing manifest (including subdirectories such as
`//acme/server/postgres`):

```yaml
# //acme/.gitslice/automations.yaml
version: 1
automations:
  forbid-server-from-cli:
    on: [changeset.created, changeset.updated]
    paths: ["cli/**", "client/**"]
    checks: [forbid-deps]
    action:
      uses: //gitslice/automations/forbid-deps
      with:
        from: "cli/**, client/**"
        forbid: |
          //acme/server
          //acme/vfs
        allow: "**/testdata/**"
        check_name: forbid-deps
        reason: "CLI and client packages must remain decoupled from server internals"
```

Pass `rules_json` to enforce multiple architectural boundaries in a single run.

### 9. SCIP Code Intelligence (`codeintel-scip`, `codeintel-scip-ts`, `codeintel-scip-jvm`, `codeintel-scip-rust` & `codeintel-scip-swift`)

Generate compiler-grade SCIP code intelligence indexes and upload them directly
to Gitslice CodeIntelService with **zero user tokens or folder secrets**—every
automation run authenticates automatically over its scoped run bridge:

```yaml
# //acme/app/.gitslice/automations.yaml
version: 1
automations:
  codeintel-go:
    on: [push, manual]
    paths: ["**/*.go", "**/go.mod", "**/go.sum"]
    network: [proxy.golang.org, sum.golang.org, storage.googleapis.com]
    action:
      uses: //gitslice/automations/codeintel-scip
```

For TypeScript/JavaScript projects, use `codeintel-scip-ts` (curated Node.js 22
container with incremental monorepo deltas and early-cutoff diff classification):

```yaml
# //acme/web/.gitslice/automations.yaml
version: 1
automations:
  codeintel-ts:
    on: [push, manual]
    paths: ["**/*.ts", "**/*.tsx", "package.json", "tsconfig.json"]
    network: [registry.npmjs.org]
    action:
      uses: //gitslice/automations/codeintel-scip-ts
      with:
        install_command: "pnpm install --frozen-lockfile"
```

For Java/Kotlin/Android Gradle projects, use `codeintel-scip-jvm` (`scip-java`
with incremental multi-module deltas and early-cutoff diff classification):

```yaml
# //acme/android/.gitslice/automations.yaml
version: 1
automations:
  codeintel-jvm:
    on: [push, manual]
    paths: ["**/*.kt", "**/*.java", "**/build.gradle*", "settings.gradle*", "gradle/**"]
    action:
      uses: //gitslice/automations/codeintel-scip-jvm
      with:
        path_prefix: android
```

For Rust/Cargo workspaces, use `codeintel-scip-rust` (`rust-analyzer scip` with
automatic binary provisioning/caching, warm `.cargo-home` isolation, and
CodeIntel v3 early-cutoff fast-path skipping for non-Rust or body-only edits):

```yaml
# //acme/crates/.gitslice/automations.yaml
version: 1
automations:
  codeintel-rust:
    on: [push, manual]
    paths: ["**/*.rs", "**/Cargo.toml", "Cargo.lock", "rust-toolchain*", ".cargo/**"]
    action:
      uses: //gitslice/automations/codeintel-scip-rust
      with:
        path_prefix: crates
```

For SwiftPM and Xcode (iOS / macOS) projects, use `codeintel-scip-swift`
(`scip-swift` over Apple's `IndexStoreDB` + `SwiftSyntax`, with automatic macOS
universal binary provisioning, persistent `--cache-dir` caching, and CodeIntel
v3 early-cutoff fast-path skipping). Because `scip-swift` relies on macOS
`xcrun` / `libIndexStore.dylib` and Apple SDKs, run it on a macOS self-hosted
runner (`gs runner start --allow-host-exec --label macos`):

```yaml
# //acme/ios/.gitslice/automations.yaml
version: 1
automations:
  codeintel-swift:
    on: [push, manual]
    paths: ["**/*.swift", "**/Package.swift", "**/Package.resolved", "**/*.xcodeproj/project.pbxproj", "**/*.xcconfig"]
    action:
      uses: //gitslice/automations/codeintel-scip-swift
      runs_on: [macos]
      with:
        build_tool: xcodebuild
        scheme: MyApp
        destination: "generic/platform=iOS Simulator"
```

All five templates auto-resolve the target slice from the automation's folder
(pass `slice`, `workdir`, or `path_prefix` for monorepo subprojects) and emit
`index_id`, `slice`, `commit_id`, `indexer_name`, `document_count`,
`symbol_count`, and `occurrence_count` outputs (`codeintel-scip-ts`,
`codeintel-scip-jvm`, `codeintel-scip-rust`, and `codeintel-scip-swift` also
emit `mode`).

## Running Tests & Validation Locally

```bash
node --test test/*.test.mjs
gs validate --kind template .
```
