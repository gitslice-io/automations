// First-party reusable automation: //gitslice/automations/vercel-deploy
//
// Triggers a Vercel Deploy Hook using a sealed VERCEL_DEPLOY_HOOK_PATH
// containing the path after https://api.vercel.com/v1/integrations/deploy/
// (for example "prj_xxxxxxxxxxxx/YYYYYYYYYY"). Keeping the origin fixed ensures
// Gate unwraps the secret exclusively for api.vercel.com without `reveal:`.

export function buildVercelHookUrl(hookPath, inputs) {
  const cleanPath = String(hookPath ?? "").replace(/^\/+/, "");
  const params = new URLSearchParams();
  if (String(inputs?.build_cache ?? "").trim().toLowerCase() === "disabled") {
    params.set("buildCache", "false");
  }
  const extra = String(inputs?.custom_query ?? "").trim().replace(/^\?+/, "");
  if (extra) {
    for (const [k, v] of new URLSearchParams(extra).entries()) {
      params.set(k, v);
    }
  }
  const qs = params.toString();
  return `https://api.vercel.com/v1/integrations/deploy/${cleanPath}${qs ? `?${qs}` : ""}`;
}

export default {
  async onEvent(event, gs) {
    const inputs = event?.inputs ?? {};
    const hookUrl = buildVercelHookUrl(gs.secret("VERCEL_DEPLOY_HOOK_PATH"), inputs);
    const res = await fetch(hookUrl, {
      method: "POST",
      headers: { Accept: "application/json" },
    });
    const text = await res.text();
    if (!res.ok) {
      throw new Error(`Vercel deploy hook returned HTTP ${res.status}: ${text.slice(0, 300)}`);
    }

    let parsed = {};
    try {
      parsed = text ? JSON.parse(text) : {};
    } catch {
      // Some endpoints may return an empty or non-JSON 2xx body.
    }
    const jobId = String(parsed?.job?.id ?? "");
    const jobState = String(parsed?.job?.state ?? "PENDING");
    console.log(`triggered Vercel deployment${jobId ? ` (job ${jobId}, state=${jobState})` : ""}`);

    await gs.setOutput("job_id", jobId);
    await gs.setOutput("job_state", jobState);

    const projectUrl = String(inputs.project_url ?? "").trim();
    if (projectUrl && projectUrl.startsWith("https://")) {
      await gs.setDetailsUrl(projectUrl);
    }
  },
};
