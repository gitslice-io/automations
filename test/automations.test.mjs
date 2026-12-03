import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, writeFileSync, chmodSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { spawnSync } from "node:child_process";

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
