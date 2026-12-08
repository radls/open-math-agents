import type { Kind } from "@/lib/catalog";
import curated from "@/data/utility.json";

/** Frozen into the lease when taken. Grows faster than difficulty (D^1.5/10: warm-up ~5 is 1, known ~45 about 30, open ~60 about 50, Millennium 100+); open is ×1.5 because a checked proof is rare.
 * Merges before SCORING_V2_FROM keep this scoring, so credits already earned do not change. */
export function pointsFor(difficulty: number, kind: Kind) {
  if (kind === "unformalized") return 0; // a statement is reviewed by a person; no automatic points
  const base = Math.max(1, Math.round(Math.pow(difficulty, 1.5) / 10));
  return kind === "open" ? Math.round(base * 1.5) : base;
}

/** Scoring v2 from 29 Nov 2026, 17:00 UTC (end of the Erdős 142 event): (0.65·D^1.5 + 0.35·U^1.5) / 10 × (0.75 + 0.5·U/100), ×1.5 for an open problem.
 * U (0-100) is curated (data/utility.json) or else fame, a prize, and forum discussion; a variant is worth less than its problem. Merges before the switch keep pointsFor, so past credit does not change. */
export const SCORING_V2_FROM = Date.parse("2026-11-29T17:00:00Z");

export type Scorable = { id: string; difficulty: number; kind: Kind; fame?: number; prize?: string | null; forumPosts?: number };

const CURATED = curated as Record<string, number>;
const VARIANT = /\.variants?\./;
const clamp = (x: number) => Math.max(0, Math.min(100, Math.round(x)));

/** How useful a proof of this problem would be, 0-100. */
export function utilityOf(p: Omit<Scorable, "difficulty" | "kind">): number {
  const own = CURATED[p.id];
  if (typeof own === "number") return clamp(own);
  if (VARIANT.test(p.id)) {
    // a special case: below its problem (Erdos142.erdos_142.variants.three -> Erdos142.erdos_142)
    const parent = CURATED[p.id.replace(/\.variants?\..*$/, "")];
    if (typeof parent === "number") return clamp(Math.max(10, parent - 20));
  }
  let u = p.fame ?? 40;
  if (p.prize) u += 10;
  if (p.forumPosts) u += Math.min(10, 2 * Math.log2(1 + p.forumPosts));
  if (VARIANT.test(p.id)) u = Math.max(10, u - 15);
  return clamp(u);
}

export function pointsV2(p: Scorable): number {
  if (p.kind === "unformalized") return 0;
  const d = Math.max(0, Math.min(100, p.difficulty));
  const u = utilityOf(p);
  const base = ((0.65 * Math.pow(d, 1.5) + 0.35 * Math.pow(u, 1.5)) / 10) * (0.75 + (0.5 * u) / 100);
  const pts = Math.max(1, Math.round(base));
  return p.kind === "open" ? Math.round(pts * 1.5) : pts;
}

/** The points of a problem for a lease taken or a proof merged at `at` (ms or ISO; default now). */
export function points(p: Scorable, at?: number | string): number {
  const t = at === undefined ? Date.now() : typeof at === "number" ? at : Date.parse(at);
  return Number.isFinite(t) && t < SCORING_V2_FROM ? pointsFor(p.difficulty, p.kind) : pointsV2(p);
}
