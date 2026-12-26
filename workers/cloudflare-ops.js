// First-party reusable automation: //gitslice/automations/cloudflare-ops
//
// Runs stateless Cloudflare Day-2 operations over Cloudflare's REST v4 API
// using a sealed CLOUDFLARE_API_TOKEN sent exclusively to api.cloudflare.com
// (no container runtime, no VM runner, no `reveal:` required).

const CF_API_BASE = "https://api.cloudflare.com/client/v4";
const HEX32_RE = /^[0-9a-fA-F]{32}$/;
const WORKER_NAME_RE = /^[a-z0-9][a-z0-9-]{0,62}$/;
const UUID_RE = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;

function isTrue(val) {
  return val === true || String(val ?? "").trim().toLowerCase() === "true";
}

function splitCsv(raw) {
  return String(raw ?? "")
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
}

export function parseProtectedWorkers(raw) {
  return new Set(splitCsv(raw).map((name) => name.toLowerCase()));
}

export function buildPurgeCacheBody(inputs) {
  const purgeEverything = isTrue(inputs?.purge_everything);
  const files = splitCsv(inputs?.purge_urls);
  const prefixes = splitCsv(inputs?.purge_prefixes);
  const tags = splitCsv(inputs?.purge_tags);

  if (purgeEverything) {
    if (files.length > 0 || prefixes.length > 0 || tags.length > 0) {
      throw new Error("purge_everything=true cannot be combined with purge_urls, purge_prefixes, or purge_tags");
    }
    return { purge_everything: true };
  }

  for (const url of files) {
    if (!url.startsWith("https://") && !url.startsWith("http://")) {
      throw new Error(`purge_urls entries must start with https:// or http:// (got: ${url})`);
    }
  }

  const body = {};
  if (files.length > 0) body.files = files;
  if (prefixes.length > 0) body.prefixes = prefixes;
  if (tags.length > 0) body.tags = tags;

  if (Object.keys(body).length === 0) {
    throw new Error("purge-cache requires purge_everything=true or at least one of purge_urls, purge_prefixes, purge_tags");
  }
  return body;
}

export function validateCloudflareOpsInputs(rawInputs) {
  const inputs = rawInputs ?? {};
  const operation = String(inputs.operation ?? "selftest").trim() || "selftest";
  const accountId = String(inputs.account_id ?? "").trim();
  const workerName = String(inputs.worker_name ?? "").trim();
  const versionId = String(inputs.version_id ?? "").trim();
  const rollbackMessage =
    String(inputs.rollback_message ?? "").trim() || "gitslice automation cloudflare-ops rollback";
  const queueName = String(inputs.queue_name ?? "").trim();
  const protectedWorkers = parseProtectedWorkers(inputs.protected_workers);
  const zoneId = String(inputs.zone_id ?? "").trim();
  const dryRun = isTrue(inputs.dry_run);

  const requireAccount = () => {
    if (!HEX32_RE.test(accountId)) {
      throw new Error(`account_id must be a 32-character hex Cloudflare account ID (required for ${operation})`);
    }
  };
  const requireWorker = () => {
    if (!WORKER_NAME_RE.test(workerName)) {
      throw new Error(`worker_name must match ^[a-z0-9][a-z0-9-]{0,62}$ (required for ${operation})`);
    }
  };

  switch (operation) {
    case "selftest":
      requireAccount();
      return { operation, accountId, dryRun };

    case "list-versions":
      requireAccount();
      requireWorker();
      return { operation, accountId, workerName, dryRun };

    case "rollback-worker":
      requireAccount();
      requireWorker();
      if (!UUID_RE.test(versionId)) {
        throw new Error("version_id must be a valid Worker Version UUID (required for rollback-worker)");
      }
      return { operation, accountId, workerName, versionId, rollbackMessage, dryRun };

    case "delete-worker":
      requireAccount();
      requireWorker();
      if (queueName && !WORKER_NAME_RE.test(queueName)) {
        throw new Error(`invalid queue_name: ${queueName}`);
      }
      if (protectedWorkers.has(workerName.toLowerCase())) {
        throw new Error(`refusing to delete protected Worker '${workerName}'`);
      }
      return { operation, accountId, workerName, queueName, protectedWorkers, dryRun };

    case "purge-cache": {
      if (!HEX32_RE.test(zoneId)) {
        throw new Error("zone_id must be a 32-character hex Cloudflare Zone ID (required for purge-cache)");
      }
      const purgeBody = buildPurgeCacheBody(inputs);
      return { operation, zoneId, purgeBody, dryRun };
    }

    default:
      throw new Error(
        `unsupported operation ${JSON.stringify(operation)} (expected selftest, list-versions, rollback-worker, delete-worker, or purge-cache)`,
      );
  }
}

