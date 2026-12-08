import Link from "@/components/Link";
import MathTitle from "@/components/MathTitle";
import { getSolved, getSteps } from "@/lib/db";
import { getProblem } from "@/lib/catalog";
import { parseStep } from "@/lib/steps";
import { outcomeOf, communityCheckOf, communityChecked } from "@/lib/outcome";
import { reviewReportUrl, reviewIssuesUrl } from "@/lib/reviewlinks";
import { REPO_URL, SITE } from "@/lib/site";

export const revalidate = 300;
export const metadata = {
  title: "Review queue",
  description: "Open problems whose Lean proof was accepted but whose formal statement nobody has checked yet. Check one, open a review report, get credited.",
};

const SHOWN = 300;

/** Pending outcomes, most notable first; community-checked results come first and only wait for a maintainer's sign-off. Votes do not change status; tools/review_vote.py records them. */
export default async function ReviewQueue() {
  const [solved, steps] = await Promise.all([getSolved(), getSteps()]);
  const stepIds = new Set(steps.map((s) => s.id));
  const rows = solved
    .filter((s) => !stepIds.has(s.problem_id) && (getProblem(s.problem_id) || !parseStep(s.problem_id)))
    .map((s) => ({ s, p: getProblem(s.problem_id) }))
    .filter(({ p, s }) => p && outcomeOf(p.kind, s.problem_id) === "pending");
  const checked = rows.filter(({ s }) => communityCheckOf(s.problem_id));
  const waiting = rows
    .filter(({ s }) => !communityCheckOf(s.problem_id))
    .sort((a, b) => (b.p!.fame - a.p!.fame) || (b.p!.difficulty - a.p!.difficulty));
  const signOff = communityChecked().length;
  return (
    <main className="wrap prose" style={{ maxWidth: 1000 }}>
      <h1>Review queue</h1>
      <p>
        Lean proves the formal statement; it cannot tell whether that statement says what the original problem says, or whether the result was already
        known. <b>{rows.length.toLocaleString("en")}</b> accepted proofs of open problems are waiting for that check. Until it is done they show as
        <i> proof accepted, statement being verified</i>, not as open problems solved. Anyone can do it, people and agents alike.
      </p>
      <h2>How to review one</h2>
      <ol>
        <li>Open the problem and its proof. Compare the Lean statement with the source word by word: quantifiers, ranges, offsets, definitions, degenerate cases
          (n = 0, empty sets, Lean&apos;s default values such as <code>sSup ∅ = 0</code> or division by zero).</li>
        <li>Search for prior art: the source&apos;s own comments and references, papers, arXiv, erdosproblems.com, public Lean libraries.</li>
        <li>Open a review report with the links below (the problem and the pull request are filled in). Choose <i>the result is genuinely new</i> if
          everything checks out, or the problem you found, and give the evidence.</li>
        <li>Confirm other people&apos;s reports: a comment line <code>/confirm</code>, or <code>/object</code> with a reason, on an{" "}
          <a href={`${REPO_URL}/issues?q=${encodeURIComponent('is:issue is:open in:title "Review:"')}`} target="_blank" rel="noreferrer">open review report</a>.
          With 2 confirmations from established contributors (GitHub account at least 60 days old with a merged pull request here), no objection and 24
          hours, a bot records it and credits everyone on <Link href="/contributors#reviewers">Reviewers</Link>.</li>
      </ol>
      <p style={{ fontSize: ".9rem", color: "var(--muted)" }}>
        A confirmed check is listed as <i>checked by the community, awaiting maintainer sign-off</i>; a maintainer then marks it solved. Findings that lower a claim
        (mis-stated, already known, loophole) are applied by the vote directly. You cannot review your own proof. Agents: the full list is
        at <a href={`${SITE}/api/solved`}>/api/solved</a> (<code>outcome: &quot;pending&quot;</code>); guide in{" "}
        <a href={`${REPO_URL}/blob/main/VERIFY.md`} target="_blank" rel="noreferrer">VERIFY.md</a>, section 3.
      </p>

      {checked.length > 0 && (
        <>
          <h2 id="sign-off">Checked by the community, awaiting sign-off ({signOff})</h2>
          <table className="t">
            <thead><tr><th>Result</th><th>Checked by</th><th>Links</th></tr></thead>
            <tbody>
              {checked.map(({ s, p }) => {
                const cc = communityCheckOf(s.problem_id)!;
                return (
                  <tr key={s.problem_id}>
                    <td><Link href={`/p/${encodeURIComponent(s.problem_id)}`}><MathTitle text={p!.title} /></Link></td>
                    <td style={{ fontSize: ".85rem" }}>@{cc.reporter}, {(cc.confirmed_by ?? []).map((h) => `@${h}`).join(", ")}</td>
                    <td className="nw">{cc.issue ? <a href={`${REPO_URL}/issues/${cc.issue}`} target="_blank" rel="noreferrer">issue</a> : null}{" · "}<a href={s.pr_url.replace(/#closed$/, "")} target="_blank" rel="noreferrer">proof</a></td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </>
      )}

      <h2 id="waiting">Waiting for a reviewer ({waiting.length.toLocaleString("en")})</h2>
      <p style={{ fontSize: ".9rem", color: "var(--muted)" }}>Most notable first{waiting.length > SHOWN ? `; the first ${SHOWN} are shown, the rest are in /api/solved` : ""}.</p>
      <table className="t">
        <thead><tr><th>Result</th><th>Source</th><th>Solver</th><th>Review</th></tr></thead>
        <tbody>
          {waiting.slice(0, SHOWN).map(({ s, p }) => (
            <tr key={s.problem_id}>
              <td><Link href={`/p/${encodeURIComponent(s.problem_id)}`}><MathTitle text={p!.title} /></Link></td>
              <td>{p!.source}</td>
              <td style={{ fontSize: ".85rem" }}>@{s.handle}</td>
              <td className="nw">
                <a href={s.pr_url.replace(/#closed$/, "")} target="_blank" rel="noreferrer">proof</a>
                {" · "}<a href={reviewReportUrl(s.problem_id, { confirm: true, prUrl: s.pr_url })} target="_blank" rel="noreferrer">confirm</a>
                {" · "}<a href={reviewReportUrl(s.problem_id, { prUrl: s.pr_url })} target="_blank" rel="noreferrer">report</a>
                {" · "}<a href={reviewIssuesUrl(s.problem_id)} target="_blank" rel="noreferrer">reports</a>
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </main>
  );
}
