// First-party reusable automation: //gitslice/automations/github-dispatch
//
// Triggers GitHub Actions workflow_dispatch or repository_dispatch using a
// sealed GITHUB_TOKEN sent via the Authorization header to api.github.com.

function isTrue(val) {
  return val === true || String(val ?? "").trim().toLowerCase() === "true";
}

function parseJsonObject(raw, label) {
  const trimmed = String(raw ?? "").trim();
  if (!trimmed) return {};
  let parsed;
  try {
    parsed = JSON.parse(trimmed);
  } catch (err) {
    throw new Error(`${label} must be valid JSON: ${err.message}`);
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error(`${label} must be a JSON object`);
  }
  return parsed;
}

export function buildGitHubDispatchRequest(event) {
  const inputs = event?.inputs ?? {};
  const owner = String(inputs.owner ?? "").trim();
  const repo = String(inputs.repo ?? "").trim();
  if (!owner || !repo) {
    throw new Error("inputs owner and repo are required");
  }
  const mode = String(inputs.mode ?? "workflow_dispatch").trim() || "workflow_dispatch";
  const extra = parseJsonObject(inputs.payload_json, "payload_json");

  const contextFields = {};
  if (isTrue(inputs.include_event_context ?? "true")) {
    if (event?.event) contextFields.gitslice_event = String(event.event);
    const commitId = event?.commit?.id || event?.changeset?.commit_id || event?.tag?.commit_id || "";
    if (commitId) contextFields.gitslice_commit = String(commitId);
    if (event?.changeset?.handle || event?.changeset?.id) {
      contextFields.gitslice_changeset = String(event.changeset.handle || event.changeset.id);
    }
    if (event?.tag?.name) contextFields.gitslice_tag = String(event.tag.name);
    if (event?.sender?.username) contextFields.gitslice_sender = String(event.sender.username);
    if (event?.slice?.full_name) contextFields.gitslice_slice = String(event.slice.full_name);
  }

  if (mode === "workflow_dispatch") {
    const workflow = String(inputs.workflow ?? "").trim();
    if (!workflow) {
      throw new Error("input workflow is required when mode=workflow_dispatch");
    }
    const ref = String(inputs.ref ?? "main").trim() || "main";
    // GitHub workflow_dispatch requires all input values to be strings.
    const mergedInputs = {};
    for (const [k, v] of Object.entries({ ...contextFields, ...extra })) {
      if (v !== undefined && v !== null) {
        mergedInputs[k] = typeof v === "string" ? v : JSON.stringify(v);
      }
    }
    const encOwner = encodeURIComponent(owner);
    const encRepo = encodeURIComponent(repo);
    const encWorkflow = encodeURIComponent(workflow);
    return {
      mode,
      url: `https://api.github.com/repos/${encOwner}/${encRepo}/actions/workflows/${encWorkflow}/dispatches`,
      detailsUrl: `https://github.com/${encOwner}/${encRepo}/actions/workflows/${encWorkflow}`,
      body: { ref, inputs: mergedInputs },
    };
  }

  if (mode === "repository_dispatch") {
    const eventType = String(inputs.event_type ?? "").trim();
    if (!eventType) {
      throw new Error("input event_type is required when mode=repository_dispatch");
    }
    const encOwner = encodeURIComponent(owner);
    const encRepo = encodeURIComponent(repo);
    return {
      mode,
      url: `https://api.github.com/repos/${encOwner}/${encRepo}/dispatches`,
      detailsUrl: `https://github.com/${encOwner}/${encRepo}/actions`,
      body: {
        event_type: eventType,
        client_payload: { ...contextFields, ...extra },
      },
    };
  }

  throw new Error(`unsupported mode ${JSON.stringify(mode)} (expected workflow_dispatch or repository_dispatch)`);
}

export default {
  async onEvent(event, gs) {
    const req = buildGitHubDispatchRequest(event);
    const res = await fetch(req.url, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${gs.secret("GITHUB_TOKEN")}`,
        Accept: "application/vnd.github+json",
        "Content-Type": "application/json",
        "User-Agent": "gitslice-automations/1.0",
        "X-GitHub-Api-Version": "2022-11-28",
      },
      body: JSON.stringify(req.body),
    });
    if (!res.ok) {
      const detail = (await res.text()).slice(0, 400);
      throw new Error(`GitHub ${req.mode} returned HTTP ${res.status}: ${detail}`);
    }
    console.log(`dispatched GitHub ${req.mode} -> ${req.detailsUrl}`);
    await gs.setDetailsUrl(req.detailsUrl);
    await gs.setOutput("dispatched_url", req.detailsUrl);
    await gs.setOutput("mode", req.mode);
  },
};