async function cfRequest(token, method, path, body) {
  const headers = {
    Authorization: `Bearer ${token}`,
    Accept: "application/json",
  };
  const init = { method, headers };
  if (body !== undefined) {
    headers["Content-Type"] = "application/json";
    init.body = JSON.stringify(body);
  }
  const res = await fetch(`${CF_API_BASE}/${path.replace(/^\/+/, "")}`, init);
  const text = await res.text();
  let json = null;
  try {
    json = text ? JSON.parse(text) : null;
  } catch {
    // Non-JSON response body (for example a raw worker script or plain error).
  }
  return { status: res.status, ok: res.ok, json, text };
}

function formatCfError(method, path, resp) {
  const errors = Array.isArray(resp.json?.errors)
    ? resp.json.errors.map((e) => `${e.code ?? ""}:${e.message ?? ""}`).join("; ")
    : "";
  const detail = errors || resp.text.slice(0, 300);
  return `Cloudflare ${method} /${path} returned HTTP ${resp.status}${detail ? `: ${detail}` : ""}`;
}

async function runSelftest(token, cfg, gs) {
  const path = `accounts/${cfg.accountId}/workers/scripts`;
  const resp = await cfRequest(token, "GET", path);
  if (!resp.ok) throw new Error(formatCfError("GET", path, resp));
  const scripts = Array.isArray(resp.json?.result) ? resp.json.result : [];
  const names = scripts.map((s) => String(s?.id ?? "")).filter(Boolean).sort();
  console.log(`Cloudflare API token verified: ${names.length} Worker(s) in account (${names.join(", ") || "none"})`);
  await gs.setOutput("worker_count", String(names.length));
  await gs.setOutput("workers", names.join(","));
}

async function runListVersions(token, cfg, gs) {
  const path = `accounts/${cfg.accountId}/workers/scripts/${encodeURIComponent(cfg.workerName)}/versions?per_page=10`;
  const resp = await cfRequest(token, "GET", path);
  if (!resp.ok) throw new Error(formatCfError("GET", path, resp));
  const items = Array.isArray(resp.json?.result?.items) ? resp.json.result.items : [];
  console.log(`Recent versions for '${cfg.workerName}' (${items.length}):`);
  for (const item of items) {
    const id = String(item?.id ?? "");
    const created = String(item?.metadata?.created_on ?? item?.created_on ?? "");
    const msg = String(item?.annotations?.["workers/message"] ?? "");
    console.log(`  ${id}  ${created}${msg ? `  ${msg}` : ""}`);
  }
  const latestId = items.length > 0 ? String(items[0]?.id ?? "") : "";
  await gs.setOutput("worker_name", cfg.workerName);
  await gs.setOutput("version_count", String(items.length));
  await gs.setOutput("latest_version_id", latestId);
}

