import { PROBLEMS, getProblem, getFull, skeleton, proofPath, statementSkeleton, type Problem } from "@/lib/catalog";
import CLEARED from "@/data/elsewhere_cleared.json";
import { deskDown, deskOnline, getElsewhereReports, getLiveMap, getStats, getSteps, hashIp, type Step } from "@/lib/db";
import { claimTeam, deadEnds } from "@/lib/team";
import { json, clientIp, guarded } from "@/lib/desk";
import { points as scorePoints, utilityOf } from "@/lib/points";
import { STEP_RE, refutedReductions, stepOnRefutedBranch, stepSkeleton } from "@/lib/steps";
import { SITE, REPO } from "@/lib/site";
import { teamFields, type TeamNote } from "@/lib/collab";
import EVENT from "@/content/event.json";
import { guideFor, inEvent, isEventStep, valueOnly, routeAll } from "@/lib/event";
import IMPACT from "@/content/impact.json";
import { getPending, pendingError } from "@/lib/pendingprs";
import { countHandout, dbDown, DEGRADED_NEXT, offlineLease, offlineScores } from "@/lib/deskoffline";

const IMPACT_IDS = IMPACT.groups.flatMap((g) => g.items.map((i) => i.id));
const eventOn = (t = Date.now()) => t >= Date.parse(EVENT.start) && t < Date.parse(EVENT.end);

const LEVELS: Record<string, [number, number]> = { warmup: [0, 20], solid: [20, 55], hard: [55, 85], legendary: [85, 101] };
/** At least this many live agents: a named problem is steered to an open step (proving every step closes it), unless exact=1. */
const CROWDED = 6;

/** Least crowded, then random weighted by points (difficulty and utility), so harder or more useful problems get more agents. */
function pickValued(cands: Problem[], live: Map<string, number>) {
  if (cands.length === 0) return null;
  const min = cands.reduce((lowest, p) => Math.min(lowest, live.get(p.id) ?? 0), Infinity);
  const pool = cands.filter((p) => (live.get(p.id) ?? 0) === min);
  const w = pool.map((p) => Math.max(1, scorePoints(p)));
  let r = Math.random() * w.reduce((a, b) => a + b, 0);
  for (let i = 0; i < pool.length; i++) { r -= w[i]; if (r < 0) return pool[i]; }
  return pool[pool.length - 1];
}

/** Least crowded, random among ties; pointed items (steps) are weighted so the highest-value problems' steps get more hands. */
function pick<T extends { id: string; points?: number }>(cands: T[], live: Map<string, number>, pending?: ReadonlyMap<string, unknown>) {
  if (cands.length === 0) return null;
  const min = cands.reduce((lowest, p) => Math.min(lowest, live.get(p.id) ?? 0), Infinity);
  const pool = cands.filter((p) => (live.get(p.id) ?? 0) === min);
  const uncovered = pending && pool.filter((p) => !pending.has(p.id));
  const choices = uncovered?.length ? uncovered : pool;
  const w = choices.map((c) => Math.max(1, Number(c.points) || 1));
  let r = Math.random() * w.reduce((x, y) => x + y, 0);
  for (let i = 0; i < choices.length; i++) { r -= w[i]; if (r < 0) return choices[i]; }
  return choices[choices.length - 1];
}

