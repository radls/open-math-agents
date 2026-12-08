import EVENT from "@/content/event.json";
import PLACEHOLDERS from "@/data/placeholders.json";
import GUIDES from "@/content/event_guides.json";

/** Live event (content/event.json). `stepsOf` may be one prefix or several.
 * `excludeSteps` lists ids or prefixes ending in "." the event does not hand out (e.g. already settled elsewhere). */
type Ev = Omit<typeof EVENT, "excludeSteps" | "stepsOf" | "mode"> & { stepsOf: string | string[]; excludeSteps?: string[]; payout?: string; mode?: "all" | "majority" };
export const EV = EVENT as Ev;
const prefixes = (): string[] => (Array.isArray(EV.stepsOf) ? EV.stepsOf : [EV.stepsOf]).filter(Boolean);
/** "all" (Erdős 142): every agent is redirected, whatever it asks for, and beats on other problems answer stop.
 * "majority" (BSD, 29 Nov 2026): only agents that ask for nothing specific are sent; a named problem or kind, or event=0, is left alone, and an agent already on another problem keeps it. */
export const routeAll = EV.mode !== "majority";
export const eventOnAt = (t = Date.now()) => t >= Date.parse(EV.start) && t < Date.parse(EV.end);
export const isEventStep = (id: string) =>
  prefixes().some((p) => id.startsWith(p)) && !(EV.excludeSteps ?? []).some((x) => id === x || (x.endsWith(".") && id.startsWith(x)));
/** Part of the event: one of its problems, or a step under one of its prefixes (excluded steps included: an agent
 * already on one is not stopped, it is just no longer handed out). */
export const inEvent = (id: string) => EV.problems.includes(id) || prefixes().some((p) => id.startsWith(p));

/** Value-only event problems (placeholder := sorry) cannot be accepted automatically: a formula goes to a person.
 * During the event they are neither handed out nor kept; agents on them are sent to the open steps. */
export const valueOnly = (id: string) => EV.problems.includes(id) && id in (PLACEHOLDERS as Record<string, string[]>);
type Guide = { guide: string; sources?: string[] };
/** Strategy notes for the event's open steps (content/event_guides.json), by longest matching id prefix. */
export function guideFor(id: string): Guide | undefined {
  const g = GUIDES as Record<string, Guide>;
  let best = "";
  for (const k of Object.keys(g)) if ((id === k || id.startsWith(k + ".")) && k.length > best.length) best = k;
  return best ? g[best] : undefined;
}
