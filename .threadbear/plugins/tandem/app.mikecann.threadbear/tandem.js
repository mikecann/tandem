// What waits in every project in the thread's folder, from one `tandem waiting`.
// It reads only each project's comments and review log, so a folder of dozens
// (a long interview and the Shorts cut from it) is still quick.
export async function read({ panel, run }) {
  const projects = JSON.parse(await run("waiting")).projects ?? [];
  const all = (key) => projects.reduce((n, p) => n + (p[key]?.length ?? 0), 0);
  const [comments, handback, reviews] = [all("comments"), all("handback"), all("reviewPending")];
  if (panel === "your-turn") return { show: comments > 0, badge: comments };
  const broken = projects.filter((p) => p.error).length;
  const lines = [
    count(reviews, "edit waiting for your review", "edits waiting for your review"),
    count(handback, "place to look at", "places to look at"),
    count(comments, "comment for the agent", "comments for the agent"),
    count(broken, "project Tandem can't read", "projects Tandem can't read"),
  ].filter(Boolean);
  return { badge: reviews, summary: lines.join("\n") || "Nothing waiting", items: projects.flatMap((p) => rows(p, projects.length > 1)) };
}

const count = (n, one, many) => (n ? `${n} ${n === 1 ? one : many}` : "");

function rows(p, several) {
  const { comments = [], handback = [], reviewPending = [] } = p;
  // A heading for each project, only when there's more than one.
  const out = several ? [{ title: p.name, path: p.path, icon: "film" }] : [];
  if (p.error) return [...out, { title: several ? "Can't read it" : `${p.name}: can't read it`, detail: p.error, icon: "exclamationmark.triangle", tone: "failed" }];
  for (const c of comments) out.push({ title: c.text, detail: `Comment at ${clock(c.time)}, for the agent`, icon: "text.bubble", tone: "attention" });
  for (const h of handback) out.push({ title: h.name, detail: `${h.question ? "Question" : "Look here"} at ${clock(h.start)}${h.note ? `: ${h.note}` : ""}`, icon: h.question ? "questionmark.circle" : "eye" });
  for (const r of reviewPending) out.push({ title: r.label, detail: "Waiting for your review", icon: "checkmark.circle" });
  if (!comments.length && !handback.length && !reviewPending.length) out.push({ title: several ? "Nothing waiting" : `${p.name}: nothing waiting`, tone: "done" });
  return out;
}

// 125.4 -> "2:05"
function clock(seconds) {
  const s = Math.max(0, Math.floor(seconds));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
}
