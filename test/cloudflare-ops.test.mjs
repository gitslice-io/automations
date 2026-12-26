import test from "node:test";
import assert from "node:assert/strict";

import cloudflareOps, {
  buildPurgeCacheBody,
  parseProtectedWorkers,
  validateCloudflareOpsInputs,
} from "../workers/cloudflare-ops.js";

const ACCT = "0123456789abcdef0123456789abcdef";
const ZONE = "fedcba9876543210fedcba9876543210";
const VER_ID = "11111111-2222-3333-4444-555555555555";

function makeMockGs() {
  const outputs = {};
  return {
    secret(name) {
      return `gs-secret:v1:${name}`;
    },
    async setOutput(k, v) {
      outputs[k] = String(v);
    },
    _outputs: outputs,
  };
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

test("cloudflare-ops selftest lists Workers using sealed CLOUDFLARE_API_TOKEN", async () => {
  const calls = [];
  const gs = makeMockGs();
  await withMockFetch(
    async (url, init) => {
      calls.push({ url, method: init?.method, auth: init?.headers?.Authorization });
      return new Response(
        JSON.stringify({ success: true, result: [{ id: "gitslice-web" }, { id: "gitslice-edge-cache" }] }),
        { status: 200 },
      );
    },
    () =>
      cloudflareOps.onEvent(
        { event: "manual", inputs: { operation: "selftest", account_id: ACCT } },
        gs,
      ),
  );

  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, `https://api.cloudflare.com/client/v4/accounts/${ACCT}/workers/scripts`);
  assert.equal(calls[0].auth, "Bearer gs-secret:v1:CLOUDFLARE_API_TOKEN");
  assert.equal(gs._outputs.worker_count, "2");
  assert.equal(gs._outputs.workers, "gitslice-edge-cache,gitslice-web");
});

