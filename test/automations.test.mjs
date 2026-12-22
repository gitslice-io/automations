import test from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { existsSync, mkdtempSync, mkdirSync, writeFileSync, chmodSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { gunzipSync, gzipSync } from "node:zlib";

import slackNotify, { buildSlackPayload } from "../workers/slack-notify.js";
import githubDispatch, { buildGitHubDispatchRequest } from "../workers/github-dispatch.js";
import linearSync, { extractLinearIssueKeys, buildLinearComment } from "../workers/linear-sync.js";
import vercelDeploy, { buildVercelHookUrl } from "../workers/vercel-deploy.js";

function makeMockGs({ secrets = {}, changeset = null } = {}) {
  const outputs = {};
  let detailsUrl = "";
  const gs = {
    secret(name) {
      if (!(name in secrets)) throw new Error(`missing secret ${name}`);
      return `gs-secret:v1:${name}`;
    },
    async setOutput(k, v) {
      outputs[k] = String(v);
    },
    async setDetailsUrl(u) {
      detailsUrl = String(u);
    },
    changeset: {
      async get() {
        return changeset;
      },
    },
    _outputs: outputs,
    _detailsUrl: () => detailsUrl,
  };
  return gs;
}

async function withMockFetch(handler, fn) {
  const orig = globalThis.fetch;
  globalThis.fetch = handler;
  try {
    return await fn();
  } finally {
    globalThis.fetch = orig;
  }
}

test("slack-notify formats changeset events and sends sealed webhook request", async () => {
  const event = {
    event: "changeset.submitted",
    sender: { username: "alice" },
    slice: { full_name: "acme/app", url: "https://gitslice.io/slices/acme/app" },
    changeset: {
      id: "cs_123",
      handle: "ab12cd34ef",
      title: "Ship billing <v2> & fixes",
      commit_id: "sha256:1234567890abcdef1234",
      url: "https://gitslice.io/cs/ab12cd34ef",
    },
    commit: {
      id: "sha256:1234567890abcdef1234",
      changed_paths: Array.from({ length: 12 }, (_, i) => `/acme/app/f${i}.go`),
    },
    inputs: {
      status: "success",
      title: "Deployed",
      mention: "<!here>",
      include_files: "true",
    },
  };

  const payload = buildSlackPayload(event);
  assert.equal(payload.attachments[0].color, "#16a34a");
  assert.match(payload.text, /Ship billing &lt;v2&gt; &amp; fixes/);
  const blocks = payload.attachments[0].blocks;
  assert.ok(blocks.some((b) => b.type === "context" && b.elements[0].text.includes("and 2 more")));
  assert.ok(blocks.some((b) => b.type === "actions" && b.elements[0].url === "https://gitslice.io/cs/ab12cd34ef"));

  const calls = [];
  const gs = makeMockGs({ secrets: { SLACK_WEBHOOK_PATH: "T1/B1/XXX" } });
  await withMockFetch(
    async (url, init) => {
      calls.push({ url, init });
      return new Response("ok", { status: 200 });
    },
    () => slackNotify.onEvent(event, gs),
  );

  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, "https://hooks.slack.com/services/gs-secret:v1:SLACK_WEBHOOK_PATH");
  assert.equal(new URL(calls[0].url).origin, "https://hooks.slack.com");
  assert.equal(gs._outputs.delivered, "true");
});

test("slack-notify throws on non-2xx Slack response", async () => {
  const gs = makeMockGs({ secrets: { SLACK_WEBHOOK_PATH: "T1/B1/BAD" } });
  await assert.rejects(
    withMockFetch(
      async () => new Response("invalid_token", { status: 403 }),
      () => slackNotify.onEvent({ event: "push", inputs: { message: "hi" } }, gs),
    ),
    /HTTP 403/,
  );
});

test("github-dispatch builds and sends workflow_dispatch and repository_dispatch", async () => {
  const wfEvent = {
    event: "tag.created",
    sender: { username: "alice" },
    slice: { full_name: "acme/app" },
    tag: { name: "v1.2.3", commit_id: "sha256:abcdef123456" },
    inputs: {
      owner: "acme",
      repo: "app-mirror",
      mode: "workflow_dispatch",
      workflow: "release.yml",
      ref: "main",
      payload_json: '{"env":"prod","dry_run":false}',
      include_event_context: "true",
    },
  };

  const calls = [];
  const gs = makeMockGs({ secrets: { GITHUB_TOKEN: "ghp_xxx" } });
  await withMockFetch(
    async (url, init) => {
      calls.push({ url, init });
      return new Response(null, { status: 204 });
    },
    () => githubDispatch.onEvent(wfEvent, gs),
  );

  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, "https://api.github.com/repos/acme/app-mirror/actions/workflows/release.yml/dispatches");
  assert.equal(calls[0].init.headers.Authorization, "Bearer gs-secret:v1:GITHUB_TOKEN");
  const sentBody = JSON.parse(calls[0].init.body);
  assert.equal(sentBody.ref, "main");
  assert.equal(sentBody.inputs.env, "prod");
  assert.equal(sentBody.inputs.dry_run, "false");
  assert.equal(sentBody.inputs.gitslice_tag, "v1.2.3");
  assert.equal(gs._detailsUrl(), "https://github.com/acme/app-mirror/actions/workflows/release.yml");
  assert.equal(gs._outputs.mode, "workflow_dispatch");

  const repoReq = buildGitHubDispatchRequest({
    event: "push",
    commit: { id: "sha256:11223344" },
    inputs: {
      owner: "acme",
      repo: "app-mirror",
      mode: "repository_dispatch",
      event_type: "gitslice-push",
      payload_json: '{"count":3}',
      include_event_context: "true",
    },
  });
  assert.equal(repoReq.url, "https://api.github.com/repos/acme/app-mirror/dispatches");
  assert.equal(repoReq.body.event_type, "gitslice-push");
  assert.equal(repoReq.body.client_payload.count, 3);
  assert.equal(repoReq.body.client_payload.gitslice_commit, "sha256:11223344");

  assert.throws(
    () => buildGitHubDispatchRequest({ inputs: { owner: "acme", repo: "app", mode: "workflow_dispatch" } }),
    /workflow is required/,
  );
  assert.throws(
    () => buildGitHubDispatchRequest({ inputs: { owner: "acme", repo: "app", mode: "repository_dispatch" } }),
    /event_type is required/,
  );
});

test("linear-sync detects keys, attaches link, comments, and transitions workflow state", async () => {
  const event = {
    event: "changeset.submitted",
    sender: { username: "bob" },
    slice: { full_name: "acme/core", url: "https://gitslice.io/slices/acme/core" },
    changeset: {
      id: "cs_99",
      handle: "ff00aa1122",
      title: "Fix retry loop (ENG-42)",
      commit_id: "sha256:deadbeef1234",
      url: "https://gitslice.io/cs/ff00aa1122",
    },
    inputs: {
      team_prefix: "ENG",
      target_state: "Done",
      post_comment: "true",
      attach_link: "true",
    },
  };

  const keys = extractLinearIssueKeys(event, { description: "Also closes ENG-42, eng-43 and OPS-9" });
  assert.deepEqual(keys, ["ENG-42", "ENG-43"]);
  assert.match(buildLinearComment(event), /\[ff00aa1122\]\(https:\/\/gitslice\.io\/cs\/ff00aa1122\)/);

  const gqlCalls = [];
  const gs = makeMockGs({
    secrets: { LINEAR_API_KEY: "lin_api_xxx" },
    changeset: { description: "Closes ENG-43" },
  });

  await withMockFetch(
    async (url, init) => {
      assert.equal(url, "https://api.linear.app/graphql");
      assert.equal(init.headers.Authorization, "gs-secret:v1:LINEAR_API_KEY");
      const req = JSON.parse(init.body);
      gqlCalls.push(req);
      if (req.query.includes("IssueByIdentifier")) {
        const id = req.variables.id;
        return new Response(
          JSON.stringify({
            data: {
              issue: {
                id: `uuid_${id}`,
                identifier: id,
                url: `https://linear.app/acme/issue/${id}`,
                state: { id: "st_prog", name: "In Progress" },
                team: { states: { nodes: [{ id: "st_prog", name: "In Progress" }, { id: "st_done", name: "Done" }] } },
              },
            },
          }),
          { status: 200 },
        );
      }
      return new Response(JSON.stringify({ data: { ok: { success: true } } }), { status: 200 });
    },
    () => linearSync.onEvent(event, gs),
  );

  // For each of 2 issues: query + attachment + comment + state update = 8 GraphQL calls.
  assert.equal(gqlCalls.length, 8);
  assert.equal(gs._outputs.issue_keys, "ENG-42,ENG-43");
  assert.equal(gs._outputs.synced_count, "2");
  assert.equal(gs._detailsUrl(), "https://linear.app/acme/issue/ENG-42");
});

test("linear-sync respects fail_if_none when no issue keys match", async () => {
  const gs = makeMockGs({ secrets: { LINEAR_API_KEY: "lin_api_xxx" } });
  await linearSync.onEvent({ event: "push", inputs: { fail_if_none: "false" } }, gs);
  assert.equal(gs._outputs.synced_count, "0");

  await assert.rejects(
    () => linearSync.onEvent({ event: "push", inputs: { fail_if_none: "true" } }, gs),
    /no Linear issue keys/,
  );
});

test("vercel-deploy calls sealed deploy hook URL and records outputs", async () => {
  const url = buildVercelHookUrl("/prj_abc/secret123", {
    build_cache: "disabled",
    custom_query: "target=staging",
  });
  assert.equal(url, "https://api.vercel.com/v1/integrations/deploy/prj_abc/secret123?buildCache=false&target=staging");

  const calls = [];
  const gs = makeMockGs({ secrets: { VERCEL_DEPLOY_HOOK_PATH: "prj_abc/secret123" } });
  await withMockFetch(
    async (reqUrl, init) => {
      calls.push({ reqUrl, init });
      return new Response(JSON.stringify({ job: { id: "dpl_job_777", state: "PENDING" } }), { status: 201 });
    },
    () =>
      vercelDeploy.onEvent(
        {
          event: "push",
          inputs: { project_url: "https://app.acme.com", build_cache: "disabled" },
        },
        gs,
      ),
  );

  assert.equal(calls.length, 1);
  assert.equal(
    calls[0].reqUrl,
    "https://api.vercel.com/v1/integrations/deploy/gs-secret:v1:VERCEL_DEPLOY_HOOK_PATH?buildCache=false",
  );
  assert.equal(gs._outputs.job_id, "dpl_job_777");
  assert.equal(gs._outputs.job_state, "PENDING");
  assert.equal(gs._detailsUrl(), "https://app.acme.com");
});