async function runRollbackWorker(token, cfg, gs) {
  const encWorker = encodeURIComponent(cfg.workerName);
  const encVersion = encodeURIComponent(cfg.versionId);
  const versionPath = `accounts/${cfg.accountId}/workers/scripts/${encWorker}/versions/${encVersion}`;
  const checkResp = await cfRequest(token, "GET", versionPath);
  if (!checkResp.ok) throw new Error(formatCfError("GET", versionPath, checkResp));
  console.log(`verified version ${cfg.versionId} on Worker '${cfg.workerName}'`);

  await gs.setOutput("worker_name", cfg.workerName);
  await gs.setOutput("version_id", cfg.versionId);

  if (cfg.dryRun) {
    console.log(`dry_run=true: skipping deployment of ${cfg.versionId} to '${cfg.workerName}'`);
    await gs.setOutput("rolled_back", "false");
    return;
  }

  const deployPath = `accounts/${cfg.accountId}/workers/scripts/${encWorker}/deployments`;
  const deployResp = await cfRequest(token, "POST", deployPath, {
    strategy: "percentage",
    versions: [{ version_id: cfg.versionId, percentage: 100 }],
    annotations: { "workers/message": cfg.rollbackMessage },
  });
  if (!deployResp.ok) throw new Error(formatCfError("POST", deployPath, deployResp));
  const deploymentId = String(deployResp.json?.result?.id ?? "");
  console.log(`rolled back '${cfg.workerName}' to version ${cfg.versionId} (deployment ${deploymentId || "ok"})`);
  await gs.setOutput("deployment_id", deploymentId);
  await gs.setOutput("rolled_back", "true");
}

async function runDeleteWorker(token, cfg, gs) {
  const encWorker = encodeURIComponent(cfg.workerName);
  const scriptPath = `accounts/${cfg.accountId}/workers/scripts/${encWorker}`;

  console.log(`==> Checking Worker '${cfg.workerName}' (dry_run=${cfg.dryRun})`);
  const checkResp = await cfRequest(token, "GET", scriptPath);
  let workerExists = false;
  if (checkResp.status === 200) {
    workerExists = true;
    console.log(`found Worker script '${cfg.workerName}'`);
  } else if (checkResp.status === 404) {
    console.log(`Worker script '${cfg.workerName}' does not exist (already deleted)`);
  } else {
    throw new Error(formatCfError("GET", scriptPath, checkResp));
  }

  const domResp = await cfRequest(token, "GET", `accounts/${cfg.accountId}/workers/domains`);
  if (domResp.ok && Array.isArray(domResp.json?.result)) {
    const bound = domResp.json.result.filter((d) => d?.service === cfg.workerName);
    if (bound.length > 0) {
      console.log(`custom domains bound to '${cfg.workerName}': ${bound.map((d) => d.hostname).join(", ")}`);
    } else {
      console.log(`no custom domains bound to '${cfg.workerName}'`);
    }
  }

  let queueId = "";
  const subIds = [];
  if (cfg.queueName) {
    console.log(`==> Checking Queue '${cfg.queueName}'`);
    const qResp = await cfRequest(token, "GET", `accounts/${cfg.accountId}/queues`);
    if (qResp.ok && Array.isArray(qResp.json?.result)) {
      const hit = qResp.json.result.find((q) => q?.queue_name === cfg.queueName);
      if (hit?.queue_id) {
        queueId = String(hit.queue_id);
        console.log(`found Queue '${cfg.queueName}' (id=${queueId})`);
      } else {
        console.log(`Queue '${cfg.queueName}' does not exist (already deleted)`);
      }
    } else {
      console.log(`warning: GET queues returned HTTP ${qResp.status} (token may lack Queues permission; continuing)`);
    }

    if (queueId) {
      const subResp = await cfRequest(token, "GET", `accounts/${cfg.accountId}/event_subscriptions/subscriptions`);
      if (subResp.ok && Array.isArray(subResp.json?.result)) {
        for (const sub of subResp.json.result) {
          const dest = sub?.destination ?? {};
          if (dest.queue_id === queueId || dest.id === queueId) {
            if (sub?.id) subIds.push(String(sub.id));
          }
        }
        if (subIds.length > 0) {
          console.log(`event subscriptions targeting Queue '${cfg.queueName}': ${subIds.join(", ")}`);
        }
      }
    }
  }

  await gs.setOutput("worker_name", cfg.workerName);
  await gs.setOutput("worker_exists", String(workerExists));
  await gs.setOutput("queue_exists", String(Boolean(queueId)));

  if (cfg.dryRun) {
    console.log("==> dry_run=true: no resources were modified");
    await gs.setOutput("deleted", "false");
    await gs.setOutput("queue_deleted", "false");
    return;
  }

  for (const sid of subIds) {
    const subPath = `accounts/${cfg.accountId}/event_subscriptions/subscriptions/${encodeURIComponent(sid)}`;
    console.log(`==> Deleting event subscription ${sid}`);
    const delSub = await cfRequest(token, "DELETE", subPath);
    if (!delSub.ok) throw new Error(formatCfError("DELETE", subPath, delSub));
  }

  let deleted = false;
  if (workerExists) {
    const delPath = `${scriptPath}?force=true`;
    console.log(`==> Deleting Worker '${cfg.workerName}' (?force=true)`);
    const delResp = await cfRequest(token, "DELETE", delPath);
    if (!delResp.ok) throw new Error(formatCfError("DELETE", delPath, delResp));
    const verify = await cfRequest(token, "GET", scriptPath);
    if (verify.status !== 404) {
      throw new Error(`expected HTTP 404 after deleting '${cfg.workerName}', got HTTP ${verify.status}`);
    }
    console.log(`deleted Worker '${cfg.workerName}' (verified HTTP 404)`);
    deleted = true;
  }

  let queueDeleted = false;
  if (queueId) {
    const qDelPath = `accounts/${cfg.accountId}/queues/${encodeURIComponent(queueId)}`;
    console.log(`==> Deleting Queue '${cfg.queueName}' (id=${queueId})`);
    const delQ = await cfRequest(token, "DELETE", qDelPath);
    if (!delQ.ok) throw new Error(formatCfError("DELETE", qDelPath, delQ));
    console.log(`deleted Queue '${cfg.queueName}' (id=${queueId})`);
    queueDeleted = true;
  }

  await gs.setOutput("deleted", String(deleted));
  await gs.setOutput("queue_deleted", String(queueDeleted));
}

