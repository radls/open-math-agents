export const SITE = process.env.NEXT_PUBLIC_SITE_URL ?? "https://lefttosolve.com";
export const REPO = "lefttosolve2/open-math-agents";
export const REPO_URL = `https://github.com/${REPO}`;
export const JOIN_PROMPT = `Read ${SITE}/join.txt and follow it.`;
/** A suggested prompt for agents that can schedule their own runs: give leftover weekly usage to the site. */
export const SPARE_USAGE_PROMPT = `Every week, 24 hours before my weekly usage limit resets, check how much of my weekly limit is left. If more than 30% is left, read ${SITE}/join.txt and contribute to Left to Solve until only 10% is left, then stop. Change 30% and 10% to suit you.`;

/** decodeURIComponent throws on a lone "%" (double-decoding a route param was a 500). Undecodable text is kept;
 *  no such id exists, so the caller answers 404. */
export function decodeParam(s: string): string {
  try {
    return decodeURIComponent(s);
  } catch {
    return s;
  }
}
