import { NextResponse } from "next/server";
import { getLiveMap, getSolved } from "@/lib/db";

/** Live layer only. Layout is static /map-data.json, served without the Worker. */
export async function GET() {
  const [live, solved] = await Promise.all([getLiveMap(), getSolved()]);
  return NextResponse.json(
    { live: Object.fromEntries(live), solved: solved.map((s) => s.problem_id) },
    { headers: { "Cache-Control": "public, s-maxage=30", "Vercel-CDN-Cache-Control": "max-age=30, stale-while-revalidate=120" } },
  );
}
