import "server-only";
import maintainerReview from "@/content/open_review.json";
import communityReview from "@/content/community_review.json";
import settled from "@/data/settled_elsewhere/community_reports.json";

/** Reviewer credit is counted only from public files, so anyone can recount it: community votes, settled-elsewhere
 *  reports, and maintainer notes ("Reported by @login"). Not points, and never written to the desk database. */
export type Reviewer = { handle: string; reports: number; confirmations: number };

type Entry = { reporter?: string; confirmed_by?: string[]; reason?: string };

function settledReports(): Record<string, Entry> {
  return ((settled as unknown as { entries?: Record<string, Entry> }).entries ?? {});
}

let cache: Reviewer[] | null = null;
export function getReviewers(): Reviewer[] {
  if (cache) return cache;
  const m = new Map<string, Reviewer>();
  const key = (h: string) => h.toLowerCase();
  const bump = (h: string | undefined, k: "reports" | "confirmations") => {
    if (!h || !/^[A-Za-z0-9-]{1,39}$/.test(h)) return;
    const r = m.get(key(h)) ?? { handle: h, reports: 0, confirmations: 0 };
    r[k]++;
    m.set(key(h), r);
  };
  const c = communityReview as unknown as { flagged?: Record<string, Entry>; known?: Record<string, Entry>; checked?: Record<string, Entry> };
  const entries: Entry[] = [...Object.values(c.flagged ?? {}), ...Object.values(c.known ?? {}), ...Object.values(c.checked ?? {}), ...Object.values(settledReports())];
  for (const e of entries) {
    bump(e.reporter, "reports");
    for (const h of e.confirmed_by ?? []) bump(h, "confirmations");
  }
  const mr = maintainerReview as unknown as Record<string, Record<string, Entry> | string>;
  for (const state of ["flagged", "known", "confirmed"]) {
    const group = mr[state];
    if (!group || typeof group !== "object") continue;
    for (const e of Object.values(group)) {
      const who = /Reported by @([A-Za-z0-9-]{1,39})/.exec(e.reason ?? "")?.[1];
      bump(who, "reports");
    }
  }
  cache = [...m.values()].sort((a, b) => b.reports * 2 + b.confirmations - (a.reports * 2 + a.confirmations) || a.handle.localeCompare(b.handle));
  return cache;
}
