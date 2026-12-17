// First-party reusable automation: //gitslice/automations/linear-sync
//
// Extracts Linear issue identifiers (e.g. ENG-123) from inputs or Gitslice
// changeset/tag metadata and syncs them via Linear's GraphQL API using a
// sealed LINEAR_API_KEY (no `reveal:` required).

const LINEAR_API = "https://api.linear.app/graphql";
const ISSUE_KEY_RE = /\b([A-Za-z][A-Za-z0-9]{1,9})-(\d{1,7})\b/g;

function isTrue(val) {
  return val === true || String(val ?? "").trim().toLowerCase() === "true";
}

function shortCommit(id) {
  const s = String(id ?? "").trim();
  if (!s) return "";
  return s.startsWith("sha256:") ? s.slice("sha256:".length, "sha256:".length + 12) : s.slice(0, 12);
}

export function extractLinearIssueKeys(event, changesetDetails) {
  const inputs = event?.inputs ?? {};
  const teamPrefix = String(inputs.team_prefix ?? "").trim().toUpperCase();

  const sources = [];
  const explicit = String(inputs.issue_keys ?? "").trim();
  if (explicit) {
    sources.push(explicit);
  } else {
    if (event?.changeset?.title) sources.push(event.changeset.title);
    if (changesetDetails?.title) sources.push(changesetDetails.title);
    if (changesetDetails?.description) sources.push(changesetDetails.description);
    if (event?.tag?.message) sources.push(event.tag.message);
    if (event?.tag?.name) sources.push(event.tag.name);
  }

  const seen = new Set();
  const keys = [];
  for (const text of sources) {
    ISSUE_KEY_RE.lastIndex = 0;
    let match;
    while ((match = ISSUE_KEY_RE.exec(String(text))) !== null) {
      const team = match[1].toUpperCase();
      if (teamPrefix && team !== teamPrefix) continue;
      const key = `${team}-${match[2]}`;
      if (!seen.has(key)) {
        seen.add(key);
        keys.push(key);
      }
    }
  }
  return keys;
}

