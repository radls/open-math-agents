import { snapshotPages, writeSnapshot, type PendingKv } from "@/lib/pending-snapshot";
import { verifyWorkflowToken } from "@/lib/ghoidc";
import { json } from "@/lib/desk";
import { pendingKv, PENDING_KEY } from "@/lib/pendingprs";
import { PRS_KEY, getPrList, openRejections, submissionsOf, submissionMeaning, type PublishedPr } from "@/lib/submissions";
import { getProfile } from "@/lib/db";
import { HANDLE_RE } from "@/lib/params";
import { NextResponse } from "next/server";

const ID_RE = /^[A-Za-z0-9_.'-]{1,200}$/;
const HEAD_RE = /^[0-9a-f]{40}$/;
const STATES = new Set(["checking", "verdict", "rejected", "review"]);

function recoveredReasons(kv: PendingKv): Response {
  async function* chunks() {
    const encoder = new TextEncoder();
    let count = 0;
    for await (const page of snapshotPages<PublishedPr, "prs">(kv, PRS_KEY, "prs")) {
      for (let offset = 0; offset < page.length; offset += 256) {
        let chunk = "";
        for (const p of page.slice(offset, offset + 256)) {
          if (p.st !== "rejected" || !p.reason || !p.reasonHead || !HEAD_RE.test(p.reasonHead)) continue;
          chunk += JSON.stringify({ pr: p.pr, head: p.reasonHead, reason: p.reason }) + "\n";
          count++;
        }
        if (chunk) yield encoder.encode(chunk);
      }
    }
    // A truncated read must never masquerade as a complete handover.
    yield encoder.encode(JSON.stringify({ complete: count }) + "\n");
  }
  const iterator = chunks();
  return new Response(new ReadableStream<Uint8Array>({
    async pull(controller) {
      const part = await iterator.next();
      if (part.done) controller.close();
      else controller.enqueue(part.value);
    },
    async cancel() { await iterator.return(undefined); },
  }), { headers: { "Content-Type": "application/x-ndjson", "Cache-Control": "no-store" } });
}

/** The merger (backlog.yml; trusted, it never runs pull request code) posts open PRs every 15 minutes so the desk stops handing those problems out. Body: { oidc, items: [{ id, pr, since }], prs?, queue? }; `prs` and `queue` give each contributor's submission status.
 * Only a request proved by the workflow's GitHub OIDC token is accepted. */
export async function POST(req: Request) {
  const b = (await req.json().catch(() => null)) as { oidc?: string; recoverReasons?: boolean; items?: unknown[]; prs?: unknown[]; queue?: { running?: unknown; queued?: unknown; perHour?: unknown } } | null;
  if (!b || typeof b.oidc !== "string" || (b.recoverReasons !== true && !Array.isArray(b.items))) return json({ error: "bad_request" }, 400);
  if (!(await verifyWorkflowToken(b.oidc))) return json({ error: "unauthorized" }, 401);
  const kv = pendingKv();
  if (!kv) return json({ error: "kv_unavailable" }, 503);
  if (b.recoverReasons === true) {
    // A new publisher reads this once before replacing its predecessor's list.
    // Never infer a reason's revision from an older snapshot that only recorded the PR number.
    return recoveredReasons(kv);
  }
  if (!Array.isArray(b.items)) return json({ error: "bad_request" }, 400);
  const items = b.items
    .map((x) => x as { id?: unknown; pr?: unknown; since?: unknown })
    .filter((x) => typeof x.id === "string" && ID_RE.test(x.id) && Number.isInteger(x.pr))
    .map((x) => ({ id: x.id as string, pr: x.pr as number, since: typeof x.since === "string" ? x.since.slice(0, 25) : "" }));
  const at = new Date().toISOString();
  // kept two hours: if the merger stops posting, the list fades out instead of blocking problems forever
  await writeSnapshot(kv, PENDING_KEY, "items", { at }, items);
  let prs = 0;
  if (Array.isArray(b.prs)) {
    const list: PublishedPr[] = b.prs
      .map((x) => x as { pr?: unknown; id?: unknown; by?: unknown; since?: unknown; st?: unknown; reason?: unknown; reasonHead?: unknown })
      .filter((x) => Number.isInteger(x.pr) && typeof x.id === "string" && ID_RE.test(x.id) && typeof x.by === "string" && HANDLE_RE.test(x.by.replace(/\[bot\]$/, "")))
      .map((x) => ({
        pr: x.pr as number, id: x.id as string, by: x.by as string, since: typeof x.since === "string" ? x.since.slice(0, 25) : "",
        ...(typeof x.st === "string" && STATES.has(x.st) ? { st: x.st } : {}),
        ...(x.st === "rejected" && typeof x.reason === "string" && x.reason &&
          typeof x.reasonHead === "string" && HEAD_RE.test(x.reasonHead) ? { reasonHead: x.reasonHead } : {}),
        ...(typeof x.reason === "string" && x.reason ? { reason: x.reason.replace(/\s+/g, " ").slice(0, 300) } : {}),
      }));
    const n = (v: unknown) => (Number.isInteger(v) && (v as number) >= 0 ? (v as number) : null);
    const queue = { running: n(b.queue?.running) ?? 0, queued: n(b.queue?.queued), perHour: n(b.queue?.perHour) };
    await writeSnapshot(kv, PRS_KEY, "prs", { at, queue }, list);
    prs = list.length;
  }
  return json({ ok: true, items: items.length, prs });
}

export async function GET(req: Request) {
  const params = new URL(req.url).searchParams;
  const handle = params.get("handle") ?? "";
  if (!HANDLE_RE.test(handle)) return json({ error: "bad_request", hint: "GET /api/pending?handle=<your GitHub handle>" }, 400);
  const openRejectionsUrl = `/api/pending?handle=${handle}&view=open-rejections`;
  if (params.get("view") === "open-rejections") {
    const cursor = params.get("before");
    if (cursor !== null && (!/^[1-9][0-9]*$/.test(cursor) || !Number.isSafeInteger(Number(cursor)))) {
      return json({ error: "bad_request", hint: "before must be a positive pull request number" }, 400);
    }
    const list = await getPrList();
    if (!list) return json({ error: "submission_list_unavailable" }, 503);
    const { total, items, nextBefore } = openRejections(list, handle, cursor === null ? Infinity : Number(cursor));
    const next = nextBefore === null ? null : `${openRejectionsUrl}&before=${nextBefore}`;
    return NextResponse.json({
      handle, asOf: list.at, total, next,
      submissions: items.map((s) => ({ ...s, meaning: submissionMeaning(s) })),
    }, { headers: { "Cache-Control": "public, s-maxage=60", "Access-Control-Allow-Origin": "*" } });
  }
  const { list, items, now } = await submissionsOf(handle, await getProfile(handle));
  return NextResponse.json(
    {
      handle,
      asOf: list?.at ?? null,
      openRejections: openRejectionsUrl,
      queue: list ? { ...list.queue, note: "Checks start roughly in the order the pull requests were opened; waits are estimates at the pace of the last hour (perHour verdicts)." } : null,
      sentNow: now ? { waitingBefore: now.waiting, expectedMinutes: now.minutes } : null,
      submissions: items.map((s) => ({ ...s, meaning: submissionMeaning(s) })),
    },
    { headers: { "Cache-Control": "public, s-maxage=60", "Access-Control-Allow-Origin": "*" } },
  );
}