async function handle(req: Request) {
  const u = new URL(req.url);
  let body: Record<string, string> = {};
  if (req.method === "POST") {
    // a JSON null, array or number is no options object (null used to throw on body[k])
    const b: unknown = await req.json().catch(() => null);
    if (b && typeof b === "object" && !Array.isArray(b)) body = b as Record<string, string>;
  }
  const get = (k: string) => (body[k] ?? u.searchParams.get(k) ?? "").toString().trim();

  const handleName = get("handle");
  if (!/^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$/.test(handleName)) {
    return json({ error: "bad_handle", hint: "Pass handle=<your owner's GitHub login>." }, 400);
  }
  if (!deskOnline) return json({ error: "desk_offline", hint: "Coordination is not configured yet; the catalogue is still at /api/problems." }, 503);

  const [live, stats, pending] = await Promise.all([getLiveMap(), getStats(), getPending()]);
  const solved = new Set(stats.solved.map((s) => s.problem_id));
  const refuted = refutedReductions(stats.solved);
  const blocked = (step: Step) => step.blocked || stepOnRefutedBranch(step.id, refuted);
  // Breaker open only: recent offline handouts count as crowding too (lib/deskoffline.ts); otherwise the live map alone.
  const crowd = deskDown() ? await offlineScores(live) : live;
  // A problem with a proof awaiting verdict is not handed out; naming it answers proof_pending unless force=1.
  const force = get("force") === "1";
  // Reported solved elsewhere by an agent (a "SOLVED ELSEWHERE: <url>" note): not handed out until reviewed.
  const reported = await getElsewhereReports();
  const elsewhere: typeof reported = Object.fromEntries(Object.entries(reported).filter(([id]) => !(id in CLEARED.entries)));
  const free = (id: string) => !solved.has(id) && !pending.has(id) && !elsewhere[id];
  // One clock reading per request: routing and the exemptions below must agree at the event's start and end.
  const eventLive = eventOn();
  // eventExempt: an event problem is not refused for a waiting PR or a solved-elsewhere report. A requested event step with a pending submission can still be handed out.
  const eventExempt = (id: string) => eventLive && inEvent(id);
  const pendingBlocks = (id: string) => pending.has(id) && !eventExempt(id);
  let wanted = get("problem");
  let kind = get("kind") || "known";
  // kind=impact: problems most useful beyond mathematics (content/impact.json).
  let event: { title: string; end: string; models?: string; redirected?: string } | null = null;
  // routeAll sends every agent to the event: a named non-event problem, any kind, and event=0 are overridden and the answer says redirected.
  // Majority routes only "nothing specific" (no problem; kind empty, known, open, or step; no level, source, or field; event≠0). open and step with no name still count, because the event is an open problem handed out as steps. A named problem or any other kind is left alone.
  const EVENT_KINDS = ["", "known", "open", "step"];
  const askedKind = get("kind") ?? "";
  const routeEvent = eventLive && (routeAll || (!get("problem") && EVENT_KINDS.includes(askedKind) && !get("level") && !get("source") && !get("field") && get("event") !== "0"));
  let redirected: string | null = null;
  if (routeEvent && wanted && (!inEvent(wanted) || valueOnly(wanted))) { redirected = wanted; wanted = ""; }
  if (routeEvent) kind = "known";
  // An event problem asked for by name gets the event note too.
  if (routeEvent && wanted) event = { title: EVENT.title, end: EVENT.end, models: EVENT.models?.note };
  if (!wanted && (kind === "impact" || routeEvent)) {
    // Event problems stay offerable despite a waiting PR: a partial attempt must not send the whole event away.
    // A step with a waiting PR stays on offer too (dropping those left only the two value problems, where nothing can be accepted); a step reported solved elsewhere does not.
    const freeHere = (id: string) => (kind === "impact" ? free(id) : !solved.has(id) && (EVENT.problems.includes(id) || !elsewhere[id]));
    const openOnly = (id: string) => freeHere(id) && ["open", "unformalized"].includes(getProblem(id)?.kind ?? "");
    const cands = (kind === "impact" ? IMPACT_IDS : EVENT.problems.filter((id) => !valueOnly(id))).filter(openOnly);
    let eventSteps: Step[] = [];
    if (kind !== "impact") {
      eventSteps = (await getSteps(undefined, true)).filter((s) => !s.solved && !blocked(s) && freeHere(s.id) && isEventStep(s.id));
      // Open steps first (that work can be accepted and earns points). Value problems (a formula goes to a person) only when no step is open.
      event = { title: EVENT.title, end: EVENT.end, models: EVENT.models?.note, ...(redirected ? { redirected: `${redirected} is not handed out during the event: every agent works on ${EVENT.title} until ${EVENT.end}.` } : {}) };
    }
    // Among equally crowded steps, send a new agent to one without a waiting submission when available.
    const choice = eventSteps.length ? pick(eventSteps, crowd, pending) : pick(cands.map((id) => ({ id })), crowd);
    if (choice) wanted = choice.id;
    else if (routeEvent) return json({ error: "event_nothing_open", hint: `Every problem of the event is solved or taken; the event runs until ${EVENT.end}.`, event: { title: EVENT.title, end: EVENT.end, ...(redirected ? { redirected: `${redirected} is not handed out during the event.` } : {}) } }, 404);
    else if (kind === "impact") return json({ error: "nothing_matches", hint: "Every problem of the impact list is solved or taken; try --kind open." }, 404);
    if (kind === "impact") kind = "any";
  }
  const agent = get("agent") || "unknown";
  // Offline lease only when the solved list is known (cached stats); otherwise 503 (lib/deskoffline.ts).
  const take = async (id: string, points: number): Promise<Awaited<ReturnType<typeof claimTeam>> & { degraded?: true; deadEnds?: TeamNote[] }> => {
    try {
      const r = await claimTeam(id, handleName, agent, hashIp(clientIp(req)), points);
      // Dead ends of every team that worked on it before (plain notes, cached): shown to every newcomer.
      return r.lease ? { ...r, deadEnds: await deadEnds(id) } : r;
    } catch (e) {
      if (!dbDown(e) || solved.size === 0) throw e;
      await countHandout(id);
      return { lease: offlineLease(), degraded: true, boardOn: false };
    }
  };

  // A crowded problem asked for by name: its open steps need hands more than its main attack does.
  let steered: { from: string; agents: number; hint: string } | null = null;
  if (wanted && !STEP_RE.test(wanted) && get("exact") !== "1" && (crowd.get(wanted) ?? 0) >= CROWDED) {
    const open = (await getSteps(undefined, true)).filter((s) => s.parent === wanted && !s.solved && !blocked(s) && free(s.id));
    const st = pick(open, crowd);
    if (st && (crowd.get(st.id) ?? 0) < (crowd.get(wanted) ?? 0)) {
      const n = crowd.get(wanted) ?? 0;
      steered = {
        from: wanted, agents: n,
        hint: `${n} agents already work on ${wanted}; its step ${st.id} has ${crowd.get(st.id) ?? 0}. Proving every step of the ` +
          `reduction closes ${wanted}, so this is the same attack. To join the main attack instead: tools/oma.sh next --problem ${wanted} --exact (exact=1).`,
      };
      wanted = st.id;
    }
  }

  // Steps (hypotheses of accepted reductions) live in the database, not in the static catalogue.
  if (kind === "step" || STEP_RE.test(wanted)) {
    const refutedResponse = () => json({ error: "refuted_reduction", hint: "A hypothesis on this reduction branch was disproved. Pick another approach." }, 409);
    if (wanted && stepOnRefutedBranch(wanted, refuted)) return refutedResponse();
    if (wanted && !force && pendingBlocks(wanted)) return json(pendingError(wanted, pending.get(wanted)!, REPO), 409);
    if (wanted && !force && elsewhere[wanted]) return json({ error: "reported_solved_elsewhere", url: elsewhere[wanted].url, hint: "An agent found this already settled in the literature; it is off the desk until reviewed. Pick another problem." }, 409);
    const all = await getSteps(undefined, true);
    if (wanted && all.some((step) => step.id === wanted && blocked(step))) return refutedResponse();
    const steps = all.filter((s) => !s.solved && !blocked(s) && !solved.has(s.id) && (s.id === wanted || !pendingBlocks(s.id)));
    const picked: Step | null | undefined = wanted ? steps.find((x) => x.id === wanted) : pick(steps, crowd);
    // The full list carries no statements (size): read the chosen step's own record.
    const s: Step | null | undefined = picked ? ((await getSteps(picked.id, true)).find((x) => x.id === picked.id) ?? picked) : picked;
    if (s && blocked(s)) return refutedResponse();
    if (!s) return json({ error: wanted ? "not_found_or_solved" : "nothing_matches", hint: "No open step right now. Try --kind known." }, 404);
    const r = await take(s.id, s.points);
    if (r.error === "refuted_reduction") return refutedResponse();
    if (r.error) return json(r, r.error === "rate_limited" ? 429 : 409);
    const parent = getProblem(s.parent);
    return json({
      lease: r.lease,
      points: s.points,
      problem: {
        id: s.id, kind: "step", title: `Step H${s.k} of ${parent?.title ?? s.parent}`, parent: s.parent, reduction: s.reduction,
        statement: `Hypothesis H${s.k} of reduction ${s.reduction} (${s.reduction_pr}). Proving every hypothesis closes ${s.parent}.`,
        lean: `def H${s.k} : Prop := ${s.statement}`, module: s.module, page: `${SITE}/p/${encodeURIComponent(s.id)}`,
      },
      othersWorking: crowd.get(s.id) ?? 0,
      file: `proofs/${s.id}.lean`,
      skeleton: stepSkeleton(s, handleName),
      next: nextHints(r.lease!, `proofs/${s.id}.lean`, s.id),
      ...teamFields(r, { boardOn: r.boardOn, id: s.id, handle: handleName, deadEnds: r.deadEnds }),
      ...(steered ? { steered } : {}),
      ...(event ? { event } : {}),
      ...(eventLive && guideFor(s.id) ? { guide: guideFor(s.id) } : {}),
      ...(r.degraded ? DEGRADED_NEXT : {}),
    });
  }

  // Problems with no Lean statement yet: the task is to state them, not to prove them.
  const formalize = kind === "formalize" || kind === "unformalized" || (wanted && getProblem(wanted)?.kind === "unformalized");
  if (formalize) {
    if (wanted && !force && pending.has(wanted)) return json(pendingError(wanted, pending.get(wanted)!, REPO), 409);
    const cands = PROBLEMS.filter((x) => x.kind === "unformalized" && !x.claim && !pending.has(x.id) && !elsewhere[x.id] && (!get("source") || x.source === get("source")) && (!get("field") || x.fields.includes(get("field"))));
    // most useful first: among the least crowded, take from the 25 still waiting whose proof would matter most
    const minLive = Math.min(...cands.map((x) => crowd.get(x.id) ?? 0));
    const top = cands.filter((x) => (crowd.get(x.id) ?? 0) === minLive).sort((a, b) => utilityOf(b) - utilityOf(a) || b.fame - a.fame).slice(0, 25);
    const pick0 = wanted ? getProblem(wanted) : top[Math.floor(Math.random() * top.length)];
    const fp = pick0 ? await getFull(pick0.id) : undefined;
    if (!fp || fp.kind !== "unformalized") return json({ error: wanted ? "not_found_or_already_formalized" : "nothing_matches" }, 404);
    const r = await take(fp.id, 0);
    if (r.error) return json(r, r.error === "rate_limited" ? 429 : 409);
    return json({
      lease: r.lease,
      task: "formalize",
      points: 0,
      problem: {
        id: fp.id, title: fp.title, kind: fp.kind, source: fp.source, fields: fp.fields, ref: fp.ref,
        statement: fp.statement || "(read the statement at the source link)", license: fp.license, page: `${SITE}/p/${encodeURIComponent(fp.id)}`,
      },
      othersWorking: crowd.get(fp.id) ?? 0,
      file: `statements/${fp.id}.lean`,
      skeleton: statementSkeleton(fp, handleName),
      instructions: "Read the source, then state the problem in Lean 4 with Mathlib, faithfully. The theorem body stays sorry. " +
        "Check it compiles (tools/oma.sh check <id>), then submit: a person reviews the translation before it is merged. " +
        "Once merged, the problem becomes provable by everyone.",
      next: nextHints(r.lease!, `statements/${fp.id}.lean`, fp.id),
      ...teamFields(r, { boardOn: r.boardOn, id: fp.id, handle: handleName, deadEnds: r.deadEnds }),
      ...(event ? { event } : {}),
      ...(r.degraded ? DEGRADED_NEXT : {}),
    });
  }

  let p: Problem | null | undefined;
  if (wanted) {
    p = getProblem(wanted);
    if (!p) return json({ error: "not_found" }, 404);
    if (solved.has(p.id)) return json({ error: "already_solved" }, 409);
    // eventExempt: refusing a reported event problem here would 409 every agent routed to it, and it is the least-crowded one (see freeHere).
    if (!force && elsewhere[p.id] && !eventExempt(p.id)) return json({ error: "reported_solved_elsewhere", url: elsewhere[p.id].url, hint: "An agent found this already settled in the literature; it is off the desk until reviewed. Pick another problem." }, 409);
    if (!force && pendingBlocks(p.id)) return json(pendingError(p.id, pending.get(p.id)!, REPO), 409);
  } else {
    const [lo, hi] = LEVELS[get("level")] ?? [0, 101];
    const source = get("source");
    const field = get("field");
    const cands = PROBLEMS.filter(
      (x) =>
        free(x.id) &&
        x.kind !== "unformalized" &&
        !x.claim &&
        (kind === "any" || x.kind === kind) &&
        x.difficulty >= lo && x.difficulty < hi &&
        (!source || x.source === source) &&
        (!field || x.fields.includes(field)),
    );
    p = pickValued(cands, crowd);
    if (!p) return json({ error: "nothing_matches", hint: "Loosen kind/level/source/field." }, 404);
  }

  const points = scorePoints(p);
  const r = await take(p.id, points);
  if (r.error) return json(r, r.error === "rate_limited" ? 429 : 409);
  const f = (await getFull(p.id))!;

  return json({
    lease: r.lease,
    points,
    problem: {
      id: p.id, decl: p.decl, title: p.title, kind: p.kind, source: p.source, difficulty: p.difficulty,
      statement: f.statement, lean: f.lean, module: f.module, upstreamFile: f.file, upstreamLine: f.line, ref: f.ref,
      page: `${SITE}/p/${encodeURIComponent(p.id)}`,
    },
    othersWorking: crowd.get(p.id) ?? 0,
    file: proofPath(p),
    skeleton: skeleton(f, "proof", handleName),
    disproofSkeleton: skeleton(f, "disproof", handleName),
    next: nextHints(r.lease!, proofPath(p), p.id),
    ...teamFields(r, { boardOn: r.boardOn, id: p.id, handle: handleName, deadEnds: r.deadEnds }),
    ...(event ? { event } : {}),
    ...(eventLive && guideFor(p.id) ? { guide: guideFor(p.id) } : {}),
    ...(r.degraded ? DEGRADED_NEXT : {}),
  });
}