test("cloudflare-ops list-versions and rollback-worker verify version and deploy 100%", async () => {
  const calls = [];
  const gsList = makeMockGs();
  await withMockFetch(
    async (url, init) => {
      calls.push({ url, method: init?.method, body: init?.body ? JSON.parse(init.body) : null });
      if (url.includes("/versions?per_page=10")) {
        return new Response(
          JSON.stringify({
            success: true,
            result: {
              items: [
                { id: VER_ID, metadata: { created_on: "2026-12-25T00:00:00Z" } },
                { id: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", metadata: { created_on: "2026-12-24T00:00:00Z" } },
              ],
            },
          }),
          { status: 200 },
        );
      }
      if (url.endsWith(`/versions/${VER_ID}`)) {
        return new Response(JSON.stringify({ success: true, result: { id: VER_ID } }), { status: 200 });
      }
      if (url.endsWith("/deployments")) {
        return new Response(JSON.stringify({ success: true, result: { id: "dep_999" } }), { status: 200 });
      }
      return new Response("not found", { status: 404 });
    },
    async () => {
      await cloudflareOps.onEvent(
        { event: "manual", inputs: { operation: "list-versions", account_id: ACCT, worker_name: "my-worker" } },
        gsList,
      );
      const gsDry = makeMockGs();
      await cloudflareOps.onEvent(
        {
          event: "manual",
          inputs: {
            operation: "rollback-worker",
            account_id: ACCT,
            worker_name: "my-worker",
            version_id: VER_ID,
            dry_run: "true",
          },
        },
        gsDry,
      );
      assert.equal(gsDry._outputs.rolled_back, "false");

      const gsReal = makeMockGs();
      await cloudflareOps.onEvent(
        {
          event: "manual",
          inputs: {
            operation: "rollback-worker",
            account_id: ACCT,
            worker_name: "my-worker",
            version_id: VER_ID,
            rollback_message: "emergency rollback",
          },
        },
        gsReal,
      );
      assert.equal(gsReal._outputs.rolled_back, "true");
      assert.equal(gsReal._outputs.deployment_id, "dep_999");
    },
  );

  assert.equal(gsList._outputs.version_count, "2");
  assert.equal(gsList._outputs.latest_version_id, VER_ID);
  const deployCall = calls.find((c) => c.method === "POST");
  assert.deepEqual(deployCall.body, {
    strategy: "percentage",
    versions: [{ version_id: VER_ID, percentage: 100 }],
    annotations: { "workers/message": "emergency rollback" },
  });
});

test("cloudflare-ops delete-worker enforces protected_workers, supports dry_run, and deletes worker + queue + subscriptions", async () => {
  assert.ok(parseProtectedWorkers("gitslice-web, gitslice-edge-cache").has("gitslice-web"));

  // Protected worker is rejected before any HTTP call.
  const gsProtected = makeMockGs();
  await assert.rejects(
    () =>
      cloudflareOps.onEvent(
        {
          event: "manual",
          inputs: {
            operation: "delete-worker",
            account_id: ACCT,
            worker_name: "gitslice-edge-cache",
            protected_workers: "gitslice-web,gitslice-edge-cache",
          },
        },
        gsProtected,
      ),
    /refusing to delete protected Worker/,
  );

  // Full deletion flow: dry_run first, then real delete of subscription + worker + queue + 404 verification.
  let workerPresent = true;
  const deletedUrls = [];
  const mockHandler = async (url, init) => {
    const method = init?.method ?? "GET";
    if (method === "GET" && url.endsWith("/workers/scripts/old-demo")) {
      return new Response(workerPresent ? "export default {}" : "not found", { status: workerPresent ? 200 : 404 });
    }
    if (method === "GET" && url.endsWith("/workers/domains")) {
      return new Response(
        JSON.stringify({ success: true, result: [{ id: "dom1", service: "old-demo", hostname: "old.example.com" }] }),
        { status: 200 },
      );
    }
    if (method === "GET" && url.endsWith("/queues")) {
      return new Response(
        JSON.stringify({ success: true, result: [{ queue_id: "q_123", queue_name: "old-demo" }] }),
        { status: 200 },
      );
    }
    if (method === "GET" && url.endsWith("/event_subscriptions/subscriptions")) {
      return new Response(
        JSON.stringify({ success: true, result: [{ id: "sub_456", destination: { queue_id: "q_123" } }] }),
        { status: 200 },
      );
    }
    if (method === "DELETE") {
      deletedUrls.push(url);
      if (url.includes("/workers/scripts/old-demo")) workerPresent = false;
      return new Response(JSON.stringify({ success: true, result: {} }), { status: 200 });
    }
    return new Response("unexpected", { status: 500 });
  };

  await withMockFetch(mockHandler, async () => {
    const gsDry = makeMockGs();
    await cloudflareOps.onEvent(
      {
        event: "manual",
        inputs: {
          operation: "delete-worker",
          account_id: ACCT,
          worker_name: "old-demo",
          queue_name: "old-demo",
          dry_run: "true",
        },
      },
      gsDry,
    );
    assert.equal(gsDry._outputs.worker_exists, "true");
    assert.equal(gsDry._outputs.queue_exists, "true");
    assert.equal(gsDry._outputs.deleted, "false");
    assert.equal(deletedUrls.length, 0);

    const gsReal = makeMockGs();
    await cloudflareOps.onEvent(
      {
        event: "manual",
        inputs: {
          operation: "delete-worker",
          account_id: ACCT,
          worker_name: "old-demo",
          queue_name: "old-demo",
        },
      },
      gsReal,
    );
    assert.equal(gsReal._outputs.deleted, "true");
    assert.equal(gsReal._outputs.queue_deleted, "true");
  });

  assert.deepEqual(deletedUrls, [
    `https://api.cloudflare.com/client/v4/accounts/${ACCT}/event_subscriptions/subscriptions/sub_456`,
    `https://api.cloudflare.com/client/v4/accounts/${ACCT}/workers/scripts/old-demo?force=true`,
    `https://api.cloudflare.com/client/v4/accounts/${ACCT}/queues/q_123`,
  ]);
});

test("cloudflare-ops purge-cache validates filters and sends purge request", async () => {
  assert.deepEqual(buildPurgeCacheBody({ purge_everything: "true" }), { purge_everything: true });
  assert.deepEqual(
    buildPurgeCacheBody({
      purge_urls: "https://gitslice.io/install.sh, https://gitslice.io/SKILL.md",
      purge_prefixes: "gitslice.io/releases/",
    }),
    {
      files: ["https://gitslice.io/install.sh", "https://gitslice.io/SKILL.md"],
      prefixes: ["gitslice.io/releases/"],
    },
  );
  assert.throws(() => buildPurgeCacheBody({}), /requires purge_everything/);
  assert.throws(
    () => buildPurgeCacheBody({ purge_everything: "true", purge_urls: "https://gitslice.io/" }),
    /cannot be combined/,
  );
  assert.throws(
    () => validateCloudflareOpsInputs({ operation: "purge-cache", zone_id: "bad" }),
    /32-character hex/,
  );

  const calls = [];
  const gs = makeMockGs();
  await withMockFetch(
    async (url, init) => {
      calls.push({ url, method: init?.method, body: JSON.parse(init.body) });
      return new Response(JSON.stringify({ success: true, result: { id: "purge_777" } }), { status: 200 });
    },
    () =>
      cloudflareOps.onEvent(
        {
          event: "manual",
          inputs: {
            operation: "purge-cache",
            zone_id: ZONE,
            purge_tags: "releases,docs",
          },
        },
        gs,
      ),
  );

  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, `https://api.cloudflare.com/client/v4/zones/${ZONE}/purge_cache`);
  assert.deepEqual(calls[0].body, { tags: ["releases", "docs"] });
  assert.equal(gs._outputs.purged, "true");
  assert.equal(gs._outputs.purge_id, "purge_777");
});
