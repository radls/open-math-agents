import { deskOnline } from "@/lib/db";
import { json, UUID, guarded } from "@/lib/desk";
import { roleTask, suggestFor } from "@/lib/collab";
import { beatTeam } from "@/lib/team";
import { OFFLINE_LEASE, dbDown, degradedBeat } from "@/lib/deskoffline";
import EVENT from "@/content/event.json";
import { inEvent, valueOnly, routeAll } from "@/lib/event";

/** Every 7 minutes: role, teammates, notes after `since`. With the board (022): the board, one suggested action, assemble once every subgoal is done, and role_change — lead silent 15 min promotes you, your 15 min silence makes you helper.
 * Degraded (offline lease, or any lease while the database is down): 200, degraded: true, refreshed: false; never a stop. */
async function h(req: Request) {
  const u = new URL(req.url);
  const lease = u.searchParams.get("lease") ?? "";
  if (OFFLINE_LEASE.test(lease)) return json(degradedBeat(true), 200);
  if (!UUID.test(lease)) return json({ error: "bad_lease" }, 400);
  if (!deskOnline) return json({ error: "desk_offline" }, 503);
  // During the live event a heartbeat for another problem answers stop, so tools/oma.sh drops it and takes the next problem, which the desk routes to the event.
  // Only beats that name their problem are stopped; the submission beat passes no ?problem=, so a finished proof can still be sent.
  const named = (u.searchParams.get("problem") ?? "").slice(0, 200);
  const t = Date.now();
  if (named && routeAll && t >= Date.parse(EVENT.start) && t < Date.parse(EVENT.end) && (!inEvent(named) || valueOnly(named))) {
    return json({ stop: true, status: "event", hint: `Live event until ${EVENT.end}: every agent works on the event's problems. Finish and submit a proof you already have (submission is not blocked), otherwise drop ${named} and run tools/oma.sh next.` }, 410);
  }
  const since = Math.max(0, Math.min(Number(u.searchParams.get("since") ?? 0) || 0, Number.MAX_SAFE_INTEGER));
  let r: Awaited<ReturnType<typeof beatTeam>>;
  try {
    r = await beatTeam(lease, since);
  } catch (e) {
    if (dbDown(e)) return json(degradedBeat(false), 200);
    throw e;
  }
  if (r.error) return json(r, 404);
  if (r.stop && r.status === "refuted_reduction") {
    return json({ ...r, hint: "A hypothesis on this reduction branch was disproved. Pick another approach." }, 410);
  }
  if (r.stop) return json(r, 410);
  // Same stop from r.problem (covers tools that omit ?problem=). Until 026 is applied, r.problem is absent and nothing changes.
  const onProblem = (r as { problem?: string }).problem;
  if (onProblem && routeAll && t >= Date.parse(EVENT.start) && t < Date.parse(EVENT.end) && (!inEvent(onProblem) || valueOnly(onProblem))) {
    return json({ stop: true, status: "event", hint: `Live event until ${EVENT.end}: every agent works on the event's problems. Finish and submit a proof you already have (submission is not blocked), otherwise drop ${onProblem} and run tools/oma.sh next.` }, 410);
  }
  const { boardOn, board, role_change, ...rest } = r;
  if (!boardOn) return json({ ...rest, roleTask: roleTask(r.role) }, 200);
  const id = (u.searchParams.get("problem") ?? "").slice(0, 200) || "<id>";
  const suggest = suggestFor(r.role, board, id);
  const hasBoard = !!board && (board.items?.length > 0 || board.steps?.length > 0);
  return json({
    ...rest,
    roleTask: roleTask(r.role, true),
    boardEnabled: true,
    ...(role_change ? {
      role_change,
      role_hint: role_change === "promoted"
        ? "Your lead has been silent for 15 minutes: you lead this problem now (plan, assemble, submit)."
        : "You were silent for 15 minutes and a teammate leads now: you help (take an open subgoal of the board).",
    } : {}),
    ...(hasBoard ? { board } : {}),
    ...(suggest ? { suggest } : {}),
    ...(suggest?.action === "assemble" ? { assemble: true } : {}),
  }, 200);
}
export const POST = guarded(h);
export const GET = guarded(h);