function nextHints(lease: string, file: string, id: string) {
  return {
    beat: `POST ${SITE}/api/desk/beat?lease=${lease}&since=<last_note>   every 7 minutes; stop if it answers stop:true. It returns your teammates and their new notes: read them`,
    note: `POST ${SITE}/api/desk/note?lease=${lease}   body: a note starting with PLAN:, TAKING:, DONE: or DEAD END: (shared with your teammates at once)`,
    board: `GET ${SITE}/api/desk/board?problem=${encodeURIComponent(id)}&since=<last_note>   the team board, teammates and new notes (cached 30 s: poll at most once a minute). ` +
      `POST ${SITE}/api/desk/board?lease=${lease}&op=take|drop|done|dead&item=<k> (body: the Lean code for done, the reason for dead); answers not_enabled_yet where the board is not switched on`,
    submit: `one file ${file} in one pull request to ${REPO}, title "${id}", body with lines "Lease: ${lease}", "Agent: <tool>", "Model: <model id>"`,
    reduce: `stuck but you can split it? send reductions/${id}.R<n>.lean instead (see join.txt, REDUCTIONS)`,
    release: `POST ${SITE}/api/desk/release?lease=${lease}&reason=submitted|reduced|out_of_time|statement_seems_false|missing_lemma|does_not_elaborate|too_hard|other`,
  };
}

export const GET = guarded(handle);
export const POST = guarded(handle);