export function buildLinearComment(event) {
  const custom = String(event?.inputs?.comment ?? "").trim();
  if (custom) return custom;

  const kind = String(event?.event ?? "event");
  const actor = event?.sender?.username ? ` by **${event.sender.username}**` : "";
  const slice = event?.slice?.full_name ? ` in \`${event.slice.full_name}\`` : "";
  const sha = shortCommit(event?.commit?.id || event?.changeset?.commit_id || event?.tag?.commit_id);

  if (event?.changeset) {
    const cs = event.changeset;
    const handle = cs.handle || cs.id || "changeset";
    const link = cs.url ? `[${handle}](${cs.url})` : `\`${handle}\``;
    const title = cs.title ? `\n\n> ${cs.title}` : "";
    const commitPart = sha ? ` (\`${sha}\`)` : "";
    return `Gitslice changeset ${link} — **${kind}**${actor}${slice}${commitPart}${title}`;
  }
  if (event?.tag?.name) {
    const msg = event.tag.message ? `\n\n> ${event.tag.message}` : "";
    return `Gitslice tag \`${event.tag.name}\`${sha ? ` (\`${sha}\`)` : ""} created${actor}${slice}${msg}`;
  }
  return `Gitslice **${kind}**${sha ? ` (\`${sha}\`)` : ""}${actor}${slice}`;
}

async function linearGraphQL(authHeader, query, variables) {
  const res = await fetch(LINEAR_API, {
    method: "POST",
    headers: {
      Authorization: authHeader,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ query, variables }),
  });
  const text = await res.text();
  if (!res.ok) {
    throw new Error(`Linear GraphQL returned HTTP ${res.status}: ${text.slice(0, 300)}`);
  }
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch (err) {
    throw new Error(`Linear GraphQL returned invalid JSON: ${err.message}`);
  }
  if (Array.isArray(parsed.errors) && parsed.errors.length > 0) {
    throw new Error(`Linear GraphQL error: ${parsed.errors.map((e) => e.message).join("; ")}`);
  }
  return parsed.data;
}

const QUERY_ISSUE = `
query IssueByIdentifier($id: String!) {
  issue(id: $id) {
    id
    identifier
    url
    state { id name }
    team {
      states {
        nodes { id name }
      }
    }
  }
}`;

const MUTATION_COMMENT = `
mutation CreateComment($issueId: String!, $body: String!) {
  commentCreate(input: { issueId: $issueId, body: $body }) {
    success
  }
}`;

const MUTATION_ATTACHMENT = `
mutation CreateAttachment($issueId: String!, $title: String!, $url: String!, $subtitle: String) {
  attachmentCreate(input: { issueId: $issueId, title: $title, url: $url, subtitle: $subtitle }) {
    success
  }
}`;

const MUTATION_UPDATE_STATE = `
mutation UpdateIssueState($id: String!, $stateId: String!) {
  issueUpdate(id: $id, input: { stateId: $stateId }) {
    success
  }
}`;

export default {
  async onEvent(event, gs) {
    const inputs = event?.inputs ?? {};
    let changesetDetails = null;
    if (!String(inputs.issue_keys ?? "").trim() && event?.changeset && gs?.changeset?.get) {
      try {
        changesetDetails = await gs.changeset.get();
      } catch {
        // Best-effort description fetch; fall back to title from event envelope.
      }
    }

    const keys = extractLinearIssueKeys(event, changesetDetails);
    if (keys.length === 0) {
      if (isTrue(inputs.fail_if_none)) {
        throw new Error("no Linear issue keys found in event or inputs");
      }
      console.log("no Linear issue keys found; nothing to sync");
      await gs.setOutput("issue_keys", "");
      await gs.setOutput("synced_count", "0");
      return;
    }

    const scheme = String(inputs.auth_scheme ?? "raw").trim().toLowerCase();
    const secret = gs.secret("LINEAR_API_KEY");
    const authHeader = scheme === "bearer" ? `Bearer ${secret}` : secret;

    const shouldComment = isTrue(inputs.post_comment ?? "true");
    const shouldAttach = isTrue(inputs.attach_link ?? "true");
    const targetState = String(inputs.target_state ?? "").trim();
    const commentBody = buildLinearComment(event);

    const linkUrl = String(event?.changeset?.url || event?.slice?.url || "").trim();
    const linkTitle = event?.changeset
      ? `Gitslice ${event.changeset.handle || event.changeset.id}${event.changeset.title ? `: ${event.changeset.title}` : ""}`
      : `Gitslice ${event?.slice?.full_name || event?.event || "update"}`;
    const linkSubtitle = event?.event ? `Event: ${event.event}` : undefined;

    const syncedKeys = [];
    const syncedUrls = [];

    for (const key of keys) {
      let data;
      try {
        data = await linearGraphQL(authHeader, QUERY_ISSUE, { id: key });
      } catch (err) {
        console.warn(`skipping ${key}: ${err.message}`);
        continue;
      }
      const issue = data?.issue;
      if (!issue?.id) {
        console.warn(`Linear issue ${key} not found`);
        continue;
      }

      if (shouldAttach && linkUrl && linkUrl.startsWith("https://")) {
        await linearGraphQL(authHeader, MUTATION_ATTACHMENT, {
          issueId: issue.id,
          title: linkTitle.slice(0, 200),
          url: linkUrl,
          subtitle: linkSubtitle,
        });
      }

      if (shouldComment) {
        await linearGraphQL(authHeader, MUTATION_COMMENT, {
          issueId: issue.id,
          body: commentBody,
        });
      }

      if (targetState) {
        const states = issue.team?.states?.nodes ?? [];
        const match = states.find((s) => String(s.name).toLowerCase() === targetState.toLowerCase());
        if (!match) {
          throw new Error(`workflow state ${JSON.stringify(targetState)} not found on team for ${issue.identifier}`);
        }
        if (issue.state?.id !== match.id) {
          await linearGraphQL(authHeader, MUTATION_UPDATE_STATE, {
            id: issue.id,
            stateId: match.id,
          });
          console.log(`transitioned ${issue.identifier} -> ${match.name}`);
        }
      }

      syncedKeys.push(issue.identifier || key);
      if (issue.url) syncedUrls.push(issue.url);
      console.log(`synced Linear issue ${issue.identifier || key}`);
    }

    if (syncedKeys.length === 0 && isTrue(inputs.fail_if_none)) {
      throw new Error(`none of the matched Linear issue keys (${keys.join(", ")}) could be resolved`);
    }

    if (syncedUrls[0] && syncedUrls[0].startsWith("https://")) {
      await gs.setDetailsUrl(syncedUrls[0]);
    }
    await gs.setOutput("issue_keys", syncedKeys.join(","));
    await gs.setOutput("issue_urls", syncedUrls.join(","));
    await gs.setOutput("synced_count", String(syncedKeys.length));
  },
};