test("cloudflare-deploy.sh validates inputs, runs wrangler, and emits version_id & deployment_url", () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-cf-test-"));
  try {
    const binDir = join(dir, "bin");
    const appDir = join(dir, "worker");
    mkdirSync(binDir);
    mkdirSync(appDir);
    const outLog = join(dir, "gs-auto.log");

    // Mock npx (wrangler) and gs-auto on PATH.
    writeFileSync(
      join(binDir, "npx"),
      `#!/usr/bin/env bash
echo "MOCK_NPX args: $*"
echo "Uploaded my-worker (1.23 sec)"
echo "Deployed my-worker triggers (0.45 sec)"
echo "  https://my-worker.acme.workers.dev"
echo "Current Version ID: 11111111-2222-3333-4444-555555555555"
`,
    );
    chmodSync(join(binDir, "npx"), 0o755);

    writeFileSync(
      join(binDir, "gs-auto"),
      `#!/usr/bin/env bash
echo "$*" >> "${outLog}"
`,
    );
    chmodSync(join(binDir, "gs-auto"), 0o755);

    const scriptPath = resolve("scripts/cloudflare-deploy.sh");
    const res = spawnSync("bash", [scriptPath], {
      cwd: dir,
      encoding: "utf8",
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        CLOUDFLARE_API_TOKEN: "gs-secret:v1:cf",
        INPUT_ACCOUNT_ID: "0123456789abcdef0123456789abcdef",
        INPUT_DIRECTORY: "worker",
        INPUT_ENVIRONMENT: "production",
        INPUT_INSTALL_COMMAND: "none",
        INPUT_BUILD_COMMAND: "echo built-ok",
        INPUT_MODE: "deploy",
      },
    });
    assert.equal(res.status, 0, res.stderr + res.stdout);
    assert.match(res.stdout, /built-ok/);
    assert.match(res.stdout, /MOCK_NPX args: --no-install wrangler deploy --env production/);
    const gsAutoLog = readFileSync(outLog, "utf8");
    assert.match(gsAutoLog, /set-output version_id 11111111-2222-3333-4444-555555555555/);
    assert.match(gsAutoLog, /set-output deployment_url https:\/\/my-worker\.acme\.workers\.dev/);
    assert.match(gsAutoLog, /set-details-url https:\/\/my-worker\.acme\.workers\.dev/);

    // Path traversal rejection.
    const badDir = spawnSync("bash", [scriptPath], {
      cwd: dir,
      encoding: "utf8",
      env: {
        ...process.env,
        INPUT_ACCOUNT_ID: "0123456789abcdef0123456789abcdef",
        INPUT_DIRECTORY: "../escape",
      },
    });
    assert.notEqual(badDir.status, 0);
    assert.match(badDir.stderr, /relative path/);

    // Invalid account_id rejection.
    const badAcct = spawnSync("bash", [scriptPath], {
      cwd: dir,
      encoding: "utf8",
      env: {
        ...process.env,
        INPUT_ACCOUNT_ID: "not-hex",
      },
    });
    assert.notEqual(badAcct.status, 0);
    assert.match(badAcct.stderr, /32-character hexadecimal/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("validate-config.sh emits gs_version, severity, and target via gs-auto set-output", () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-validate-test-"));
  try {
    const binDir = join(dir, "bin");
    mkdirSync(binDir);
    const outLog = join(dir, "gs-auto.log");
    const mockGs = join(binDir, "gs");

    writeFileSync(
      mockGs,
      `#!/usr/bin/env bash
if [ "$1" = "validate" ] && [ "$2" = "--help" ]; then
  exit 0
fi
echo "MOCK_GS args: $*"
`,
    );
    chmodSync(mockGs, 0o755);

    writeFileSync(
      join(binDir, "gs-auto"),
      `#!/usr/bin/env bash
echo "$*" >> "${outLog}"
`,
    );
    chmodSync(join(binDir, "gs-auto"), 0o755);

    const scriptPath = resolve("scripts/validate-config.sh");
    const res = spawnSync("bash", [scriptPath], {
      cwd: dir,
      encoding: "utf8",
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GS_BIN: mockGs,
        INPUT_GS_VERSION: "v0.5.0",
        INPUT_SEVERITY: "warn",
        INPUT_TARGET: "local",
      },
    });
    assert.equal(res.status, 0, res.stderr + res.stdout);
    assert.match(res.stdout, /MOCK_GS args: validate --severity=warn --target=local \./);
    const gsAutoLog = readFileSync(outLog, "utf8");
    assert.match(gsAutoLog, /set-output gs_version v0\.5\.0/);
    assert.match(gsAutoLog, /set-output severity warn/);
    assert.match(gsAutoLog, /set-output target local/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

async function startMockHttpServer(handler) {
  const server = createServer(handler);
  await new Promise((resolveListen, rejectListen) => {
    server.once("error", rejectListen);
    server.listen(0, "127.0.0.1", () => resolveListen());
  });
  const addr = server.address();
  const baseUrl = `http://127.0.0.1:${addr.port}`;
  return {
    baseUrl,
    close: () => new Promise((resolveClose) => server.close(() => resolveClose())),
  };
}

function runBashAsync(scriptPath, { cwd, env }) {
  return new Promise((resolveRun, rejectRun) => {
    const child = spawn("bash", [scriptPath], { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString("utf8");
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString("utf8");
    });
    child.on("error", rejectRun);
    child.on("close", (code) => resolveRun({ status: code, stdout, stderr }));
  });
}

function setupGithubActionsFixture(dir) {
  const binDir = join(dir, "bin");
  mkdirSync(binDir);
  const gsAutoLog = join(dir, "gs-auto.jsonl");
  const eventFile = join(dir, "event.json");

  writeFileSync(
    eventFile,
    JSON.stringify({
      mirror: {
        owner: "acme",
        repo: "app",
        git_sha: "abcdef1234567890abcdef1234567890abcdef12",
        ref: "refs/heads/gitslice/cs-12345678",
      },
    }),
  );

  // Record every gs-auto invocation as a JSON array of argv so assertions can inspect exact flags.
  writeFileSync(
    join(binDir, "gs-auto"),
    `#!/usr/bin/env bash
node -e 'console.log(JSON.stringify(process.argv.slice(1)))' -- "$@" >> "${gsAutoLog}"
if [ "$1" = "check" ] && [ "$2" = "create" ]; then
  echo '{"id":"chk_mock_1"}'
fi
`,
  );
  chmodSync(join(binDir, "gs-auto"), 0o755);

  return { binDir, gsAutoLog, eventFile };
}

function readGsAutoCalls(gsAutoLog) {
  return readFileSync(gsAutoLog, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line));
}

const ghActionsScriptPath = fileURLToPath(new URL("../scripts/github-actions-ci.sh", import.meta.url));

test("github-actions-ci.sh forwards failed steps, annotations, and redirected log tail without leaking Authorization or SAS params", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-ghci-fail-"));
  const token = "ghp_super_secret_token_12345";
  const sasSecret = "SUPER_SECRET_SAS_SIG_999";
  let blobAuthHeader = "NOT_CALLED";
  let apiJobAuthHeader = "";

  const blobServer = await startMockHttpServer((req, res) => {
    blobAuthHeader = req.headers.authorization;
    res.writeHead(200, { "Content-Type": "text/plain; charset=utf-8" });
    const rawLog = [
      "\uFEFF2026-12-05T05:00:00.1234567Z ##[group]Run unit tests\r",
      "2026-12-05T05:00:01.0000000Z \x1b[36;1mgo test ./...\x1b[0m\r",
      `2026-12-05T05:00:02.0000000Z debug token echo: ${token}\r`,
      "2026-12-05T05:00:03.1111111Z \x1b[31m--- FAIL: TestSubmitConflict (0.04s)\x1b[0m\r",
      "2026-12-05T05:00:03.2222222Z     submit_test.go:42: expected status 200, got 409\r",
      "2026-12-05T05:00:03.3333333Z FAIL\tgitslice.io/gitslice/service\t0.421s\r",
      "2026-12-05T05:00:03.4444444Z ##[error]Process completed with exit code 1.\r",
    ].join("\n");
    res.end(rawLog);
  });

  const apiServer = await startMockHttpServer((req, res) => {
    if (req.url.startsWith("/repos/acme/app/commits/abcdef1234567890abcdef1234567890abcdef12/check-runs")) {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          check_runs: [
            {
              id: 9000,
              name: "Detect changed paths",
              status: "completed",
              conclusion: "success",
              html_url: "https://github.com/acme/app/actions/runs/1/job/9000",
            },
            {
              id: 9001,
              name: "Go tests and build",
              status: "completed",
              conclusion: "failure",
              html_url: "https://github.com/acme/app/actions/runs/1/job/9001",
              output: {
                title: "Go unit tests failed",
                summary: "1 test failed in service",
                text: `details mentioning ${token}`,
              },
            },
          ],
        }),
      );
      return;
    }
    if (req.url === "/repos/acme/app/actions/jobs/9001") {
      apiJobAuthHeader = req.headers.authorization || "";
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          id: 9001,
          steps: [
            { number: 1, name: "Check out repository", status: "completed", conclusion: "success" },
            { number: 2, name: "Run unit tests", status: "completed", conclusion: "failure" },
            { number: 3, name: "Build commands", status: "completed", conclusion: "skipped" },
          ],
        }),
      );
      return;
    }
    if (req.url === "/repos/acme/app/check-runs/9001/annotations?per_page=30") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify([
          {
            path: "service/submit_test.go",
            start_line: 42,
            annotation_level: "failure",
            title: "gitslice.io/gitslice/service TestSubmitConflict",
            message: "submit_test.go:42: expected status 200, got 409",
          },
          {
            path: ".github",
            start_line: 1,
            annotation_level: "warning",
            title: "deprecation",
            message: "minor runner warning",
          },
          {
            path: "README.md",
            start_line: 1,
            annotation_level: "notice",
            title: "info",
            message: "should be filtered out",
          },
        ]),
      );
      return;
    }
    if (req.url === "/repos/acme/app/actions/jobs/9001/logs") {
      res.writeHead(302, {
        Location: `${blobServer.baseUrl}/logs/job-9001.txt?sv=2026-01-01&sig=${sasSecret}`,
      });
      res.end();
      return;
    }
    res.writeHead(404, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ message: "Not Found" }));
  });

  try {
    const { binDir, gsAutoLog, eventFile } = setupGithubActionsFixture(dir);
    const res = await runBashAsync(ghActionsScriptPath, {
      cwd: dir,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GITSLICE_EVENT_FILE: eventFile,
        GITHUB_API_URL: apiServer.baseUrl,
        GITHUB_TOKEN: token,
        INPUT_POLL_INTERVAL_SECONDS: "1",
        INPUT_STARTUP_TIMEOUT_SECONDS: "5",
        INPUT_TIMEOUT_SECONDS: "15",
      },
    });

    assert.equal(res.status, 1);
    assert.equal(apiJobAuthHeader, `Bearer ${token}`);
    // Redirect target must NEVER receive Authorization header.
    assert.equal(blobAuthHeader, undefined);

    // Verify failed step names, annotations, check output, and cleaned log excerpt.
    assert.match(res.stderr, /Failed GitHub Actions check: Go tests and build \[failure\]/);
    assert.match(res.stderr, /URL: https:\/\/github\.com\/acme\/app\/actions\/runs\/1\/job\/9001/);
    assert.match(res.stderr, /Output title: Go unit tests failed/);
    assert.match(res.stderr, /#2 Run unit tests \[failure\]/);
    assert.match(res.stderr, /\[failure\] service\/submit_test\.go:42 \(gitslice\.io\/gitslice\/service TestSubmitConflict\) submit_test\.go:42: expected status 200, got 409/);
    assert.match(res.stderr, /\[warning\] \(deprecation\) minor runner warning/);
    assert.doesNotMatch(res.stderr, /should be filtered out/);
    assert.match(res.stderr, /--- FAIL: TestSubmitConflict \(0\.04s\)/);
    assert.match(res.stderr, /FAIL\tgitslice\.io\/gitslice\/service\t0\.421s/);
    // Timestamps and ANSI escapes must be stripped.
    assert.doesNotMatch(res.stderr, /2026-12-05T05:00:/);
    assert.doesNotMatch(res.stderr, /\x1b\[/);

    // Secrets and SAS query parameters must NEVER leak.
    const combinedOutput = res.stdout + "\n" + res.stderr + "\n" + readFileSync(gsAutoLog, "utf8");
    assert.doesNotMatch(combinedOutput, new RegExp(token));
    assert.doesNotMatch(combinedOutput, new RegExp(sasSecret));
    assert.doesNotMatch(combinedOutput, /sv=2026-01-01/);
    assert.match(res.stderr, /debug token echo: \*\*\*/);

    // Check update summary must include failed step and annotation snippet.
    const calls = readGsAutoCalls(gsAutoLog);
    const updateCall = calls.find((c) => c[0] === "check" && c[1] === "update");
    assert.ok(updateCall, "expected gs-auto check update call");
    const summaryIdx = updateCall.indexOf("--summary");
    assert.ok(summaryIdx >= 0);
    const summary = updateCall[summaryIdx + 1];
    assert.match(summary, /Go tests and build \[failure\]/);
    assert.match(summary, /step: Run unit tests/);
    assert.match(summary, /TestSubmitConflict/);
  } finally {
    await apiServer.close();
    await blobServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("github-actions-ci.sh falls back gracefully when redirected log host is egress-blocked (HTTP 403)", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-ghci-blocked-"));
  const token = "ghp_blocked_test_token_67890";
  const sasSecret = "BLOCKED_SAS_TOKEN_XYZ";
  let blobAuthHeader = "NOT_CALLED";

  const blobServer = await startMockHttpServer((req, res) => {
    blobAuthHeader = req.headers.authorization;
    res.writeHead(403, { "Content-Type": "text/plain" });
    res.end("productionresultssa0.blob.core.windows.net is not in the automation's network");
  });

  const apiServer = await startMockHttpServer((req, res) => {
    if (req.url.startsWith("/repos/acme/app/commits/abcdef1234567890abcdef1234567890abcdef12/check-runs")) {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          check_runs: [
            {
              id: 9002,
              name: "PostgreSQL e2e tests",
              status: "completed",
              conclusion: "failure",
              html_url: "https://github.com/acme/app/actions/runs/2/job/9002",
            },
          ],
        }),
      );
      return;
    }
    if (req.url === "/repos/acme/app/actions/jobs/9002") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          id: 9002,
          steps: [{ number: 4, name: "Run PostgreSQL, CLI, and RPC e2e tests", status: "completed", conclusion: "failure" }],
        }),
      );
      return;
    }
    if (req.url === "/repos/acme/app/check-runs/9002/annotations?per_page=30") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify([
          {
            path: ".github",
            start_line: 1,
            annotation_level: "failure",
            title: "gitslice.io/gitslice/tests/cli TestSubmitGate",
            message: "submit_test.go:88: expected blocked submit",
          },
        ]),
      );
      return;
    }
    if (req.url === "/repos/acme/app/actions/jobs/9002/logs") {
      res.writeHead(302, {
        Location: `${blobServer.baseUrl}/logs/job-9002.txt?sv=2026-01-01&sig=${sasSecret}`,
      });
      res.end();
      return;
    }
    res.writeHead(404);
    res.end();
  });

  try {
    const { binDir, gsAutoLog, eventFile } = setupGithubActionsFixture(dir);
    const res = await runBashAsync(ghActionsScriptPath, {
      cwd: dir,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GITSLICE_EVENT_FILE: eventFile,
        GITHUB_API_URL: apiServer.baseUrl,
        GITHUB_TOKEN: token,
        INPUT_POLL_INTERVAL_SECONDS: "1",
        INPUT_STARTUP_TIMEOUT_SECONDS: "5",
        INPUT_TIMEOUT_SECONDS: "15",
      },
    });

    assert.equal(res.status, 1);
    assert.equal(blobAuthHeader, undefined);
    // Failed steps and annotations must still be printed cleanly.
    assert.match(res.stderr, /#4 Run PostgreSQL, CLI, and RPC e2e tests \[failure\]/);
    assert.match(res.stderr, /\[failure\] \(gitslice\.io\/gitslice\/tests\/cli TestSubmitGate\) submit_test\.go:88: expected blocked submit/);
    // Diagnostic line should report the 403 block with sanitized URL (no query string).
    assert.match(res.stderr, /Job log unavailable \(redirect to http:\/\/127\.0\.0\.1:\d+\/logs\/job-9002\.txt returned HTTP 403: productionresultssa0\.blob\.core\.windows\.net is not in the automation's network\)/);
    assert.doesNotMatch(res.stderr + res.stdout, new RegExp(sasSecret));
    assert.doesNotMatch(res.stderr + res.stdout, /sv=2026-01-01/);
    assert.doesNotMatch(res.stderr + res.stdout, new RegExp(token));

    const calls = readGsAutoCalls(gsAutoLog);
    const updateCall = calls.find((c) => c[0] === "check" && c[1] === "update");
    assert.ok(updateCall);
    const summary = updateCall[updateCall.indexOf("--summary") + 1];
    assert.match(summary, /Run PostgreSQL, CLI, and RPC e2e tests/);
    assert.match(summary, /TestSubmitGate/);
  } finally {
    await apiServer.close();
    await blobServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("github-actions-ci.sh caps large job logs (>512 KiB) and redacts secrets across outputs", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-ghci-large-"));
  const token = "ghp_very+special.secret*token$99";

  // Build a >600 KiB log with an early failure marker and lots of filler lines.
  const logLines = [];
  for (let i = 1; i <= 120; i++) {
    logLines.push(`2026-12-05T05:10:00.0000000Z setup line ${i} padding ${"x".repeat(60)}`);
  }
  logLines.push("2026-12-05T05:10:01.0000000Z --- FAIL: TestEarlyRootCause (0.01s)");
  logLines.push(`2026-12-05T05:10:01.0000001Z     early_test.go:19: auth=${token} failed`);
  for (let i = 1; i <= 8500; i++) {
    logLines.push(`2026-12-05T05:10:02.0000000Z verbose filler line ${i} ${"y".repeat(60)}`);
  }
  const bigLog = logLines.join("\n") + "\n";
  assert.ok(Buffer.byteLength(bigLog, "utf8") > 524288, "fixture log should exceed 512 KiB");

  const apiServer = await startMockHttpServer((req, res) => {
    if (req.url.startsWith("/repos/acme/app/commits/abcdef1234567890abcdef1234567890abcdef12/check-runs")) {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          check_runs: [
            {
              id: 9003,
              name: "Go tests and build",
              status: "completed",
              conclusion: "timed_out",
              html_url: `https://github.com/acme/app/actions/runs/3/job/9003?secret=${token}`,
              output: { title: `Timeout ${token}`, summary: `Leak check ${token}` },
            },
          ],
        }),
      );
      return;
    }
    if (req.url === "/repos/acme/app/actions/jobs/9003") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ id: 9003, steps: [{ number: 5, name: "Run unit tests", conclusion: "timed_out" }] }));
      return;
    }
    if (req.url === "/repos/acme/app/check-runs/9003/annotations?per_page=30") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify([]));
      return;
    }
    if (req.url === "/repos/acme/app/actions/jobs/9003/logs") {
      res.writeHead(200, { "Content-Type": "text/plain" });
      res.end(bigLog);
      return;
    }
    res.writeHead(404);
    res.end();
  });

  try {
    const { binDir, gsAutoLog, eventFile } = setupGithubActionsFixture(dir);
    const res = await runBashAsync(ghActionsScriptPath, {
      cwd: dir,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GITSLICE_EVENT_FILE: eventFile,
        GITHUB_API_URL: apiServer.baseUrl,
        GITHUB_TOKEN: token,
        INPUT_POLL_INTERVAL_SECONDS: "1",
        INPUT_STARTUP_TIMEOUT_SECONDS: "5",
        INPUT_TIMEOUT_SECONDS: "15",
      },
    });

    assert.equal(res.status, 1);
    assert.match(res.stderr, /Failure log excerpt \(download capped at 524288 bytes\):/);
    assert.match(res.stderr, /--- FAIL: TestEarlyRootCause \(0\.01s\)/);
    assert.match(res.stderr, /early_test\.go:19: auth=\*\*\* failed/);
    assert.match(res.stderr, /lines omitted/);

    // Total emitted stderr lines should stay compact (well under 200 lines).
    const stderrLines = res.stderr.split("\n").length;
    assert.ok(stderrLines < 200, `expected bounded stderr lines, got ${stderrLines}`);

    // Token with regex metacharacters must be completely redacted everywhere.
    const gsAutoRaw = readFileSync(gsAutoLog, "utf8");
    const combined = res.stdout + "\n" + res.stderr + "\n" + gsAutoRaw;
    assert.ok(!combined.includes(token), "GITHUB_TOKEN must never appear in output or gs-auto args");

    // Check summary must stay bounded (<= 800 chars) and include the log snippet fallback.
    const calls = readGsAutoCalls(gsAutoLog);
    const updateCall = calls.find((c) => c[0] === "check" && c[1] === "update");
    assert.ok(updateCall);
    const summary = updateCall[updateCall.indexOf("--summary") + 1];
    assert.ok(summary.length <= 800, `summary too long: ${summary.length}`);
    assert.match(summary, /TestEarlyRootCause/);
  } finally {
    await apiServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

const codeintelScriptPath = fileURLToPath(new URL("../scripts/codeintel-scip.sh", import.meta.url));

test("codeintel-scip.sh indexes Go via mock scip-go and uploads zero-token via /codeintel bridge", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-go-"));
  let receivedMethod = "";
  let receivedUrl = "";
  let receivedBodyLen = 0;

  const bridgeServer = await startMockHttpServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      receivedMethod = req.method;
      receivedUrl = req.url;
      receivedBodyLen = Buffer.concat(chunks).length;
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          id: "ci_mock_go_1",
          slice: "acme/app",
          commit_id: "sha256:abcdef1234567890",
          indexer_name: "scip-go",
          document_count: 14,
          symbol_count: 82,
          occurrence_count: 340,
        }),
      );
    });
  });

  try {
    const binDir = join(dir, "bin");
    mkdirSync(binDir);
    const gsAutoLog = join(dir, "gs-auto.jsonl");

    // Mock `go install` creating a mock scip-go binary in $GOBIN.
    writeFileSync(
      join(binDir, "go"),
      `#!/usr/bin/env bash
if [ "$1" = "install" ]; then
  mkdir -p "$GOBIN"
  cat > "$GOBIN/scip-go" <<'SCIPGO'
#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
  if [ "$1" = "--output" ]; then
    out="$2"
    shift 2
  else
    shift
  fi
done
printf 'MOCK_SCIP_PAYLOAD_GO' > "$out"
SCIPGO
  chmod +x "$GOBIN/scip-go"
  exit 0
fi
exit 1
`,
    );
    chmodSync(join(binDir, "go"), 0o755);

    writeFileSync(
      join(binDir, "gs-auto"),
      `#!/usr/bin/env bash
node -e 'console.log(JSON.stringify(process.argv.slice(1)))' -- "$@" >> "${gsAutoLog}"
`,
    );
    chmodSync(join(binDir, "gs-auto"), 0o755);

    const res = await runBashAsync(codeintelScriptPath, {
      cwd: dir,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
        INPUT_INDEXER: "go",
        INPUT_SLICE: "acme/app",
        INPUT_PATH_PREFIX: "services/api",
        INPUT_INDEXER_VERSION: "v0.1.25",
      },
    });
    assert.equal(res.status, 0, res.stderr + res.stdout);
    assert.equal(receivedMethod, "POST");
    assert.equal(receivedUrl, "/codeintel?slice=acme%2Fapp&path_prefix=services%2Fapi");
    assert.ok(receivedBodyLen > 0, "expected gzipped SCIP body");
    assert.match(res.stdout, /uploaded SCIP index ci_mock_go_1 for acme\/app/);

    const calls = readGsAutoCalls(gsAutoLog);
    assert.ok(calls.some((c) => c[0] === "set-output" && c[1] === "index_id" && c[2] === "ci_mock_go_1"));
    assert.ok(calls.some((c) => c[0] === "set-output" && c[1] === "document_count" && c[2] === "14"));
    assert.ok(calls.some((c) => c[0] === "set-output" && c[1] === "symbol_count" && c[2] === "82"));
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip.sh falls back cleanly to gs-auto artifact upload when /codeintel returns 404 (live Cloudflare Containers)", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-ts-fallback-"));
  const bridgeServer = await startMockHttpServer((req, res) => {
    res.writeHead(404);
    res.end("not found");
  });

  try {
    const binDir = join(dir, "bin");
    mkdirSync(binDir);
    const gsAutoLog = join(dir, "gs-auto.jsonl");

    // Mock npx running @sourcegraph/scip-typescript.
    writeFileSync(
      join(binDir, "npx"),
      `#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
  if [ "$1" = "--output" ]; then
    out="$2"
    shift 2
  else
    shift
  fi
done
printf 'MOCK_SCIP_PAYLOAD_TS' > "$out"
`,
    );
    chmodSync(join(binDir, "npx"), 0o755);

    writeFileSync(
      join(binDir, "gs-auto"),
      `#!/usr/bin/env bash
node -e 'console.log(JSON.stringify(process.argv.slice(1)))' -- "$@" >> "${gsAutoLog}"
if [ "$1" = "artifact" ] && [ "$2" = "upload" ]; then
  echo '{"id":"art_1","name":"codeintel-typescript.scip.gz","codeintel":{"id":"ci_ts_9","slice":"acme/web","commit_id":"sha256:999999999999","indexer_name":"scip-typescript","document_count":22,"symbol_count":110,"occurrence_count":480}}'
fi
`,
    );
    chmodSync(join(binDir, "gs-auto"), 0o755);

    const res = await runBashAsync(codeintelScriptPath, {
      cwd: dir,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
        INPUT_INDEXER: "typescript",
      },
    });
    assert.equal(res.status, 0, res.stderr + res.stdout);
    assert.match(res.stdout, /uploaded SCIP index ci_ts_9 for acme\/web/);
    const calls = readGsAutoCalls(gsAutoLog);
    assert.ok(calls.some((c) => c[0] === "artifact" && c[1] === "upload" && c[2] === "codeintel-typescript.scip.gz"));
    assert.ok(calls.some((c) => c[0] === "set-output" && c[1] === "index_id" && c[2] === "ci_ts_9"));
    assert.ok(calls.some((c) => c[0] === "set-output" && c[1] === "indexer_name" && c[2] === "scip-typescript"));
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip.sh supports custom indexer, validates traversal/injection, and gracefully skips outside bridge without token", () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-custom-"));
  try {
    const binDir = join(dir, "bin");
    mkdirSync(binDir);
    const gsLog = join(dir, "gs.log");
    const mockGs = join(binDir, "gs");
    writeFileSync(
      mockGs,
      `#!/usr/bin/env bash
echo "ARGS:$*" >> "${gsLog}"
echo '{"id":"ci_custom_1","slice":"acme/rust","commit_id":"sha256:1111","indexer_name":"rust-analyzer","document_count":5,"symbol_count":10,"occurrence_count":25}'
`,
    );
    chmodSync(mockGs, 0o755);

    // 1. Outside automation bridge without GS_CODEINTEL_TOKEN -> clean exit 0 skip.
    const cleanEnv = { ...process.env };
    delete cleanEnv.GITSLICE_BRIDGE_URL;
    delete cleanEnv.GS_CODEINTEL_TOKEN;
    delete cleanEnv.GS_TOKEN;
    const skipRes = spawnSync("bash", [codeintelScriptPath], {
      cwd: dir,
      encoding: "utf8",
      env: { ...cleanEnv, PATH: "/usr/bin:/bin", INPUT_INDEXER: "go" },
    });
    assert.equal(skipRes.status, 0, skipRes.stderr + skipRes.stdout);
    assert.match(skipRes.stdout, /skipping SCIP upload/);

    // 2. Custom command + external token fallback (never prints token!).
    const secretToken = "gsk_super_secret_codeintel_999";
    const customRes = spawnSync("bash", [codeintelScriptPath], {
      cwd: dir,
      encoding: "utf8",
      env: {
        ...cleanEnv,
        PATH: `${binDir}:/usr/bin:/bin`,
        GS_CODEINTEL_TOKEN: secretToken,
        INPUT_INDEXER: "custom",
        INPUT_COMMAND: "printf 'CUSTOM_SCIP' > custom.scip",
        INPUT_SCIP_FILE: "custom.scip",
        INPUT_SLICE: "acme/rust",
        INPUT_GS_BIN: mockGs,
      },
    });
    assert.equal(customRes.status, 0, customRes.stderr + customRes.stdout);
    assert.ok(!customRes.stdout.includes(secretToken) && !customRes.stderr.includes(secretToken), "secret token must never be printed");
    assert.match(readFileSync(gsLog, "utf8"), /codeintel upload .* --json --slice acme\/rust/);

    // 3. Reject workdir traversal.
    const badDir = spawnSync("bash", [codeintelScriptPath], {
      cwd: dir,
      encoding: "utf8",
      env: { ...cleanEnv, INPUT_WORKDIR: "../escape" },
    });
    assert.notEqual(badDir.status, 0);
    assert.match(badDir.stderr, /relative path/);

    // 4. Reject shell metacharacters in indexer_version.
    const badVer = spawnSync("bash", [codeintelScriptPath], {
      cwd: dir,
      encoding: "utf8",
      env: { ...cleanEnv, INPUT_INDEXER_VERSION: "latest;rm -rf /" },
    });
    assert.notEqual(badVer.status, 0);
    assert.match(badVer.stderr, /invalid indexer_version/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip.sh picks compatible scip-go module path and version for Go 1.24 vs Go 1.26", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-go-ver-"));
  const bridgeServer = await startMockHttpServer((req, res) => {
    req.resume();
    req.on("end", () => {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ id: "ci_ver_1", slice: "acme/app", commit_id: "sha256:1111" }));
    });
  });

  try {
    const binDir = join(dir, "bin");
    mkdirSync(binDir);
    const installLog = join(dir, "go-install.log");

    writeFileSync(
      join(binDir, "go"),
      `#!/usr/bin/env bash
if [ "$1" = "env" ] && [ "$2" = "GOVERSION" ]; then
  echo "\${MOCK_GOVERSION:-go1.24.13}"
  exit 0
fi
if [ "$1" = "install" ]; then
  echo "PKG=$2 GOTOOLCHAIN=\${GOTOOLCHAIN:-}" >> "${installLog}"
  mkdir -p "$GOBIN"
  cat > "$GOBIN/scip-go" <<'SCIPGO'
#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
  if [ "$1" = "--output" ]; then
    out="$2"
    shift 2
  else
    shift
  fi
done
printf 'MOCK_SCIP' > "$out"
SCIPGO
  chmod +x "$GOBIN/scip-go"
  exit 0
fi
exit 1
`,
    );
    chmodSync(join(binDir, "go"), 0o755);

    const runCase = async (extraEnv) => {
      const env = {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
        INPUT_INDEXER: "go",
        INPUT_SLICE: "acme/app",
        ...extraEnv,
      };
      delete env.GOTOOLCHAIN;
      const res = await runBashAsync(codeintelScriptPath, { cwd: dir, env });
      assert.equal(res.status, 0, res.stderr + res.stdout);
    };

    await runCase({ MOCK_GOVERSION: "go1.24.13" });
    await runCase({ MOCK_GOVERSION: "go1.26.1" });
    await runCase({ MOCK_GOVERSION: "go1.24.13", INPUT_INDEXER_VERSION: "latest" });
    await runCase({ MOCK_GOVERSION: "go1.26.1", INPUT_INDEXER_VERSION: "latest" });
    await runCase({ MOCK_GOVERSION: "go1.24.13", INPUT_INDEXER_VERSION: "v0.1.25" });
    await runCase({ MOCK_GOVERSION: "go1.24.13", INPUT_INDEXER_VERSION: "v0.2.10" });

    const lines = readFileSync(installLog, "utf8").trim().split("\n");
    assert.deepEqual(lines, [
      "PKG=github.com/sourcegraph/scip-go/cmd/scip-go@v0.1.26 GOTOOLCHAIN=local",
      "PKG=github.com/scip-code/scip-go/cmd/scip-go@v0.2.10 GOTOOLCHAIN=",
      "PKG=github.com/sourcegraph/scip-go/cmd/scip-go@v0.1.26 GOTOOLCHAIN=local",
      "PKG=github.com/scip-code/scip-go/cmd/scip-go@latest GOTOOLCHAIN=",
      "PKG=github.com/sourcegraph/scip-go/cmd/scip-go@v0.1.25 GOTOOLCHAIN=",
      "PKG=github.com/scip-code/scip-go/cmd/scip-go@v0.2.10 GOTOOLCHAIN=",
    ]);
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip.sh indexes every module in a multi-module go.work workspace with GOWORK=off and merges prefixed SCIP paths", async (t) => {
  const realGo = spawnSync("which", ["go"], { encoding: "utf8" });
  if (realGo.status !== 0 || !realGo.stdout.trim()) {
    t.skip("go binary not available in test environment");
    return;
  }
  const realGoBin = realGo.stdout.trim();
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-gowork-"));
  let receivedBody = Buffer.alloc(0);

  const bridgeServer = await startMockHttpServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      receivedBody = Buffer.concat(chunks);
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          id: "ci_mock_gowork_1",
          slice: "acme/monorepo",
          commit_id: "sha256:1234567890abcdef",
          indexer_name: "scip-go",
          document_count: 3,
          symbol_count: 10,
          occurrence_count: 25,
        }),
      );
    });
  });

  try {
    mkdirSync(join(dir, "cli"), { recursive: true });
    mkdirSync(join(dir, "server"), { recursive: true });
    writeFileSync(join(dir, "go.work"), "go 1.24\n\nuse (\n\t.\n\t./cli\n\t./server\n)\n");
    writeFileSync(join(dir, "go.mod"), "module example.com/root\n\ngo 1.24\n");
    writeFileSync(join(dir, "cli", "go.mod"), "module example.com/root/cli\n\ngo 1.24\n");
    writeFileSync(join(dir, "server", "go.mod"), "module example.com/root/server\n\ngo 1.24\n");

    const binDir = join(dir, "bin");
    mkdirSync(binDir);
    const scipLog = join(dir, "scip-calls.log");

    // Mock `go install` to create a mock scip-go emitting valid minimal SCIP protobuf
    // bytes per module, while delegating `go work` and `go run` to the real Go toolchain.
    writeFileSync(
      join(binDir, "go"),
      `#!/usr/bin/env bash
if [ "$1" = "install" ]; then
  mkdir -p "$GOBIN"
  cat > "$GOBIN/scip-go" <<'SCIPGO'
#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
  if [ "$1" = "--output" ]; then
    out="$2"
    shift 2
  else
    shift
  fi
done
echo "CWD=$(pwd) GOWORK=\${GOWORK:-}" >> "${scipLog}"
node -e '
const fs = require("node:fs");
const path = require("node:path");
function encodeVarint(v) {
  const out = [];
  while (v > 0x7f) { out.push((v & 0x7f) | 0x80); v >>>= 7; }
  out.push(v);
  return Buffer.from(out);
}
function fieldBytes(num, buf) {
  const b = Buffer.isBuffer(buf) ? buf : Buffer.from(buf, "utf8");
  return Buffer.concat([encodeVarint((num << 3) | 2), encodeVarint(b.length), b]);
}
const mod = path.basename(process.cwd());
const meta = fieldBytes(2, Buffer.concat([fieldBytes(1, "scip-go"), fieldBytes(2, "0.1.26")]));
const rel = mod === "cli" ? "internal/warm_cache.go" : mod === "server" ? "service/codeintel.go" : "cmd/main.go";
const doc = fieldBytes(1, rel);
const badDoc = fieldBytes(1, "../../../../.cache/go-build/generated.go");
const payload = Buffer.concat([fieldBytes(1, meta), fieldBytes(2, doc), fieldBytes(2, badDoc)]);
fs.writeFileSync(process.argv[1], payload);
' "$out"
SCIPGO
  chmod +x "$GOBIN/scip-go"
  exit 0
fi
exec "${realGoBin}" "$@"
`,
    );
    chmodSync(join(binDir, "go"), 0o755);

    const res = await runBashAsync(codeintelScriptPath, {
      cwd: dir,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
        INPUT_INDEXER: "go",
        INPUT_SLICE: "acme/monorepo",
        INPUT_INDEXER_VERSION: "v0.1.26",
      },
    });
    assert.equal(res.status, 0, res.stderr + res.stdout);

    const calls = readFileSync(scipLog, "utf8").trim().split("\n");
    assert.equal(calls.length, 3, `expected 3 scip-go invocations, got: ${calls.join("; ")}`);
    assert.ok(calls.every((line) => line.includes("GOWORK=off")), `expected GOWORK=off on every run: ${calls.join("; ")}`);

    const raw = gunzipSync(receivedBody);
    const text = raw.toString("utf8");
    assert.ok(text.includes("cmd/main.go"), "expected root doc cmd/main.go");
    assert.ok(text.includes("cli/internal/warm_cache.go"), "expected prefixed cli/internal/warm_cache.go");
    assert.ok(text.includes("server/service/codeintel.go"), "expected prefixed server/service/codeintel.go");
    assert.ok(!text.includes(".cache/go-build"), "expected out-of-tree ../ cache docs to be dropped");
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip.sh auto-discovers nested go.mod sub-modules when go.work is absent", async (t) => {
  const realGo = spawnSync("which", ["go"], { encoding: "utf8" });
  if (realGo.status !== 0 || !realGo.stdout.trim()) {
    t.skip("go binary not available in test environment");
    return;
  }
  const realGoBin = realGo.stdout.trim();
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-nested-gomod-"));
  let receivedBody = Buffer.alloc(0);

  const bridgeServer = await startMockHttpServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      receivedBody = Buffer.concat(chunks);
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          id: "ci_mock_nested_1",
          slice: "acme/client",
          commit_id: "sha256:fedcba0987654321",
          indexer_name: "scip-go",
          document_count: 3,
          symbol_count: 9,
          occurrence_count: 18,
        }),
      );
    });
  });

  try {
    mkdirSync(join(dir, "fusefs"), { recursive: true });
    mkdirSync(join(dir, "nfsfs"), { recursive: true });
    mkdirSync(join(dir, "testdata", "ignored"), { recursive: true });
    writeFileSync(join(dir, "go.mod"), "module example.com/client\n\ngo 1.24\n");
    writeFileSync(join(dir, "fusefs", "go.mod"), "module example.com/client/fusefs\n\ngo 1.24\n");
    writeFileSync(join(dir, "nfsfs", "go.mod"), "module example.com/client/nfsfs\n\ngo 1.24\n");
    writeFileSync(join(dir, "testdata", "ignored", "go.mod"), "module example.com/ignored\n\ngo 1.24\n");

    const binDir = join(dir, "bin");
    mkdirSync(binDir);
    const scipLog = join(dir, "scip-calls.log");

    writeFileSync(
      join(binDir, "go"),
      `#!/usr/bin/env bash
if [ "$1" = "install" ]; then
  mkdir -p "$GOBIN"
  cat > "$GOBIN/scip-go" <<'SCIPGO'
#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
  if [ "$1" = "--output" ]; then
    out="$2"
    shift 2
  else
    shift
  fi
done
echo "CWD=$(pwd) GOWORK=\${GOWORK:-}" >> "${scipLog}"
node -e '
const fs = require("node:fs");
const path = require("node:path");
function encodeVarint(v) {
  const out = [];
  while (v > 0x7f) { out.push((v & 0x7f) | 0x80); v >>>= 7; }
  out.push(v);
  return Buffer.from(out);
}
function fieldBytes(num, buf) {
  const b = Buffer.isBuffer(buf) ? buf : Buffer.from(buf, "utf8");
  return Buffer.concat([encodeVarint((num << 3) | 2), encodeVarint(b.length), b]);
}
const mod = path.basename(process.cwd());
const meta = fieldBytes(2, Buffer.concat([fieldBytes(1, "scip-go"), fieldBytes(2, "0.1.26")]));
const rel = mod === "fusefs" ? "mount.go" : mod === "nfsfs" ? "server.go" : "remote.go";
const payload = Buffer.concat([fieldBytes(1, meta), fieldBytes(2, fieldBytes(1, rel))]);
fs.writeFileSync(process.argv[1], payload);
' "$out"
SCIPGO
  chmod +x "$GOBIN/scip-go"
  exit 0
fi
exec "${realGoBin}" "$@"
`,
    );
    chmodSync(join(binDir, "go"), 0o755);

    const res = await runBashAsync(codeintelScriptPath, {
      cwd: dir,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
        INPUT_INDEXER: "go",
        INPUT_SLICE: "acme/client",
        INPUT_INDEXER_VERSION: "v0.1.26",
      },
    });
    assert.equal(res.status, 0, res.stderr + res.stdout);

    const calls = readFileSync(scipLog, "utf8").trim().split("\n");
    assert.equal(calls.length, 3, `expected 3 scip-go calls (skipping testdata), got: ${calls.join("; ")}`);
    assert.ok(calls.every((line) => line.includes("GOWORK=off")));

    const text = gunzipSync(receivedBody).toString("utf8");
    assert.ok(text.includes("remote.go"), "expected root remote.go");
    assert.ok(text.includes("fusefs/mount.go"), "expected fusefs/mount.go");
    assert.ok(text.includes("nfsfs/server.go"), "expected nfsfs/server.go");
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip.sh retries transient Go download failures with HTTP/1.1 and cleans modcache on corrupt archives", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-go-retry-"));
  const bridgeServer = await startMockHttpServer((req, res) => {
    req.resume();
    req.on("end", () => {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ id: "ci_retry_1", slice: "acme/app", commit_id: "sha256:2222" }));
    });
  });

  try {
    writeFileSync(join(dir, "go.mod"), "module example.com/app\n\ngo 1.24\n");
    const binDir = join(dir, "bin");
    mkdirSync(binDir);
    const callLog = join(dir, "go-calls.log");
    const installCountFile = join(dir, "install.count");
    const downloadCountFile = join(dir, "download.count");

    writeFileSync(
      join(binDir, "go"),
      `#!/usr/bin/env bash
echo "ARGS=$* GODEBUG=\${GODEBUG:-} GOWORK=\${GOWORK:-}" >> "${callLog}"
if [ "$1" = "clean" ] && [ "$2" = "-modcache" ]; then
  exit 0
fi
if [ "$1" = "install" ]; then
  n=0
  [ -f "${installCountFile}" ] && n="$(cat "${installCountFile}")"
  n=$((n + 1))
  echo "$n" > "${installCountFile}"
  if [ "$n" -eq 1 ]; then
    echo "main.go:13:2: zip: not a valid zip file" >&2
    exit 1
  fi
  mkdir -p "$GOBIN"
  cat > "$GOBIN/scip-go" <<'SCIPGO'
#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
  if [ "$1" = "--output" ]; then
    out="$2"
    shift 2
  else
    shift
  fi
done
printf 'MOCK_SCIP' > "$out"
SCIPGO
  chmod +x "$GOBIN/scip-go"
  exit 0
fi
if [ "$1" = "mod" ] && [ "$2" = "download" ]; then
  n=0
  [ -f "${downloadCountFile}" ] && n="$(cat "${downloadCountFile}")"
  n=$((n + 1))
  echo "$n" > "${downloadCountFile}"
  if [ "$n" -eq 1 ]; then
    echo "go: github.com/klauspost/compress@v1.17.11: reading https://proxy.golang.org/github.com/klauspost/compress/@v/v1.17.11.zip: 400 Bad Request" >&2
    exit 1
  fi
  exit 0
fi
exit 1
`,
    );
    chmodSync(join(binDir, "go"), 0o755);

    const res = await runBashAsync(codeintelScriptPath, {
      cwd: dir,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
        INPUT_INDEXER: "go",
        INPUT_SLICE: "acme/app",
        INPUT_INDEXER_VERSION: "v0.1.26",
        CODEINTEL_GO_DOWNLOAD_RETRY_DELAYS: "0 0",
      },
    });
    assert.equal(res.status, 0, res.stderr + res.stdout);

    const lines = readFileSync(callLog, "utf8").trim().split("\n");
    assert.deepEqual(lines, [
      "ARGS=install github.com/sourcegraph/scip-go/cmd/scip-go@v0.1.26 GODEBUG= GOWORK=",
      "ARGS=clean -modcache GODEBUG= GOWORK=",
      "ARGS=install github.com/sourcegraph/scip-go/cmd/scip-go@v0.1.26 GODEBUG=http2client=0 GOWORK=",
      "ARGS=mod download GODEBUG= GOWORK=off",
      "ARGS=mod download GODEBUG=http2client=0 GOWORK=off",
    ]);
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip.sh caches scip-typescript without symlinks, passes legacy-peer-deps, and retries FETCH_ERROR", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-ts-cache-"));
  const bridgeServer = await startMockHttpServer((req, res) => {
    req.resume();
    req.on("end", () => {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ id: "ci_ts_cache_1", slice: "acme/web", commit_id: "sha256:3333" }));
    });
  });

  try {
    writeFileSync(join(dir, "tsconfig.json"), "{}\n");
    const binDir = join(dir, "bin");
    const cacheDir = join(dir, "tool-cache");
    mkdirSync(binDir);
    mkdirSync(cacheDir);
    const npmLog = join(dir, "npm-calls.log");
    const countFile = join(dir, "npm-install.count");

    writeFileSync(
      join(binDir, "npm"),
      `#!/usr/bin/env bash
echo "ARGS=$* LEGACY=\${NPM_CONFIG_LEGACY_PEER_DEPS:-}" >> "${npmLog}"
if [ "$1" = "cache" ] && [ "$2" = "clean" ]; then
  exit 0
fi
if [ "$1" = "install" ]; then
  n=0
  [ -f "${countFile}" ] && n="$(cat "${countFile}")"
  n=$((n + 1))
  echo "$n" > "${countFile}"
  if [ "$n" -eq 1 ]; then
    echo "npm error code FETCH_ERROR" >&2
    echo "npm error invalid json response body at https://registry.npmjs.org/svelte reason: Expected ':' after property name in JSON at position 27810" >&2
    exit 1
  fi
  prefix=""
  while [ $# -gt 0 ]; do
    if [ "$1" = "--prefix" ]; then
      prefix="$2"
      shift 2
    else
      shift
    fi
  done
  entry_dir="$prefix/node_modules/@sourcegraph/scip-typescript/dist/src"
  mkdir -p "$entry_dir"
  cat > "$entry_dir/main.js" <<'JS'
const fs = require("node:fs");
const idx = process.argv.indexOf("--output");
fs.writeFileSync(process.argv[idx + 1], "MOCK_CACHED_SCIP_TS");
JS
  exit 0
fi
exit 1
`,
    );
    chmodSync(join(binDir, "npm"), 0o755);

    // 1. Cold run: hits FETCH_ERROR on attempt 1, cleans npm cache, installs into cacheDir, and indexes.
    const coldRes = await runBashAsync(codeintelScriptPath, {
      cwd: dir,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
        INPUT_INDEXER: "typescript",
        INPUT_SLICE: "acme/web",
        INPUT_INDEXER_VERSION: "0.6.2",
        CODEINTEL_TS_CACHE_DIR: cacheDir,
        CODEINTEL_NPM_DOWNLOAD_RETRY_DELAYS: "0 0",
      },
    });
    assert.equal(coldRes.status, 0, coldRes.stderr + coldRes.stdout);
    assert.equal(readFileSync(join(cacheDir, ".version"), "utf8").trim(), "0.6.2");

    const coldLines = readFileSync(npmLog, "utf8").trim().split("\n");
    assert.equal(coldLines.length, 3, `expected fail + cache clean + retry, got: ${coldLines.join("\n")}`);
    assert.match(coldLines[0], /^ARGS=install .*--legacy-peer-deps @sourcegraph\/scip-typescript@0\.6\.2 LEGACY=true$/);
    assert.match(coldLines[1], /^ARGS=cache clean --force /);
    assert.match(coldLines[2], /^ARGS=install .*--legacy-peer-deps @sourcegraph\/scip-typescript@0\.6\.2 LEGACY=true$/);

    // 2. Warm run: reuses cached main.js directly with ZERO npm calls (no .bin symlinks present).
    writeFileSync(npmLog, "");
    const warmRes = await runBashAsync(codeintelScriptPath, {
      cwd: dir,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH}`,
        GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
        INPUT_INDEXER: "typescript",
        INPUT_SLICE: "acme/web",
        INPUT_INDEXER_VERSION: "0.6.2",
        CODEINTEL_TS_CACHE_DIR: cacheDir,
        CODEINTEL_NPM_DOWNLOAD_RETRY_DELAYS: "0 0",
      },
    });
    assert.equal(warmRes.status, 0, warmRes.stderr + warmRes.stdout);
    assert.match(warmRes.stdout, /reusing cached @sourcegraph\/scip-typescript@0\.6\.2/);
    assert.equal(readFileSync(npmLog, "utf8").trim(), "", "expected zero npm invocations on warm tool cache hit");
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip.sh plans TypeScript monorepo noop, delete_only, reverse-dep delta, and 412 full fallback", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-ts-mono-"));
  const cacheDir = join(dir, "tool-cache");
  const scipCalls = [];
  const bridgeReqs = [];
  let latestResponse = null;
  let postStatusOverride = 200;

  const bridgeServer = await startMockHttpServer((req, res) => {
    const url = new URL(req.url, "http://127.0.0.1");
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      bridgeReqs.push({ method: req.method, path: url.pathname, query: Object.fromEntries(url.searchParams.entries()), deletePaths: url.searchParams.getAll("delete_path"), bytes: Buffer.concat(chunks).length });
      if (req.method === "GET") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify(latestResponse));
        return;
      }
      const code = postStatusOverride;
      if (code === 412) {
        postStatusOverride = 200;
        res.writeHead(412, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "base index gone" }));
        return;
      }
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ id: "ci_ts_new", slice: "acme/mono", commit_id: "sha256:new", indexer_name: "scip-typescript", document_count: 10, symbol_count: 50, occurrence_count: 200 }));
    });
  });

  try {
    mkdirSync(join(dir, "packages", "core"), { recursive: true });
    mkdirSync(join(dir, "apps", "web"), { recursive: true });
    mkdirSync(join(dir, "apps", "admin"), { recursive: true });
    writeFileSync(join(dir, "pnpm-workspace.yaml"), "packages:\n  - 'packages/*'\n  - 'apps/*'\n");
    writeFileSync(join(dir, "packages", "core", "package.json"), JSON.stringify({ name: "@acme/core" }));
    writeFileSync(join(dir, "packages", "core", "tsconfig.json"), JSON.stringify({ compilerOptions: { strict: true } }));
    writeFileSync(join(dir, "apps", "web", "package.json"), JSON.stringify({ name: "@acme/web", dependencies: { "@acme/core": "workspace:*" } }));
    writeFileSync(join(dir, "apps", "web", "tsconfig.json"), JSON.stringify({ compilerOptions: { strict: true } }));
    writeFileSync(join(dir, "apps", "admin", "package.json"), JSON.stringify({ name: "@acme/admin" }));
    writeFileSync(join(dir, "apps", "admin", "tsconfig.json"), JSON.stringify({ compilerOptions: { strict: true } }));

    // Seed fake cached scip-typescript entrypoint.
    const fakePkg = join(cacheDir, "node_modules", "@sourcegraph", "scip-typescript", "dist", "src");
    mkdirSync(fakePkg, { recursive: true });
    const callLog = join(dir, "ts-calls.log");
    writeFileSync(join(cacheDir, ".version"), "0.6.2\n");
    writeFileSync(
      join(fakePkg, "main.js"),
      `const fs = require("node:fs");
const args = process.argv.slice(2);
const outIdx = args.indexOf("--output");
const outFile = args[outIdx + 1];
const cfgs = args.filter((a) => a.endsWith(".json"));
fs.appendFileSync(${JSON.stringify(callLog)}, JSON.stringify(cfgs) + "\\n");
fs.writeFileSync(outFile, Buffer.from("fake-scip-bytes"));
`,
    );

    const baseEnv = {
      ...process.env,
      GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
      INPUT_INDEXER: "typescript",
      INPUT_SLICE: "acme/mono",
      INPUT_PATH_PREFIX: "turbo",
      INPUT_INDEXER_VERSION: "0.6.2",
      INPUT_EXCLUDE_TESTS: "true",
      INPUT_INSTALL_COMMAND: "echo SHOULD_NOT_INSTALL_ON_NOOP",
      CODEINTEL_TS_CACHE_DIR: cacheDir,
    };

    // 1. No-op when only non-TS paths changed (install_command must NOT run).
    latestResponse = { found: true, target_commit_id: "c2", diff_available: true, index: { id: "ci_base", commit_id: "c1" }, changed_paths: ["android/App.kt"], deleted_paths: [] };
    const noopRes = await runBashAsync(codeintelScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(noopRes.status, 0, noopRes.stderr + noopRes.stdout);
    assert.match(noopRes.stdout, /mode=noop/);
    assert.doesNotMatch(noopRes.stdout, /SHOULD_NOT_INSTALL_ON_NOOP/);

    // 2. Delete-only when only a TS file was deleted.
    bridgeReqs.length = 0;
    latestResponse = { found: true, target_commit_id: "c3", diff_available: true, index: { id: "ci_base", commit_id: "c1" }, changed_paths: [], deleted_paths: ["turbo/apps/admin/src/old.ts"] };
    const delRes = await runBashAsync(codeintelScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(delRes.status, 0, delRes.stderr + delRes.stdout);
    assert.match(delRes.stdout, /mode=delete_only/);
    assert.equal(bridgeReqs.length, 2);
    assert.equal(bridgeReqs[1].method, "POST");
    assert.equal(bridgeReqs[1].query.base_index_id, "ci_base");
    assert.deepEqual(bridgeReqs[1].deletePaths, ["apps/admin/src/old.ts"]);

    // 3. Delta on packages/core expands to reverse dependent apps/web (NOT apps/admin).
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = { found: true, target_commit_id: "c4", diff_available: true, index: { id: "ci_base", commit_id: "c1" }, changed_paths: ["turbo/packages/core/src/index.ts"], deleted_paths: [] };
    const deltaRes = await runBashAsync(codeintelScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(deltaRes.status, 0, deltaRes.stderr + deltaRes.stdout);
    assert.match(deltaRes.stdout, /mode=delta/);
    const deltaCfgs = JSON.parse(readFileSync(callLog, "utf8").trim());
    assert.deepEqual(deltaCfgs, ["apps/web/tsconfig.codeintel.json", "packages/core/tsconfig.codeintel.json"]);
    assert.equal(bridgeReqs[1].query.base_index_id, "ci_base");

    // 4. HTTP 412 on delta automatically falls back to full 3-package rebuild.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    postStatusOverride = 412;
    const fbRes = await runBashAsync(codeintelScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(fbRes.status, 0, fbRes.stderr + fbRes.stdout);
    const fbCalls = readFileSync(callLog, "utf8").trim().split("\n").map((l) => JSON.parse(l));
    assert.equal(fbCalls.length, 2);
    assert.equal(fbCalls[0].length, 2);
    assert.equal(fbCalls[1].length, 3);
    // Temporary tsconfig.codeintel.json files must be cleaned up on exit.
    assert.equal(existsSync(join(dir, "packages", "core", "tsconfig.codeintel.json")), false);
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip-jvm.sh plans Gradle/Android noop, delete_only, reverse-dep delta, and full fallback", async () => {
  const jvmScriptPath = join(process.cwd(), "scripts", "codeintel-scip-jvm.sh");
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-jvm-"));
  const bridgeReqs = [];
  let latestResponse = null;

  const bridgeServer = await startMockHttpServer((req, res) => {
    const url = new URL(req.url, "http://127.0.0.1");
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      bridgeReqs.push({ method: req.method, path: url.pathname, query: Object.fromEntries(url.searchParams.entries()), deletePaths: url.searchParams.getAll("delete_path"), bytes: Buffer.concat(chunks).length });
      if (req.method === "GET") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify(latestResponse));
        return;
      }
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ id: "ci_jvm_new", slice: "acme/app", commit_id: "sha256:new", indexer_name: "scip-java", document_count: 42, symbol_count: 400, occurrence_count: 1500 }));
    });
  });

  try {
    mkdirSync(join(dir, "core", "api"), { recursive: true });
    mkdirSync(join(dir, "feature", "mail"), { recursive: true });
    mkdirSync(join(dir, "feature", "settings"), { recursive: true });
    mkdirSync(join(dir, "app"), { recursive: true });
    writeFileSync(
      join(dir, "settings.gradle.kts"),
      'include(":core:api")\ninclude(":feature:mail")\ninclude(":feature:settings")\ninclude(":app")\n',
    );
    writeFileSync(join(dir, "core", "api", "build.gradle.kts"), 'plugins { alias(libs.plugins.kotlin.jvm) }\n');
    writeFileSync(join(dir, "feature", "mail", "build.gradle.kts"), 'plugins { alias(libs.plugins.android.library) }\ndependencies { implementation(project(":core:api")) }\n');
    writeFileSync(join(dir, "feature", "settings", "build.gradle.kts"), 'plugins { alias(libs.plugins.android.library) }\n');
    writeFileSync(join(dir, "app", "build.gradle.kts"), 'plugins { alias(libs.plugins.android.application) }\ndependencies { implementation(project(":feature:mail")) }\n');

    const fakeScipJava = join(dir, "fake-scip-java");
    const callLog = join(dir, "jvm-calls.log");
    writeFileSync(
      fakeScipJava,
      `#!/usr/bin/env bash
set -euo pipefail
out=""
args=("$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[$i]}" = "--output" ]; then
    out="\${args[$((i+1))]}"
  fi
done
echo "$*" >> ${JSON.stringify(callLog)}
printf 'fake-jvm-scip' > "$out"
`,
    );
    chmodSync(fakeScipJava, 0o755);

    const baseEnv = {
      ...process.env,
      GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
      INPUT_SLICE: "acme/app",
      INPUT_PATH_PREFIX: "android",
      INPUT_USE_LOCAL_CACHES: "false",
      CODEINTEL_SCIP_JAVA_BIN: fakeScipJava,
    };

    // 1. Delete-only when only a .kt file is deleted.
    latestResponse = { found: true, target_commit_id: "c2", diff_available: true, index: { id: "ci_base_jvm", commit_id: "c1" }, changed_paths: [], deleted_paths: ["android/feature/settings/src/Old.kt"] };
    const delRes = await runBashAsync(jvmScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(delRes.status, 0, delRes.stderr + delRes.stdout);
    assert.match(delRes.stdout, /mode=delete_only/);
    assert.equal(bridgeReqs[1].query.base_index_id, "ci_base_jvm");
    assert.equal(bridgeReqs[1].query.path_prefix, "android");
    assert.deepEqual(bridgeReqs[1].deletePaths, ["feature/settings/src/Old.kt"]);

    // 2. Delta on :core:api expands transitively to :feature:mail and :app (not :feature:settings).
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = { found: true, target_commit_id: "c3", diff_available: true, index: { id: "ci_base_jvm", commit_id: "c1" }, changed_paths: ["android/core/api/src/Main.kt"], deleted_paths: [] };
    const deltaRes = await runBashAsync(jvmScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(deltaRes.status, 0, deltaRes.stderr + deltaRes.stdout);
    assert.match(deltaRes.stdout, /mode=delta/);
    const invoked = readFileSync(callLog, "utf8").trim();
    assert.match(invoked, /:core:api:compileKotlin/);
    assert.match(invoked, /:feature:mail:compileDebugKotlin/);
    assert.match(invoked, /:app:compileDebugKotlin/);
    assert.doesNotMatch(invoked, /:feature:settings:/);
    assert.equal(bridgeReqs[1].query.base_index_id, "ci_base_jvm");

    // 3. Root gradle/libs.versions.toml change triggers full rebuild.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = { found: true, target_commit_id: "c4", diff_available: true, index: { id: "ci_base_jvm", commit_id: "c1" }, changed_paths: ["android/gradle/libs.versions.toml"], deleted_paths: [] };
    const fullRes = await runBashAsync(jvmScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(fullRes.status, 0, fullRes.stderr + fullRes.stdout);
    assert.match(fullRes.stdout, /mode=full/);
    const fullInvoked = readFileSync(callLog, "utf8").trim();
    assert.match(fullInvoked, /scipPrintDependencies compileKotlin compileTestKotlin compileDebugKotlin compileDebugUnitTestKotlin/);
    assert.equal(bridgeReqs[1].query.base_index_id, undefined);
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip.sh supports CodeIntel v3 early-cutoff diff classification (api_changed_paths / api_unchanged_paths)", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-ts-cutoff-"));
  const cacheDir = join(dir, "tool-cache");
  const bridgeReqs = [];
  let latestResponse = null;

  const bridgeServer = await startMockHttpServer((req, res) => {
    const url = new URL(req.url, "http://127.0.0.1");
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      bridgeReqs.push({
        method: req.method,
        path: url.pathname,
        query: Object.fromEntries(url.searchParams.entries()),
        deletePaths: url.searchParams.getAll("delete_path"),
        bytes: Buffer.concat(chunks).length,
      });
      if (req.method === "GET") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify(latestResponse));
        return;
      }
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          id: "ci_ts_v3_new",
          slice: "acme/mono",
          commit_id: "sha256:new",
          indexer_name: "scip-typescript",
          document_count: 10,
          symbol_count: 50,
          occurrence_count: 200,
        }),
      );
    });
  });

  try {
    mkdirSync(join(dir, "packages", "core"), { recursive: true });
    mkdirSync(join(dir, "apps", "web"), { recursive: true });
    mkdirSync(join(dir, "apps", "mobile"), { recursive: true });
    mkdirSync(join(dir, "apps", "admin"), { recursive: true });
    writeFileSync(join(dir, "pnpm-workspace.yaml"), "packages:\n  - 'packages/*'\n  - 'apps/*'\n");
    writeFileSync(join(dir, "packages", "core", "package.json"), JSON.stringify({ name: "@acme/core" }));
    writeFileSync(join(dir, "packages", "core", "tsconfig.json"), JSON.stringify({ compilerOptions: { strict: true } }));
    writeFileSync(join(dir, "apps", "web", "package.json"), JSON.stringify({ name: "@acme/web", dependencies: { "@acme/core": "workspace:*" } }));
    writeFileSync(join(dir, "apps", "web", "tsconfig.json"), JSON.stringify({ compilerOptions: { strict: true } }));
    writeFileSync(join(dir, "apps", "mobile", "package.json"), JSON.stringify({ name: "@acme/mobile", dependencies: { "@acme/web": "workspace:*" } }));
    writeFileSync(join(dir, "apps", "mobile", "tsconfig.json"), JSON.stringify({ compilerOptions: { strict: true } }));
    writeFileSync(join(dir, "apps", "admin", "package.json"), JSON.stringify({ name: "@acme/admin" }));
    writeFileSync(join(dir, "apps", "admin", "tsconfig.json"), JSON.stringify({ compilerOptions: { strict: true } }));

    const fakePkg = join(cacheDir, "node_modules", "@sourcegraph", "scip-typescript", "dist", "src");
    mkdirSync(fakePkg, { recursive: true });
    const callLog = join(dir, "ts-calls.log");
    writeFileSync(join(cacheDir, ".version"), "0.6.2\n");
    writeFileSync(
      join(fakePkg, "main.js"),
      `const fs = require("node:fs");
const args = process.argv.slice(2);
const outIdx = args.indexOf("--output");
const outFile = args[outIdx + 1];
const cfgs = args.filter((a) => a.endsWith(".json"));
fs.appendFileSync(${JSON.stringify(callLog)}, JSON.stringify(cfgs) + "\\n");
fs.writeFileSync(outFile, Buffer.from("fake-scip-bytes"));
`,
    );

    const baseEnv = {
      ...process.env,
      GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
      INPUT_INDEXER: "typescript",
      INPUT_SLICE: "acme/mono",
      INPUT_INDEXER_VERSION: "0.6.2",
      INPUT_EXCLUDE_TESTS: "true",
      CODEINTEL_TS_CACHE_DIR: cacheDir,
    };

    // 1. Body-only edit (api_unchanged_paths): indexes ONLY packages/core and skips dependents apps/web & apps/mobile.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = {
      index: { id: "ci_base_v3", commit_id: "c1" },
      diff: {
        base_commit_id: "c1",
        head_commit_id: "c2",
        changed_paths: ["packages/core/src/a.ts"],
        deleted_paths: [],
        api_changed_paths: [],
        api_unchanged_paths: ["packages/core/src/a.ts"],
        truncated: false,
      },
    };
    const bodyOnlyRes = await runBashAsync(codeintelScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(bodyOnlyRes.status, 0, bodyOnlyRes.stderr + bodyOnlyRes.stdout);
    assert.match(bodyOnlyRes.stdout, /mode=delta/);
    assert.match(bodyOnlyRes.stdout, /1 changed package\(s\), early-cutoff skipped 2 downstream dependent\(s\)/);
    assert.deepEqual(JSON.parse(readFileSync(callLog, "utf8").trim()), ["packages/core/tsconfig.codeintel.json"]);
    assert.equal(bridgeReqs[1].query.base_index_id, "ci_base_v3");

    // 2. API-changed edit (api_changed_paths): indexes packages/core AND transitive dependents apps/web & apps/mobile (not apps/admin).
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = {
      index: { id: "ci_base_v3", commit_id: "c1" },
      diff: {
        base_commit_id: "c1",
        head_commit_id: "c3",
        changed_paths: ["packages/core/src/a.ts"],
        deleted_paths: [],
        api_changed_paths: ["packages/core/src/a.ts"],
        api_unchanged_paths: [],
        truncated: false,
      },
    };
    const apiChangedRes = await runBashAsync(codeintelScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(apiChangedRes.status, 0, apiChangedRes.stderr + apiChangedRes.stdout);
    assert.match(apiChangedRes.stdout, /mode=delta/);
    assert.doesNotMatch(apiChangedRes.stdout, /early-cutoff skipped/);
    assert.deepEqual(JSON.parse(readFileSync(callLog, "utf8").trim()), [
      "apps/mobile/tsconfig.codeintel.json",
      "apps/web/tsconfig.codeintel.json",
      "packages/core/tsconfig.codeintel.json",
    ]);
    assert.equal(bridgeReqs[1].query.base_index_id, "ci_base_v3");

    // 3. Defense in depth: root config file still triggers full rebuild even if listed in api_unchanged_paths.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = {
      index: { id: "ci_base_v3", commit_id: "c1" },
      diff: {
        base_commit_id: "c1",
        head_commit_id: "c4",
        changed_paths: ["package.json"],
        deleted_paths: [],
        api_changed_paths: [],
        api_unchanged_paths: ["package.json"],
        truncated: false,
      },
    };
    const rootCfgRes = await runBashAsync(codeintelScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(rootCfgRes.status, 0, rootCfgRes.stderr + rootCfgRes.stdout);
    assert.match(rootCfgRes.stdout, /mode=full/);
    assert.equal(JSON.parse(readFileSync(callLog, "utf8").trim()).length, 4);
    assert.equal(bridgeReqs[1].query.base_index_id, undefined);

    // 4. Older server omitting api_changed_paths / api_unchanged_paths still expands reverse dependents.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = {
      index: { id: "ci_base_v3", commit_id: "c1" },
      diff: {
        base_commit_id: "c1",
        head_commit_id: "c5",
        changed_paths: ["packages/core/src/a.ts"],
        deleted_paths: [],
        truncated: false,
      },
    };
    const legacyRes = await runBashAsync(codeintelScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(legacyRes.status, 0, legacyRes.stderr + legacyRes.stdout);
    assert.match(legacyRes.stdout, /mode=delta/);
    assert.deepEqual(JSON.parse(readFileSync(callLog, "utf8").trim()), [
      "apps/mobile/tsconfig.codeintel.json",
      "apps/web/tsconfig.codeintel.json",
      "packages/core/tsconfig.codeintel.json",
    ]);

    // 5. Deleted file in packages/core alongside body-only edit expands reverse dependents.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = {
      index: { id: "ci_base_v3", commit_id: "c1" },
      diff: {
        base_commit_id: "c1",
        head_commit_id: "c6",
        changed_paths: ["packages/core/src/a.ts"],
        deleted_paths: ["packages/core/src/old.ts"],
        api_changed_paths: [],
        api_unchanged_paths: ["packages/core/src/a.ts"],
        truncated: false,
      },
    };
    const delMixedRes = await runBashAsync(codeintelScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(delMixedRes.status, 0, delMixedRes.stderr + delMixedRes.stdout);
    assert.match(delMixedRes.stdout, /mode=delta/);
    assert.deepEqual(JSON.parse(readFileSync(callLog, "utf8").trim()), [
      "apps/mobile/tsconfig.codeintel.json",
      "apps/web/tsconfig.codeintel.json",
      "packages/core/tsconfig.codeintel.json",
    ]);
    assert.deepEqual(bridgeReqs[1].deletePaths, ["packages/core/src/old.ts"]);
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip-jvm.sh supports CodeIntel v3 early-cutoff diff classification (api_changed_paths / api_unchanged_paths)", async () => {
  const jvmScriptPath = join(process.cwd(), "scripts", "codeintel-scip-jvm.sh");
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-jvm-cutoff-"));
  const bridgeReqs = [];
  let latestResponse = null;

  const bridgeServer = await startMockHttpServer((req, res) => {
    const url = new URL(req.url, "http://127.0.0.1");
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      bridgeReqs.push({
        method: req.method,
        path: url.pathname,
        query: Object.fromEntries(url.searchParams.entries()),
        deletePaths: url.searchParams.getAll("delete_path"),
        bytes: Buffer.concat(chunks).length,
      });
      if (req.method === "GET") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify(latestResponse));
        return;
      }
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          id: "ci_jvm_v3_new",
          slice: "acme/app",
          commit_id: "sha256:new",
          indexer_name: "scip-java",
          document_count: 42,
          symbol_count: 400,
          occurrence_count: 1500,
        }),
      );
    });
  });

  try {
    mkdirSync(join(dir, "core", "model"), { recursive: true });
    mkdirSync(join(dir, "feature", "chat"), { recursive: true });
    mkdirSync(join(dir, "feature", "profile"), { recursive: true });
    mkdirSync(join(dir, "app"), { recursive: true });
    writeFileSync(
      join(dir, "settings.gradle.kts"),
      'include(":core:model")\ninclude(":feature:chat")\ninclude(":feature:profile")\ninclude(":app")\n',
    );
    writeFileSync(join(dir, "core", "model", "build.gradle.kts"), 'plugins { alias(libs.plugins.kotlin.jvm) }\n');
    writeFileSync(
      join(dir, "feature", "chat", "build.gradle.kts"),
      'plugins { alias(libs.plugins.android.library) }\ndependencies { implementation(project(":core:model")) }\n',
    );
    writeFileSync(join(dir, "feature", "profile", "build.gradle.kts"), 'plugins { alias(libs.plugins.android.library) }\n');
    writeFileSync(
      join(dir, "app", "build.gradle.kts"),
      'plugins { alias(libs.plugins.android.application) }\ndependencies { implementation(project(":feature:chat")) }\n',
    );

    const fakeScipJava = join(dir, "fake-scip-java");
    const callLog = join(dir, "jvm-calls.log");
    writeFileSync(
      fakeScipJava,
      `#!/usr/bin/env bash
set -euo pipefail
out=""
args=("$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[$i]}" = "--output" ]; then
    out="\${args[$((i+1))]}"
  fi
done
echo "$*" >> ${JSON.stringify(callLog)}
printf 'fake-jvm-scip' > "$out"
`,
    );
    chmodSync(fakeScipJava, 0o755);

    const baseEnv = {
      ...process.env,
      GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
      INPUT_SLICE: "acme/app",
      INPUT_USE_LOCAL_CACHES: "false",
      CODEINTEL_SCIP_JAVA_BIN: fakeScipJava,
    };

    // 1. Body-only edit in :core:model indexes ONLY :core:model and skips dependents :feature:chat & :app.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = {
      index: { id: "ci_base_jvm_v3", commit_id: "c1" },
      diff: {
        base_commit_id: "c1",
        head_commit_id: "c2",
        changed_paths: ["core/model/src/User.kt"],
        deleted_paths: [],
        api_changed_paths: [],
        api_unchanged_paths: ["core/model/src/User.kt"],
        truncated: false,
      },
    };
    const bodyOnlyRes = await runBashAsync(jvmScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(bodyOnlyRes.status, 0, bodyOnlyRes.stderr + bodyOnlyRes.stdout);
    assert.match(bodyOnlyRes.stdout, /mode=delta/);
    assert.match(bodyOnlyRes.stdout, /1 changed module\(s\), early-cutoff skipped 2 downstream dependent\(s\)/);
    const bodyInvoked = readFileSync(callLog, "utf8").trim();
    assert.match(bodyInvoked, /:core:model:compileKotlin/);
    assert.doesNotMatch(bodyInvoked, /:feature:chat:/);
    assert.doesNotMatch(bodyInvoked, /:app:/);
    assert.doesNotMatch(bodyInvoked, /:feature:profile:/);
    assert.equal(bridgeReqs[1].query.base_index_id, "ci_base_jvm_v3");

    // 2. API-changed edit in :core:model expands transitively to :feature:chat and :app (not :feature:profile).
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = {
      index: { id: "ci_base_jvm_v3", commit_id: "c1" },
      diff: {
        base_commit_id: "c1",
        head_commit_id: "c3",
        changed_paths: ["core/model/src/User.kt"],
        deleted_paths: [],
        api_changed_paths: ["core/model/src/User.kt"],
        api_unchanged_paths: [],
        truncated: false,
      },
    };
    const apiChangedRes = await runBashAsync(jvmScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(apiChangedRes.status, 0, apiChangedRes.stderr + apiChangedRes.stdout);
    assert.match(apiChangedRes.stdout, /mode=delta/);
    assert.doesNotMatch(apiChangedRes.stdout, /early-cutoff skipped/);
    const apiInvoked = readFileSync(callLog, "utf8").trim();
    assert.match(apiInvoked, /:core:model:compileKotlin/);
    assert.match(apiInvoked, /:feature:chat:compileDebugKotlin/);
    assert.match(apiInvoked, /:app:compileDebugKotlin/);
    assert.doesNotMatch(apiInvoked, /:feature:profile:/);
    assert.equal(bridgeReqs[1].query.base_index_id, "ci_base_jvm_v3");

    // 3. Defense in depth: root Gradle config triggers full rebuild even if listed in api_unchanged_paths.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = {
      index: { id: "ci_base_jvm_v3", commit_id: "c1" },
      diff: {
        base_commit_id: "c1",
        head_commit_id: "c4",
        changed_paths: ["gradle/libs.versions.toml"],
        deleted_paths: [],
        api_changed_paths: [],
        api_unchanged_paths: ["gradle/libs.versions.toml"],
        truncated: false,
      },
    };
    const rootCfgRes = await runBashAsync(jvmScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(rootCfgRes.status, 0, rootCfgRes.stderr + rootCfgRes.stdout);
    assert.match(rootCfgRes.stdout, /mode=full/);
    assert.equal(bridgeReqs[1].query.base_index_id, undefined);

    // 4. Older server omitting api_changed_paths / api_unchanged_paths expands reverse dependents as before.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = {
      index: { id: "ci_base_jvm_v3", commit_id: "c1" },
      diff: {
        base_commit_id: "c1",
        head_commit_id: "c5",
        changed_paths: ["core/model/src/User.kt"],
        deleted_paths: [],
        truncated: false,
      },
    };
    const legacyRes = await runBashAsync(jvmScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(legacyRes.status, 0, legacyRes.stderr + legacyRes.stdout);
    assert.match(legacyRes.stdout, /mode=delta/);
    const legacyInvoked = readFileSync(callLog, "utf8").trim();
    assert.match(legacyInvoked, /:core:model:compileKotlin/);
    assert.match(legacyInvoked, /:feature:chat:compileDebugKotlin/);
    assert.match(legacyInvoked, /:app:compileDebugKotlin/);
    assert.doesNotMatch(legacyInvoked, /:feature:profile:/);
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip-jvm.sh preserves or safely defaults GRADLE_OPTS javax.net.ssl.trustStore and runs setup_command", async () => {
  const jvmScriptPath = join(process.cwd(), "scripts", "codeintel-scip-jvm.sh");
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-jvm-opts-"));

  try {
    writeFileSync(join(dir, "build.gradle.kts"), 'plugins { id("java") }\n');
    const fakeScipJava = join(dir, "fake-scip-java");
    const envLog = join(dir, "gradle-opts.log");
    writeFileSync(
      fakeScipJava,
      `#!/usr/bin/env bash
set -euo pipefail
out=""
args=("$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[$i]}" = "--output" ]; then
    out="\${args[$((i+1))]}"
  fi
done
echo "GRADLE_OPTS=\${GRADLE_OPTS:-}" >> ${JSON.stringify(envLog)}
printf 'fake-jvm-scip' > "$out"
`,
    );
    chmodSync(fakeScipJava, 0o755);

    // 1. Default GRADLE_OPTS when unset + setup_command executes before indexing.
    const env1 = {
      ...process.env,
      CODEINTEL_DRY_RUN: "1",
      INPUT_USE_LOCAL_CACHES: "false",
      INPUT_SETUP_COMMAND: "echo SETUP_RAN_OK",
      CODEINTEL_SCIP_JAVA_BIN: fakeScipJava,
    };
    delete env1.GRADLE_OPTS;
    const res1 = await runBashAsync(jvmScriptPath, { cwd: dir, env: env1 });
    assert.equal(res1.status, 0, res1.stderr + res1.stdout);
    assert.match(res1.stdout, /SETUP_RAN_OK/);
    const line1 = readFileSync(envLog, "utf8").trim();
    if (existsSync("/etc/ssl/certs/java/cacerts")) {
      assert.match(line1, /-Djavax\.net\.ssl\.trustStore=\/etc\/ssl\/certs\/java\/cacerts/);
    }

    // 2. Explicit caller javax.net.ssl.trustStore in GRADLE_OPTS is never overwritten or duplicated.
    writeFileSync(envLog, "");
    const res2 = await runBashAsync(jvmScriptPath, {
      cwd: dir,
      env: {
        ...env1,
        GRADLE_OPTS: "-Xmx2g -Djavax.net.ssl.trustStore=/custom/cacerts",
      },
    });
    assert.equal(res2.status, 0, res2.stderr + res2.stdout);
    assert.equal(
      readFileSync(envLog, "utf8").trim(),
      "GRADLE_OPTS=-Xmx2g -Djavax.net.ssl.trustStore=/custom/cacerts",
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

const rustScriptPath = fileURLToPath(new URL("../scripts/codeintel-scip-rust.sh", import.meta.url));
const rustTemplatePath = fileURLToPath(new URL("../codeintel-scip-rust.yaml", import.meta.url));

test("codeintel-scip-rust.yaml template matches conventions and scripts/codeintel-scip-rust.sh passes syntax check", () => {
  assert.ok(existsSync(rustTemplatePath), "codeintel-scip-rust.yaml must exist");
  assert.ok(existsSync(rustScriptPath), "scripts/codeintel-scip-rust.sh must exist");

  const yaml = readFileSync(rustTemplatePath, "utf8");
  assert.match(yaml, /^version:\s*1$/m);
  for (const inputName of [
    "slice:",
    "workdir:",
    "path_prefix:",
    "full_index:",
    "setup_command:",
    "rust_analyzer_args:",
    "indexer_version:",
    "server_addr:",
    "gs_bin:",
  ]) {
    assert.ok(yaml.includes(`  ${inputName}`), `expected input ${inputName} in codeintel-scip-rust.yaml`);
  }
  assert.match(yaml, /script:\s*scripts\/codeintel-scip-rust\.sh/);
  assert.match(yaml, /\.rust-analyzer-cache/);

  const bashCheck = spawnSync("bash", ["-n", rustScriptPath], { encoding: "utf8" });
  assert.equal(bashCheck.status, 0, bashCheck.stderr);
});

test("codeintel-scip-rust.sh dry-run planning handles early-cutoff noop, non-Rust noop, Cargo.toml/Cargo.lock/build.rs triggers, and full_index", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-rust-plan-"));
  try {
    const fakeRA = join(dir, "fake-rust-analyzer");
    const callLog = join(dir, "ra-calls.log");
    const setupLog = join(dir, "setup.log");
    const latestFile = join(dir, "latest.json");
    const outFile = join(dir, "outputs.txt");
    const dryOut = join(dir, "dry-out.scip.gz");

    writeFileSync(
      fakeRA,
      `#!/usr/bin/env bash
set -euo pipefail
if [ "\${1:-}" = "--version" ]; then
  echo "rust-analyzer 0.3.2290-standalone (abc123456 2026-12-14)"
  exit 0
fi
if [ "\${1:-}" = "scip" ] && [ "\${2:-}" = "--help" ]; then
  echo "USAGE: rust-analyzer scip [OPTIONS] <PATH>"
  echo "  --output <PATH>"
  echo "  --config-path <PATH>"
  echo "  --exclude-vendored-libraries"
  exit 0
fi
out=""
args=("$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[$i]}" = "--output" ]; then
    out="\${args[$((i+1))]}"
  fi
done
echo "RA_LRU_CAP=\${RA_LRU_CAP:-} $*" >> ${JSON.stringify(callLog)}
printf 'MOCK_RUST_SCIP_BYTES' > "$out"
`,
    );
    chmodSync(fakeRA, 0o755);

    const runPlanCase = async (latestPayload, extraEnv = {}) => {
      writeFileSync(callLog, "");
      writeFileSync(setupLog, "");
      writeFileSync(outFile, "");
      rmSync(dryOut, { force: true });
      if (latestPayload === null) {
        rmSync(latestFile, { force: true });
      } else {
        writeFileSync(latestFile, JSON.stringify(latestPayload));
      }
      const res = await runBashAsync(rustScriptPath, {
        cwd: dir,
        env: {
          ...process.env,
          CODEINTEL_DRY_RUN: "1",
          CODEINTEL_DRY_RUN_OUT: dryOut,
          CODEINTEL_RUST_ANALYZER_BIN: fakeRA,
          CODEINTEL_LATEST_JSON_FILE: latestFile,
          GITSLICE_OUTPUT: outFile,
          INPUT_SLICE: "acme/repo",
          INPUT_PATH_PREFIX: "crates",
          INPUT_SETUP_COMMAND: `echo setup-ran >> ${JSON.stringify(setupLog)}`,
          ...extraEnv,
        },
      });
      const outputs = Object.fromEntries(
        readFileSync(outFile, "utf8")
          .trim()
          .split("\n")
          .filter(Boolean)
          .map((line) => {
            const idx = line.indexOf("=");
            return [line.slice(0, idx), line.slice(idx + 1)];
          }),
      );
      return {
        res,
        outputs,
        raCalls: readFileSync(callLog, "utf8").trim(),
        setupRan: readFileSync(setupLog, "utf8").trim().length > 0,
      };
    };

    const baseIndex = {
      id: "ci_base_rust_1",
      slice: "acme/repo",
      commit_id: "sha256:base1111",
      indexer_name: "rust-analyzer",
      document_count: 55,
      symbol_count: 420,
      occurrence_count: 1900,
    };

    // 1. No previous index -> full mode.
    const cold = await runPlanCase(null);
    assert.equal(cold.res.status, 0, cold.res.stderr + cold.res.stdout);
    assert.match(cold.res.stdout, /mode=full/);
    assert.equal(cold.outputs.mode, "full");
    assert.equal(cold.setupRan, true);
    assert.match(cold.raCalls, /^RA_LRU_CAP=64 scip \. --output .*--exclude-vendored-libraries.*--config-path /);
    assert.equal(gunzipSync(readFileSync(dryOut)).toString("utf8"), "MOCK_RUST_SCIP_BYTES");

    // 2. Non-Rust changes only -> noop skip without running setup or rust-analyzer.
    const nonRust = await runPlanCase({
      index: baseIndex,
      diff: {
        base_commit_id: "sha256:base1111",
        head_commit_id: "sha256:head2222",
        changed_paths: ["turbo/apps/web/src/App.tsx", "crates/README.md", "android/Main.kt"],
        deleted_paths: ["docs/old.md"],
        api_changed_paths: ["turbo/apps/web/src/App.tsx"],
        api_unchanged_paths: [],
        truncated: false,
      },
    });
    assert.equal(nonRust.res.status, 0, nonRust.res.stderr + nonRust.res.stdout);
    assert.match(nonRust.res.stdout, /mode=noop/);
    assert.equal(nonRust.outputs.mode, "noop");
    assert.equal(nonRust.outputs.index_id, "ci_base_rust_1");
    assert.equal(nonRust.outputs.indexer_name, "rust-analyzer");
    assert.equal(nonRust.outputs.document_count, "55");
    assert.equal(nonRust.raCalls, "");
    assert.equal(nonRust.setupRan, false);

    // 3. CodeIntel v3 early-cutoff: body-only .rs edits (all in api_unchanged_paths) -> noop skip!
    const bodyOnly = await runPlanCase({
      index: baseIndex,
      diff: {
        base_commit_id: "sha256:base1111",
        head_commit_id: "sha256:head3333",
        changed_paths: ["crates/runner/src/lib.rs", "crates/types/src/util.rs", "README.md"],
        deleted_paths: [],
        api_changed_paths: [],
        api_unchanged_paths: ["crates/runner/src/lib.rs", "crates/types/src/util.rs"],
        truncated: false,
      },
    });
    assert.equal(bodyOnly.res.status, 0, bodyOnly.res.stderr + bodyOnly.res.stdout);
    assert.match(bodyOnly.res.stdout, /mode=noop/);
    assert.match(bodyOnly.res.stdout, /early-cutoff/);
    assert.equal(bodyOnly.outputs.mode, "noop");
    assert.equal(bodyOnly.outputs.index_id, "ci_base_rust_1");
    assert.equal(bodyOnly.raCalls, "");
    assert.equal(bodyOnly.setupRan, false);

    // 4. Cargo.toml change triggers full index (defense in depth even if in api_unchanged_paths).
    const cargoToml = await runPlanCase({
      index: baseIndex,
      diff: {
        base_commit_id: "sha256:base1111",
        head_commit_id: "sha256:head4444",
        changed_paths: ["crates/runner/Cargo.toml", "crates/runner/src/lib.rs"],
        deleted_paths: [],
        api_changed_paths: [],
        api_unchanged_paths: ["crates/runner/Cargo.toml", "crates/runner/src/lib.rs"],
        truncated: false,
      },
    });
    assert.equal(cargoToml.res.status, 0, cargoToml.res.stderr + cargoToml.res.stdout);
    assert.match(cargoToml.res.stdout, /mode=full/);
    assert.match(cargoToml.res.stdout, /Cargo\.toml/);
    assert.equal(cargoToml.outputs.mode, "full");
    assert.match(cargoToml.raCalls, /^RA_LRU_CAP=64 scip \. --output /);

    // 5. Cargo.lock and build.rs changes also trigger full index.
    for (const cfgPath of ["crates/Cargo.lock", "crates/runner/build.rs", "crates/.cargo/config.toml", "crates/rust-toolchain.toml"]) {
      const cfgRes = await runPlanCase({
        index: baseIndex,
        diff: {
          base_commit_id: "sha256:base1111",
          head_commit_id: "sha256:head5555",
          changed_paths: [cfgPath],
          deleted_paths: [],
          api_changed_paths: [],
          api_unchanged_paths: [cfgPath],
          truncated: false,
        },
      });
      assert.equal(cfgRes.res.status, 0, `${cfgPath}: ${cfgRes.res.stderr}${cfgRes.res.stdout}`);
      assert.match(cfgRes.res.stdout, /mode=full/, `${cfgPath} must trigger full index`);
      assert.equal(cfgRes.outputs.mode, "full");
    }

    // 6. API-changed .rs edit triggers full index.
    const apiChanged = await runPlanCase({
      index: baseIndex,
      diff: {
        base_commit_id: "sha256:base1111",
        head_commit_id: "sha256:head6666",
        changed_paths: ["crates/runner/src/lib.rs"],
        deleted_paths: [],
        api_changed_paths: ["crates/runner/src/lib.rs"],
        api_unchanged_paths: [],
        truncated: false,
      },
    });
    assert.equal(apiChanged.res.status, 0, apiChanged.res.stderr + apiChanged.res.stdout);
    assert.match(apiChanged.res.stdout, /mode=full/);
    assert.match(apiChanged.raCalls, /^RA_LRU_CAP=64 scip \. --output /);

    // 7. full_index=true overrides early-cutoff noop.
    const forced = await runPlanCase(
      {
        index: baseIndex,
        diff: {
          base_commit_id: "sha256:base1111",
          head_commit_id: "sha256:head7777",
          changed_paths: ["crates/runner/src/lib.rs"],
          deleted_paths: [],
          api_changed_paths: [],
          api_unchanged_paths: ["crates/runner/src/lib.rs"],
          truncated: false,
        },
      },
      { INPUT_FULL_INDEX: "true" },
    );
    assert.equal(forced.res.status, 0, forced.res.stderr + forced.res.stdout);
    assert.match(forced.res.stdout, /mode=full/);
    assert.match(forced.raCalls, /^RA_LRU_CAP=64 scip \. --output /);

    // 8. Legacy server omitting api_changed_paths / api_unchanged_paths still indexes .rs changes.
    const legacy = await runPlanCase({
      index: baseIndex,
      diff: {
        base_commit_id: "sha256:base1111",
        head_commit_id: "sha256:head8888",
        changed_paths: ["crates/runner/src/lib.rs"],
        deleted_paths: [],
        truncated: false,
      },
    });
    assert.equal(legacy.res.status, 0, legacy.res.stderr + legacy.res.stdout);
    assert.match(legacy.res.stdout, /mode=full/);
    assert.match(legacy.raCalls, /^RA_LRU_CAP=64 scip \. --output /);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip-rust.sh runs mock rust-analyzer, isolates CARGO_HOME, uploads gzipped SCIP via bridge, and handles delete_only & 404 fallback", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-rust-bridge-"));
  const bridgeReqs = [];
  let latestResponse = { index: null };
  let postStatusOverride = 200;

  const bridgeServer = await startMockHttpServer((req, res) => {
    const url = new URL(req.url, "http://127.0.0.1");
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      const body = Buffer.concat(chunks);
      bridgeReqs.push({
        method: req.method,
        path: url.pathname,
        query: Object.fromEntries(url.searchParams.entries()),
        deletePaths: url.searchParams.getAll("delete_path"),
        contentType: req.headers["content-type"] || "",
        body,
      });
      if (req.method === "GET") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify(latestResponse));
        return;
      }
      if (postStatusOverride !== 200) {
        const status = postStatusOverride;
        postStatusOverride = 200;
        res.writeHead(status, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: `override ${status}` }));
        return;
      }
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          id: "ci_rust_new_1",
          slice: "acme/crates",
          commit_id: "sha256:rustnew1234",
          indexer_name: "rust-analyzer",
          document_count: 64,
          symbol_count: 512,
          occurrence_count: 2048,
        }),
      );
    });
  });

  try {
    const binDir = join(dir, "bin");
    mkdirSync(binDir);
    mkdirSync(join(dir, ".cargo-home"));
    const callLog = join(dir, "ra-calls.log");
    const gsAutoLog = join(dir, "gs-auto.jsonl");

    writeFileSync(
      join(binDir, "rust-analyzer"),
      `#!/usr/bin/env bash
set -euo pipefail
if [ "\${1:-}" = "--version" ]; then
  echo "rust-analyzer 0.3.2290-standalone (deadbeef 2026-12-14)"
  exit 0
fi
out=""
args=("$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[$i]}" = "--output" ]; then
    out="\${args[$((i+1))]}"
  fi
done
echo "CARGO_HOME=\${CARGO_HOME:-} ARGS=$*" >> ${JSON.stringify(callLog)}
printf 'RUST_SCIP_PROTOBUF_PAYLOAD' > "$out"
`,
    );
    chmodSync(join(binDir, "rust-analyzer"), 0o755);

    writeFileSync(
      join(binDir, "gs-auto"),
      `#!/usr/bin/env bash
node -e 'console.log(JSON.stringify(process.argv.slice(1)))' -- "$@" >> ${JSON.stringify(gsAutoLog)}
if [ "$1" = "artifact" ] && [ "$2" = "upload" ]; then
  echo '{"id":"art_rs_1","name":"codeintel-rust.scip.gz","codeintel":{"id":"ci_rust_art_1","slice":"acme/crates","commit_id":"sha256:art111","indexer_name":"rust-analyzer","document_count":12,"symbol_count":90,"occurrence_count":300}}'
fi
`,
    );
    chmodSync(join(binDir, "gs-auto"), 0o755);

    const baseEnv = {
      ...process.env,
      PATH: `${binDir}:${process.env.PATH}`,
      GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
      INPUT_SLICE: "acme/crates",
      INPUT_PATH_PREFIX: "crates",
      INPUT_RUST_ANALYZER_ARGS: "--exclude-vendored-libraries",
    };
    delete baseEnv.CARGO_HOME;
    delete baseEnv.GITSLICE_OUTPUT;

    // 1. Full upload via POST /codeintel with gzip payload, indexer, indexer_version, path_prefix, slice.
    const fullRes = await runBashAsync(rustScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(fullRes.status, 0, fullRes.stderr + fullRes.stdout);
    assert.equal(bridgeReqs.length, 2);
    assert.equal(bridgeReqs[0].method, "GET");
    assert.equal(bridgeReqs[0].query.indexer, "rust-analyzer");
    assert.equal(bridgeReqs[0].query.path_prefix, "crates");
    assert.equal(bridgeReqs[1].method, "POST");
    assert.equal(bridgeReqs[1].path, "/codeintel");
    assert.equal(bridgeReqs[1].contentType, "application/gzip");
    assert.equal(bridgeReqs[1].query.indexer, "rust-analyzer");
    assert.equal(bridgeReqs[1].query.indexer_version, "0.3.2290-standalone");
    assert.equal(bridgeReqs[1].query.path_prefix, "crates");
    assert.equal(bridgeReqs[1].query.slice, "acme/crates");
    assert.equal(gunzipSync(bridgeReqs[1].body).toString("utf8"), "RUST_SCIP_PROTOBUF_PAYLOAD");

    const raLog = readFileSync(callLog, "utf8").trim();
    assert.ok(raLog.includes(`CARGO_HOME=${join(dir, ".cargo-home")}`), `expected isolated CARGO_HOME in: ${raLog}`);
    assert.match(raLog, /ARGS=scip \. --output .* --exclude-vendored-libraries$/);

    const gsAutoCalls = readGsAutoCalls(gsAutoLog);
    assert.ok(gsAutoCalls.some((c) => c[0] === "set-output" && c[1] === "index_id" && c[2] === "ci_rust_new_1"));
    assert.ok(gsAutoCalls.some((c) => c[0] === "set-output" && c[1] === "mode" && c[2] === "full"));

    // 2. Delete-only when only .rs files are deleted (rust-analyzer must NOT run).
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = {
      index: { id: "ci_rust_base", commit_id: "sha256:c1" },
      diff: {
        base_commit_id: "sha256:c1",
        head_commit_id: "sha256:c2",
        changed_paths: [],
        deleted_paths: ["crates/old_mod/src/legacy.rs"],
        api_changed_paths: [],
        api_unchanged_paths: [],
        truncated: false,
      },
    };
    const delRes = await runBashAsync(rustScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(delRes.status, 0, delRes.stderr + delRes.stdout);
    assert.match(delRes.stdout, /mode=delete_only/);
    assert.equal(readFileSync(callLog, "utf8").trim(), "");
    assert.equal(bridgeReqs.length, 2);
    assert.equal(bridgeReqs[1].query.base_index_id, "ci_rust_base");
    assert.deepEqual(bridgeReqs[1].deletePaths, ["old_mod/src/legacy.rs"]);

    // 3. HTTP 412 on delete_only falls back to full rust-analyzer index.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    postStatusOverride = 412;
    const fbRes = await runBashAsync(rustScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(fbRes.status, 0, fbRes.stderr + fbRes.stdout);
    assert.equal(bridgeReqs.length, 3);
    assert.match(readFileSync(callLog, "utf8").trim(), /ARGS=scip \./);
    assert.equal(bridgeReqs[2].query.base_index_id, undefined);

    // 4. Fallback to gs-auto artifact upload codeintel-rust.scip.gz when POST /codeintel returns 404.
    bridgeReqs.length = 0;
    writeFileSync(gsAutoLog, "");
    latestResponse = { index: null };
    postStatusOverride = 404;
    const artRes = await runBashAsync(rustScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(artRes.status, 0, artRes.stderr + artRes.stdout);
    const artCalls = readGsAutoCalls(gsAutoLog);
    assert.ok(artCalls.some((c) => c[0] === "artifact" && c[1] === "upload" && c[2] === "codeintel-rust.scip.gz"));
    assert.ok(artCalls.some((c) => c[0] === "set-output" && c[1] === "index_id" && c[2] === "ci_rust_art_1"));
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip-rust.sh downloads and caches rust-analyzer when PATH has a non-functional rustup shim, and validates inputs", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-rust-dl-"));
  const downloadReqs = [];

  const mockBinaryScript = `#!/usr/bin/env bash
set -euo pipefail
if [ "\${1:-}" = "--version" ]; then
  echo "rust-analyzer 0.3.2290-standalone (cached 2026-12-14)"
  exit 0
fi
out=""
args=("$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[$i]}" = "--output" ]; then
    out="\${args[$((i+1))]}"
  fi
done
printf 'DOWNLOADED_RA_SCIP' > "$out"
`;
  const mockGz = gzipSync(Buffer.from(mockBinaryScript, "utf8"));

  const releaseServer = await startMockHttpServer((req, res) => {
    downloadReqs.push(req.url);
    res.writeHead(200, { "Content-Type": "application/gzip" });
    res.end(mockGz);
  });

  try {
    const shimBinDir = join(dir, "shim-bin");
    mkdirSync(shimBinDir);
    // Simulate rustup proxy shim that exists on PATH but fails --version because rust-analyzer component isn't installed.
    writeFileSync(
      join(shimBinDir, "rust-analyzer"),
      `#!/usr/bin/env bash
echo "error: Unknown binary 'rust-analyzer' in official toolchain" >&2
exit 1
`,
    );
    chmodSync(join(shimBinDir, "rust-analyzer"), 0o755);

    const cacheDir = join(dir, ".rust-analyzer-cache");
    const env = {
      ...process.env,
      PATH: `${shimBinDir}:/usr/bin:/bin`,
      CODEINTEL_DRY_RUN: "1",
      CODEINTEL_RA_RELEASES_BASE: releaseServer.baseUrl,
      CODEINTEL_RA_CACHE_DIR: cacheDir,
      INPUT_INDEXER_VERSION: "2026-12-14",
    };
    delete env.CARGO_HOME;
    delete env.GITSLICE_BRIDGE_URL;
    delete env.GS_CODEINTEL_TOKEN;
    delete env.GS_TOKEN;

    // 1. Cold run: ignores broken rustup shim, downloads & decompresses release binary, caches it.
    const coldRes = await runBashAsync(rustScriptPath, { cwd: dir, env });
    assert.equal(coldRes.status, 0, coldRes.stderr + coldRes.stdout);
    assert.equal(downloadReqs.length, 1);
    assert.match(downloadReqs[0], /^\/download\/2026-12-14\/rust-analyzer-(x86_64|aarch64)-(unknown-linux-gnu|apple-darwin)\.gz$/);
    assert.equal(readFileSync(join(cacheDir, ".version"), "utf8").trim(), "2026-12-14");

    // 2. Warm run: reuses cached rust-analyzer with zero downloads.
    const warmRes = await runBashAsync(rustScriptPath, { cwd: dir, env });
    assert.equal(warmRes.status, 0, warmRes.stderr + warmRes.stdout);
    assert.equal(downloadReqs.length, 1, "expected zero downloads on warm cache hit");
    assert.match(warmRes.stdout, /reusing cached rust-analyzer@2026-12-14/);

    // 3. Outside automation bridge without GS_CODEINTEL_TOKEN -> clean exit 0 skip.
    const skipEnv = { ...env };
    delete skipEnv.CODEINTEL_DRY_RUN;
    const skipRes = await runBashAsync(rustScriptPath, { cwd: dir, env: skipEnv });
    assert.equal(skipRes.status, 0, skipRes.stderr + skipRes.stdout);
    assert.match(skipRes.stdout, /skipping SCIP upload/);

    // 4. Rejects traversal in workdir and shell injection in indexer_version.
    const badWorkdir = await runBashAsync(rustScriptPath, { cwd: dir, env: { ...env, INPUT_WORKDIR: "../escape" } });
    assert.notEqual(badWorkdir.status, 0);
    assert.match(badWorkdir.stderr, /relative path/);

    const badVer = await runBashAsync(rustScriptPath, { cwd: dir, env: { ...env, INPUT_INDEXER_VERSION: "latest;id" } });
    assert.notEqual(badVer.status, 0);
    assert.match(badVer.stderr, /invalid indexer_version/);
  } finally {
    await releaseServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------------------
// codeintel-scip-swift tests
// ---------------------------------------------------------------------------

const swiftScriptPath = fileURLToPath(new URL("../scripts/codeintel-scip-swift.sh", import.meta.url));
const swiftTemplatePath = fileURLToPath(new URL("../codeintel-scip-swift.yaml", import.meta.url));

test("codeintel-scip-swift.yaml template matches conventions and scripts/codeintel-scip-swift.sh passes syntax check", () => {
  assert.ok(existsSync(swiftTemplatePath), "codeintel-scip-swift.yaml must exist");
  assert.ok(existsSync(swiftScriptPath), "scripts/codeintel-scip-swift.sh must exist");

  const yaml = readFileSync(swiftTemplatePath, "utf8");
  for (const inputName of [
    "slice:",
    "workdir:",
    "path_prefix:",
    "build_tool:",
    "scheme:",
    "destination:",
    "configuration:",
    "full_index:",
    "index_only:",
    "cache_dir:",
    "setup_command:",
    "scip_swift_args:",
    "indexer_version:",
    "server_addr:",
    "gs_bin:",
  ]) {
    assert.ok(yaml.includes(`  ${inputName}`), `expected input ${inputName} in codeintel-scip-swift.yaml`);
  }
  assert.match(yaml, /runs_on:\s*\[macos\]/);
  assert.doesNotMatch(yaml, /^\s*image:/m);
  assert.match(yaml, /script:\s*scripts\/codeintel-scip-swift\.sh/);

  const syntax = spawnSync("bash", ["-n", swiftScriptPath], { encoding: "utf8" });
  assert.equal(syntax.status, 0, syntax.stderr);
});

test("codeintel-scip-swift.sh dry-run planning handles early-cutoff noop, non-Swift noop, Package.swift/pbxproj triggers, and full_index", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-swift-plan-"));
  try {
    const mockBin = join(dir, "mock-scip-swift");
    const callLog = join(dir, "scip-swift-calls.log");
    writeFileSync(
      mockBin,
      `#!/usr/bin/env bash
set -euo pipefail
if [ "\${1:-}" = "--version" ]; then
  echo "scip-swift 0.3.0 (swift 6.2.4)"
  exit 0
fi
printf 'ARGS=%s\n' "$*" >> "${callLog}"
out=""
args=("$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[$i]}" = "--output" ]; then
    out="\${args[$((i+1))]}"
  fi
done
printf 'MOCK_SWIFT_SCIP' > "$out"
`,
    );
    chmodSync(mockBin, 0o755);

    const latestFile = join(dir, "latest.json");
    const baseEnv = {
      ...process.env,
      CODEINTEL_DRY_RUN: "1",
      CODEINTEL_SCIP_SWIFT_BIN: mockBin,
      CODEINTEL_LATEST_JSON_FILE: latestFile,
      GITSLICE_FOLDER: "/okou-ai/okou/ios",
      INPUT_SLICE: "okou-ai/okou",
      INPUT_PATH_PREFIX: "ios",
    };

    // 1. Body-only Swift edit (api_unchanged_paths) -> early-cutoff noop without invoking scip-swift.
    writeFileSync(
      latestFile,
      JSON.stringify({
        found: true,
        index: { id: "ci_swift_1", commit_id: "sha256:base111", indexer_name: "scip-swift", document_count: 120 },
        diff: {
          base_commit_id: "sha256:base111",
          head_commit_id: "sha256:head222",
          changed_paths: ["ios/Okou/App/ChatView.swift"],
          deleted_paths: [],
          api_changed_paths: [],
          api_unchanged_paths: ["ios/Okou/App/ChatView.swift"],
        },
      }),
    );
    writeFileSync(callLog, "");
    const noopBody = await runBashAsync(swiftScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(noopBody.status, 0, noopBody.stderr + noopBody.stdout);
    assert.match(noopBody.stdout, /mode=noop \(early-cutoff: all 1 changed Swift file\(s\) are body-only/);
    assert.equal(readFileSync(callLog, "utf8").trim(), "");

    // 2. Non-Swift edit -> noop.
    writeFileSync(
      latestFile,
      JSON.stringify({
        found: true,
        index: { id: "ci_swift_1", commit_id: "sha256:base111", indexer_name: "scip-swift" },
        diff: {
          base_commit_id: "sha256:base111",
          head_commit_id: "sha256:head223",
          changed_paths: ["ios/README.md", "turbo/apps/web/index.ts"],
          deleted_paths: [],
          api_changed_paths: [],
          api_unchanged_paths: [],
        },
      }),
    );
    const noopOther = await runBashAsync(swiftScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(noopOther.status, 0, noopOther.stderr + noopOther.stdout);
    assert.match(noopOther.stdout, /mode=noop \(no Swift\/Xcode files changed/);
    assert.equal(readFileSync(callLog, "utf8").trim(), "");

    // 3. Public API change in .swift -> full rebuild.
    writeFileSync(
      latestFile,
      JSON.stringify({
        found: true,
        index: { id: "ci_swift_1", commit_id: "sha256:base111", indexer_name: "scip-swift" },
        diff: {
          base_commit_id: "sha256:base111",
          head_commit_id: "sha256:head224",
          changed_paths: ["ios/Packages/ChatDomain/Sources/ChatDomain/ChatModels.swift"],
          deleted_paths: [],
          api_changed_paths: ["ios/Packages/ChatDomain/Sources/ChatDomain/ChatModels.swift"],
          api_unchanged_paths: [],
        },
      }),
    );
    const fullApi = await runBashAsync(swiftScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(fullApi.status, 0, fullApi.stderr + fullApi.stdout);
    assert.match(fullApi.stdout, /mode=full \(1 Swift file\(s\) changed public API\/signatures/);
    assert.match(readFileSync(callLog, "utf8"), /ARGS=index \. --output .* --configuration debug --cache-dir /);

    // 4. project.pbxproj change -> full rebuild even if api_unchanged.
    writeFileSync(callLog, "");
    writeFileSync(
      latestFile,
      JSON.stringify({
        found: true,
        index: { id: "ci_swift_1", commit_id: "sha256:base111", indexer_name: "scip-swift" },
        diff: {
          base_commit_id: "sha256:base111",
          head_commit_id: "sha256:head225",
          changed_paths: ["ios/Okou.xcodeproj/project.pbxproj"],
          deleted_paths: [],
          api_changed_paths: [],
          api_unchanged_paths: ["ios/Okou.xcodeproj/project.pbxproj"],
        },
      }),
    );
    const fullPbx = await runBashAsync(swiftScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(fullPbx.status, 0, fullPbx.stderr + fullPbx.stdout);
    assert.match(fullPbx.stdout, /mode=full \(Swift\/Xcode config changed: Okou\.xcodeproj\/project\.pbxproj/);

    // 5. Package.swift change -> full rebuild.
    writeFileSync(callLog, "");
    writeFileSync(
      latestFile,
      JSON.stringify({
        found: true,
        index: { id: "ci_swift_1", commit_id: "sha256:base111", indexer_name: "scip-swift" },
        diff: {
          base_commit_id: "sha256:base111",
          head_commit_id: "sha256:head226",
          changed_paths: ["ios/Packages/ChatDomain/Package.swift"],
          deleted_paths: [],
          api_changed_paths: [],
          api_unchanged_paths: ["ios/Packages/ChatDomain/Package.swift"],
        },
      }),
    );
    const fullPkg = await runBashAsync(swiftScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(fullPkg.status, 0, fullPkg.stderr + fullPkg.stdout);
    assert.match(fullPkg.stdout, /mode=full \(Swift\/Xcode config changed: Packages\/ChatDomain\/Package\.swift/);

    // 6. full_index=true forces full rebuild and invalidates cache docs/manifest while preserving derived-data.
    const cacheDir = join(dir, ".scip-swift-cache");
    mkdirSync(join(cacheDir, "docs"), { recursive: true });
    mkdirSync(join(cacheDir, "derived-data"), { recursive: true });
    writeFileSync(join(cacheDir, "docs", "stale.scipdoc"), "old");
    writeFileSync(join(cacheDir, "manifest.json"), "{}");
    writeFileSync(join(cacheDir, "derived-data", "keep.txt"), "warm");
    writeFileSync(callLog, "");
    const forcedFull = await runBashAsync(swiftScriptPath, {
      cwd: dir,
      env: { ...baseEnv, INPUT_FULL_INDEX: "true" },
    });
    assert.equal(forcedFull.status, 0, forcedFull.stderr + forcedFull.stdout);
    assert.match(forcedFull.stdout, /mode=full \(full_index requested\)/);
    assert.equal(existsSync(join(cacheDir, "docs")), false);
    assert.equal(existsSync(join(cacheDir, "manifest.json")), false);
    assert.equal(existsSync(join(cacheDir, "derived-data", "keep.txt")), true);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip-swift.sh passes xcodebuild/scheme/destination flags, uploads gzipped SCIP via bridge, and handles delete_only & fallbacks", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-swift-bridge-"));
  const bridgeReqs = [];
  let latestResponse = { index: null };
  let postStatusOverride = 0;

  const bridgeServer = await startMockHttpServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      const body = Buffer.concat(chunks);
      const u = new URL(req.url, "http://127.0.0.1");
      bridgeReqs.push({
        method: req.method,
        pathname: u.pathname,
        query: Object.fromEntries(u.searchParams.entries()),
        deletePaths: u.searchParams.getAll("delete_path"),
        body,
      });
      if (req.method === "GET" && u.pathname === "/codeintel") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify(latestResponse));
        return;
      }
      if (req.method === "POST" && u.pathname === "/codeintel") {
        if (postStatusOverride !== 0) {
          const code = postStatusOverride;
          postStatusOverride = 0;
          res.writeHead(code, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: `forced ${code}` }));
          return;
        }
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(
          JSON.stringify({
            id: "ci_swift_up_1",
            slice: "okou-ai/okou",
            commit_id: "sha256:swiftcommit12345678",
            indexer_name: "scip-swift",
            document_count: 85,
            symbol_count: 1420,
            occurrence_count: 9800,
          }),
        );
        return;
      }
      res.writeHead(404);
      res.end("not found");
    });
  });

  try {
    const mockBinDir = join(dir, "bin");
    mkdirSync(mockBinDir);
    const callLog = join(dir, "scip-swift.log");
    const mockScipSwift = join(mockBinDir, "scip-swift");
    writeFileSync(
      mockScipSwift,
      `#!/usr/bin/env bash
set -euo pipefail
if [ "\${1:-}" = "--version" ]; then
  echo "scip-swift 0.3.0 (swift 6.2.4)"
  exit 0
fi
printf 'ARGS=%s\n' "$*" >> "${callLog}"
out=""
args=("$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[$i]}" = "--output" ]; then
    out="\${args[$((i+1))]}"
  fi
done
printf 'RAW_SWIFT_SCIP_PAYLOAD' > "$out"
`,
    );
    chmodSync(mockScipSwift, 0o755);

    const gsAutoLog = join(dir, "gs-auto.jsonl");
    writeFileSync(
      join(mockBinDir, "gs-auto"),
      `#!/usr/bin/env bash
node -e 'console.log(JSON.stringify(process.argv.slice(1)))' -- "$@" >> ${JSON.stringify(gsAutoLog)}
if [ "$1" = "artifact" ] && [ "$2" = "upload" ]; then
  echo '{"id":"art_swift_1","name":"codeintel-swift.scip.gz","codeintel":{"id":"ci_swift_art_1","slice":"okou-ai/okou","commit_id":"sha256:swiftart123","indexer_name":"scip-swift","document_count":10,"symbol_count":20,"occurrence_count":30}}'
fi
`,
    );
    chmodSync(join(mockBinDir, "gs-auto"), 0o755);

    const baseEnv = {
      ...process.env,
      PATH: `${mockBinDir}:${process.env.PATH}`,
      GITSLICE_BRIDGE_URL: bridgeServer.baseUrl,
      GITSLICE_FOLDER: "/okou-ai/okou/ios",
      INPUT_SLICE: "okou-ai/okou",
      INPUT_PATH_PREFIX: "ios",
      INPUT_BUILD_TOOL: "xcodebuild",
      INPUT_SCHEME: "Okou",
      INPUT_DESTINATION: "generic/platform=iOS Simulator",
      INPUT_CONFIGURATION: "release",
      INPUT_SCIP_SWIFT_ARGS: "--no-demangle",
    };

    // 1. Cold full index: verifies exact scip-swift flags and gzipped bridge upload.
    writeFileSync(callLog, "");
    const res = await runBashAsync(swiftScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(res.status, 0, res.stderr + res.stdout);
    const logged = readFileSync(callLog, "utf8");
    assert.match(logged, /--configuration release/);
    assert.match(logged, /--build-tool xcodebuild/);
    assert.match(logged, /--scheme Okou/);
    assert.match(logged, /--destination generic\/platform=iOS Simulator/);
    assert.match(logged, /--cache-dir .*\.scip-swift-cache/);
    assert.match(logged, /--no-demangle/);
    assert.equal(bridgeReqs.length, 2);
    assert.equal(bridgeReqs[0].method, "GET");
    assert.equal(bridgeReqs[0].query.indexer, "scip-swift");
    assert.equal(bridgeReqs[1].method, "POST");
    assert.equal(bridgeReqs[1].query.indexer, "scip-swift");
    assert.equal(bridgeReqs[1].query.indexer_version, "0.3.0");
    assert.equal(bridgeReqs[1].query.path_prefix, "ios");
    assert.equal(gunzipSync(bridgeReqs[1].body).toString("utf8"), "RAW_SWIFT_SCIP_PAYLOAD");

    // 2. Delete-only delta skips scip-swift and sends delete_path query params.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    latestResponse = {
      found: true,
      index: { id: "ci_swift_base", commit_id: "sha256:base1", indexer_name: "scip-swift" },
      diff: {
        base_commit_id: "sha256:base1",
        head_commit_id: "sha256:head2",
        changed_paths: [],
        deleted_paths: ["ios/Okou/Legacy/OldView.swift"],
        api_changed_paths: [],
        api_unchanged_paths: [],
      },
    };
    const delRes = await runBashAsync(swiftScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(delRes.status, 0, delRes.stderr + delRes.stdout);
    assert.match(delRes.stdout, /mode=delete_only/);
    assert.equal(readFileSync(callLog, "utf8").trim(), "");
    assert.equal(bridgeReqs.length, 2);
    assert.equal(bridgeReqs[1].query.base_index_id, "ci_swift_base");
    assert.deepEqual(bridgeReqs[1].deletePaths, ["Okou/Legacy/OldView.swift"]);

    // 3. HTTP 412 on delete_only falls back to full scip-swift rebuild.
    bridgeReqs.length = 0;
    writeFileSync(callLog, "");
    postStatusOverride = 412;
    const fbRes = await runBashAsync(swiftScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(fbRes.status, 0, fbRes.stderr + fbRes.stdout);
    assert.equal(bridgeReqs.length, 3);
    assert.match(readFileSync(callLog, "utf8"), /ARGS=index \./);
    assert.equal(bridgeReqs[2].query.base_index_id, undefined);

    // 4. Fallback to gs-auto artifact upload codeintel-swift.scip.gz when POST /codeintel returns 404.
    bridgeReqs.length = 0;
    writeFileSync(gsAutoLog, "");
    latestResponse = { index: null };
    postStatusOverride = 404;
    const artRes = await runBashAsync(swiftScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(artRes.status, 0, artRes.stderr + artRes.stdout);
    const artCalls = readGsAutoCalls(gsAutoLog);
    assert.ok(artCalls.some((c) => c[0] === "artifact" && c[1] === "upload" && c[2] === "codeintel-swift.scip.gz"));
    assert.ok(artCalls.some((c) => c[0] === "set-output" && c[1] === "index_id" && c[2] === "ci_swift_art_1"));
  } finally {
    await bridgeServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip-swift.sh downloads and caches macOS tarball, guards Linux host clearly, and validates inputs", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-swift-dl-"));
  const downloadReqs = [];

  // Build a real .tar.gz containing a mock scip-swift executable.
  const stageDir = join(dir, "stage");
  mkdirSync(stageDir);
  const stagedBin = join(stageDir, "scip-swift");
  writeFileSync(
    stagedBin,
    `#!/usr/bin/env bash
set -euo pipefail
if [ "\${1:-}" = "--version" ]; then
  echo "scip-swift 0.3.0 (swift 6.2.4)"
  exit 0
fi
out=""
args=("$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[$i]}" = "--output" ]; then
    out="\${args[$((i+1))]}"
  fi
done
printf 'DOWNLOADED_SCIP_SWIFT' > "$out"
`,
  );
  chmodSync(stagedBin, 0o755);
  const tarPath = join(dir, "scip-swift-0.3.0.tar.gz");
  const tarBuild = spawnSync("tar", ["-czf", tarPath, "-C", stageDir, "scip-swift"], { encoding: "utf8" });
  assert.equal(tarBuild.status, 0, tarBuild.stderr);
  const tarBuf = readFileSync(tarPath);

  const releaseServer = await startMockHttpServer((req, res) => {
    downloadReqs.push(req.url);
    res.writeHead(200, { "Content-Type": "application/gzip" });
    res.end(tarBuf);
  });

  try {
    const cacheDir = join(dir, ".scip-swift-tool-cache");
    const baseEnv = {
      ...process.env,
      PATH: "/usr/bin:/bin",
      CODEINTEL_DRY_RUN: "1",
      CODEINTEL_UNAME_S: "Darwin",
      CODEINTEL_SCIP_SWIFT_RELEASES_BASE: releaseServer.baseUrl,
      CODEINTEL_SCIP_SWIFT_CACHE_DIR: cacheDir,
      INPUT_INDEXER_VERSION: "0.3.0",
    };
    delete baseEnv.GITSLICE_BRIDGE_URL;
    delete baseEnv.GS_CODEINTEL_TOKEN;
    delete baseEnv.GS_TOKEN;

    // 1. Cold run on Darwin: downloads tarball, extracts & caches binary.
    const coldRes = await runBashAsync(swiftScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(coldRes.status, 0, coldRes.stderr + coldRes.stdout);
    assert.equal(downloadReqs.length, 1);
    assert.equal(downloadReqs[0], "/download/v0.3.0/scip-swift-0.3.0.tar.gz");
    assert.equal(readFileSync(join(cacheDir, ".version"), "utf8").trim(), "0.3.0");

    // 2. Warm run on Darwin: reuses cached scip-swift with zero downloads.
    const warmRes = await runBashAsync(swiftScriptPath, { cwd: dir, env: baseEnv });
    assert.equal(warmRes.status, 0, warmRes.stderr + warmRes.stdout);
    assert.equal(downloadReqs.length, 1, "expected zero downloads on warm cache hit");
    assert.match(warmRes.stdout, /reusing cached scip-swift@0\.3\.0/);

    // 3. Linux host without preinstalled scip-swift fails with actionable macOS runner message.
    const linuxRes = await runBashAsync(swiftScriptPath, {
      cwd: dir,
      env: { ...baseEnv, CODEINTEL_UNAME_S: "Linux" },
    });
    assert.notEqual(linuxRes.status, 0);
    assert.match(linuxRes.stderr, /scip-swift requires macOS/);
    assert.match(linuxRes.stderr, /gs runner start --allow-host-exec --label macos/);

    // 4. Input validation checks.
    const badTool = await runBashAsync(swiftScriptPath, {
      cwd: dir,
      env: { ...baseEnv, INPUT_BUILD_TOOL: "bazel" },
    });
    assert.notEqual(badTool.status, 0);
    assert.match(badTool.stderr, /invalid build_tool/);

    const badCfg = await runBashAsync(swiftScriptPath, {
      cwd: dir,
      env: { ...baseEnv, INPUT_CONFIGURATION: "profile" },
    });
    assert.notEqual(badCfg.status, 0);
    assert.match(badCfg.stderr, /invalid configuration/);

    const badCache = await runBashAsync(swiftScriptPath, {
      cwd: dir,
      env: { ...baseEnv, INPUT_CACHE_DIR: "../escape" },
    });
    assert.notEqual(badCache.status, 0);
    assert.match(badCache.stderr, /cache_dir must be a relative path and must not contain/);

    const absTarget = join(tmpdir(), `gs-swift-abs-cache-${Date.now()}`);
    const absCache = await runBashAsync(swiftScriptPath, {
      cwd: dir,
      env: { ...baseEnv, INPUT_CACHE_DIR: absTarget, INPUT_FULL_INDEX: "true" },
    });
    assert.notEqual(absCache.status, 0);
    assert.match(absCache.stderr, /cache_dir must be a relative path/);
    assert.equal(existsSync(absTarget), false);

    const badVer = await runBashAsync(swiftScriptPath, {
      cwd: dir,
      env: { ...baseEnv, INPUT_INDEXER_VERSION: "0.3.0;id" },
    });
    assert.notEqual(badVer.status, 0);
    assert.match(badVer.stderr, /invalid indexer_version/);
  } finally {
    await releaseServer.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip.sh rejects NODE_OPTIONS flag injection in node_heap_mb", async () => {
  const scipScriptPath = fileURLToPath(new URL("../scripts/codeintel-scip.sh", import.meta.url));
  const dir = mkdtempSync(join(tmpdir(), "gs-scip-heap-"));
  try {
    const res = await runBashAsync(scipScriptPath, {
      cwd: dir,
      env: {
        ...process.env,
        CODEINTEL_DRY_RUN: "1",
        INPUT_INDEXER: "typescript",
        INPUT_NODE_HEAP_MB: "4096 --require=/tmp/evil.js",
      },
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /invalid node_heap_mb/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("codeintel-scip-jvm.sh confines synthetic git init inside checkout root", async () => {
  const jvmScriptPath = fileURLToPath(new URL("../scripts/codeintel-scip-jvm.sh", import.meta.url));
  const outer = mkdtempSync(join(tmpdir(), "gs-scip-jvm-outer-"));
  const checkout = join(outer, "work");
  mkdirSync(checkout, { recursive: true });
  try {
    writeFileSync(join(checkout, "build.gradle.kts"), 'plugins { id("java") }\n');
    const gitLog = join(outer, "git-root.log");
    const fakeScipJava = join(outer, "fake-scip-java");
    writeFileSync(
      fakeScipJava,
      `#!/usr/bin/env bash
set -euo pipefail
out=""
args=("$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[$i]}" = "--output" ]; then
    out="\${args[$((i+1))]}"
  fi
done
git rev-parse --show-toplevel > ${JSON.stringify(gitLog)} 2>/dev/null || echo "NONE" > ${JSON.stringify(gitLog)}
printf 'fake-jvm-scip' > "$out"
`,
    );
    chmodSync(fakeScipJava, 0o755);

    // Passing path_prefix="work" matches the checkout directory name; synthetic git init
    // must stay confined inside `checkout` and never initialize `.git` in `outer`.
    const res = await runBashAsync(jvmScriptPath, {
      cwd: checkout,
      env: {
        ...process.env,
        CODEINTEL_DRY_RUN: "1",
        INPUT_USE_LOCAL_CACHES: "false",
        INPUT_PATH_PREFIX: "work",
        CODEINTEL_SCIP_JAVA_BIN: fakeScipJava,
      },
    });
    assert.equal(res.status, 0, res.stderr + res.stdout);
    const gitTop = readFileSync(gitLog, "utf8").trim();
    assert.notEqual(gitTop, outer, "synthetic git init must never climb above checkout root");
    assert.equal(existsSync(join(outer, ".git")), false);
  } finally {
    rmSync(outer, { recursive: true, force: true });
  }
});