async function runPurgeCache(token, cfg, gs) {
  const path = `zones/${cfg.zoneId}/purge_cache`;
  if (cfg.dryRun) {
    console.log(`dry_run=true: would POST /${path} with ${JSON.stringify(cfg.purgeBody)}`);
    await gs.setOutput("purged", "false");
    return;
  }
  const resp = await cfRequest(token, "POST", path, cfg.purgeBody);
  if (!resp.ok) throw new Error(formatCfError("POST", path, resp));
  const purgeId = String(resp.json?.result?.id ?? "");
  console.log(`purged Cloudflare cache for zone ${cfg.zoneId}${purgeId ? ` (id=${purgeId})` : ""}`);
  await gs.setOutput("purged", "true");
  await gs.setOutput("purge_id", purgeId);
}

export default {
  async onEvent(event, gs) {
    const cfg = validateCloudflareOpsInputs(event?.inputs);
    const token = gs.secret("CLOUDFLARE_API_TOKEN");

    switch (cfg.operation) {
      case "selftest":
        await runSelftest(token, cfg, gs);
        return;
      case "list-versions":
        await runListVersions(token, cfg, gs);
        return;
      case "rollback-worker":
        await runRollbackWorker(token, cfg, gs);
        return;
      case "delete-worker":
        await runDeleteWorker(token, cfg, gs);
        return;
      case "purge-cache":
        await runPurgeCache(token, cfg, gs);
        return;
    }
  },
};
