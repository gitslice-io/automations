// First-party reusable automation: //gitslice/automations/slack-notify
//
// Sends a structured Slack Incoming Webhook message using a sealed secret
// SLACK_WEBHOOK_PATH containing the path after https://hooks.slack.com/services/
// (for example "T00000000/B00000000/XXXXXXXXXXXXXXXXXXXXXXXX"). Keeping the
// origin fixed in code ensures Gitslice's Gate unwraps the secret exclusively
// for hooks.slack.com without requiring `reveal:`.

const STATUS_META = {
  info: { color: "#2563eb", emoji: ":information_source:", label: "Info" },
  success: { color: "#16a34a", emoji: ":white_check_mark:", label: "Success" },
  warning: { color: "#d97706", emoji: ":warning:", label: "Warning" },
  failure: { color: "#dc2626", emoji: ":x:", label: "Failure" },
};

function isTrue(val) {
  return val === true || String(val ?? "").trim().toLowerCase() === "true";
}

function shortCommit(id) {
  const s = String(id ?? "").trim();
  if (!s) return "";
  return s.startsWith("sha256:") ? s.slice("sha256:".length, "sha256:".length + 12) : s.slice(0, 12);
}

function escapeSlackText(s) {
  return String(s ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");
}

function defaultSummary(event) {
  const kind = String(event?.event ?? "event");
  const actor = event?.sender?.username ? ` by *${escapeSlackText(event.sender.username)}*` : "";
  const slice = event?.slice?.full_name ? ` in \`${escapeSlackText(event.slice.full_name)}\`` : "";

  if (event?.changeset) {
    const cs = event.changeset;
    const handle = cs.handle || cs.id || "changeset";
    const title = cs.title ? `: ${escapeSlackText(cs.title)}` : "";
    return `Changeset \`${escapeSlackText(handle)}\` (${escapeSlackText(kind)})${actor}${slice}${title}`;
  }
  if (event?.tag?.name) {
    const sha = shortCommit(event.tag.commit_id);
    const msg = event.tag.message ? ` — ${escapeSlackText(event.tag.message)}` : "";
    return `Tag \`${escapeSlackText(event.tag.name)}\`${sha ? ` (\`${sha}\`)` : ""}${actor}${slice}${msg}`;
  }
  if (event?.check_run?.name) {
    const cr = event.check_run;
    const summary = cr.summary ? ` — ${escapeSlackText(cr.summary)}` : "";
    return `Check \`${escapeSlackText(cr.name)}\` *${escapeSlackText(cr.status || kind)}*${slice}${summary}`;
  }
  if (event?.commit?.id) {
    const sha = shortCommit(event.commit.id);
    const count = Array.isArray(event.commit.changed_paths) ? event.commit.changed_paths.length : 0;
    const filesNote = count > 0 ? ` (${count} path${count === 1 ? "" : "s"})` : "";
    return `Push \`${sha}\`${actor}${slice}${filesNote}`;
  }
  return `Gitslice event \`${escapeSlackText(kind)}\`${actor}${slice}`;
}

export function buildSlackPayload(event) {
  const inputs = event?.inputs ?? {};
  const statusKey = Object.prototype.hasOwnProperty.call(STATUS_META, inputs.status) ? inputs.status : "info";
  const meta = STATUS_META[statusKey];

  const customMsg = String(inputs.message ?? "").trim();
  const mention = String(inputs.mention ?? "").trim();
  const bodyText = customMsg ? escapeSlackText(customMsg) : defaultSummary(event);
  const fullText = mention ? `${mention} ${bodyText}` : bodyText;

  const title = String(inputs.title ?? "").trim();
  const linkUrl =
    String(inputs.link_url ?? "").trim() ||
    String(event?.changeset?.url ?? "").trim() ||
    String(event?.slice?.url ?? "").trim();
  const linkLabel = String(inputs.link_label ?? "").trim() || "Open in Gitslice";

  const blocks = [];
  if (title) {
    blocks.push({
      type: "section",
      text: { type: "mrkdwn", text: `${meta.emoji} *${escapeSlackText(title)}*` },
    });
  }
  blocks.push({
    type: "section",
    text: { type: "mrkdwn", text: title ? fullText : `${meta.emoji} ${fullText}` },
  });

  const fields = [];
  if (event?.event) fields.push({ type: "mrkdwn", text: `*Event:*\n\`${escapeSlackText(event.event)}\`` });
  if (event?.slice?.full_name) {
    fields.push({ type: "mrkdwn", text: `*Slice:*\n\`${escapeSlackText(event.slice.full_name)}\`` });
  }
  if (event?.sender?.username) {
    fields.push({ type: "mrkdwn", text: `*Actor:*\n${escapeSlackText(event.sender.username)}` });
  }
  const sha = shortCommit(event?.commit?.id || event?.changeset?.commit_id || event?.tag?.commit_id);
  if (sha) {
    fields.push({ type: "mrkdwn", text: `*Commit:*\n\`${sha}\`` });
  }
  if (fields.length > 0) {
    blocks.push({ type: "section", fields });
  }

  if (isTrue(inputs.include_files)) {
    const changed = Array.isArray(event?.commit?.changed_paths) ? event.commit.changed_paths : [];
    if (changed.length > 0) {
      const shown = changed.slice(0, 10).map((p) => `• \`${escapeSlackText(p)}\``);
      if (changed.length > 10) {
        shown.push(`_…and ${changed.length - 10} more_`);
      }
      blocks.push({
        type: "context",
        elements: [{ type: "mrkdwn", text: shown.join("\n") }],
      });
    }
  }

  if (linkUrl && linkUrl.startsWith("https://")) {
    blocks.push({
      type: "actions",
      elements: [
        {
          type: "button",
          text: { type: "plain_text", text: linkLabel.slice(0, 75), emoji: true },
          url: linkUrl,
        },
      ],
    });
  }

  return {
    text: title ? `${title}: ${bodyText}` : bodyText,
    attachments: [{ color: meta.color, blocks }],
  };
}

export default {
  async onEvent(event, gs) {
    const payload = buildSlackPayload(event);
    const webhookPath = gs.secret("SLACK_WEBHOOK_PATH");
    const res = await fetch(`https://hooks.slack.com/services/${webhookPath}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
    if (!res.ok) {
      const detail = (await res.text()).slice(0, 300);
      throw new Error(`Slack webhook returned HTTP ${res.status}: ${detail}`);
    }
    console.log(`delivered Slack notification (${event?.inputs?.status || "info"})`);
    await gs.setOutput("delivered", "true");
  },
};
