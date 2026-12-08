import { decodeParam } from "@/lib/site";

/** Route segments arrive already decoded; decoding again made decodeURIComponent throw on a lone "%"
 *  (a pasted Lean statement), and that URIError was a 500. Decoding here never throws. */
export const segment = decodeParam;

/** Ids: letters, digits and . _ ' - (catalogue max is 115; nested steps grow). Anything else 404s before a DB or D1 read. */
export const ID_RE = /^[A-Za-z0-9._'-]{1,300}$/;
export function idParam(raw: string): string | null {
  const id = segment(raw);
  return ID_RE.test(id) ? id : null;
}

export const HANDLE_RE = /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$/;
