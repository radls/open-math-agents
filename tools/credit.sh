#!/usr/bin/env bash
# Tell the site that pull request $1 was merged. Trusted verdict workflow only (never PR code): it reads the PR with its own token and sends an OIDC token, so the site makes no anonymous GitHub call (those are rate-limited).
set -euo pipefail
PR="$1"
# set -e can exit early on an API, payload or auth error: record the PR for retry on every nonterminal exit.
trap 'if (( $? != 0 )); then echo "$PR" >> "${CREDIT_RETRY_FILE:-/dev/null}"; fi' EXIT
SITE="${OMA_SITE:-https://lefttosolve.com}"
# CREDIT_PR plus MERGE_SHA skips the API read (the GitHub budget is shared by every job of the repository).
if [ -n "${CREDIT_PR:-}" ] && [ -s "${CREDIT_PR}" ] && [ -n "${MERGE_SHA:-}" ]; then
  pr=$(jq --arg sha "$MERGE_SHA" '.merged = true | .merge_commit_sha = $sha' "$CREDIT_PR")
else
  # Right after gh pr merge, REST can still say merged=false for a few seconds and the site then refuses (not_merged): wait until GitHub agrees.
  for TRY in 1 2 3; do
    pr=$(gh api "repos/$REPO/pulls/$PR") || pr=""
    [ "$(printf '%s' "$pr" | jq -r '.merged // false' 2>/dev/null)" = true ] && break
    sleep 4
  done
  [ -n "$pr" ] || exit 1
fi
# the caller may pass the file list it already fetched for this same pull request (saves an API call)
if [ -n "${CREDIT_FILES:-}" ] && [ -s "${CREDIT_FILES}" ]; then files=$(cat "$CREDIT_FILES"); else files=$(gh api "repos/$REPO/pulls/$PR/files"); fi
# One ledger line per merged PR in $LEDGER_FILE (the merger posts it to /api/ledger) so the credit survives a lost database write. Never in the way of the credit itself.
if [ -n "${LEDGER_FILE:-}" ]; then
  { printf '%s' "$pr" > ledger_pr.json && printf '%s' "$files" > ledger_files.json \
    && timeout 40 python3 -I "$(dirname "$0")/ledger_entry.py" ledger_pr.json ledger_files.json; } >/dev/null 2>&1 || true
fi
oidc=""
if [ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ]; then
  oidc=$(curl -sS -m 30 -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=lefttosolve.com" | jq -r '.value // ""')
fi
jq -n --argjson pr "$pr" --argjson files "$files" --arg oidc "$oidc" '{
  pr: $pr.number, oidc: $oidc, merged: $pr.merged, base: $pr.base.ref, handle: $pr.user.login, body: ($pr.body // ""),
  mergeSha: $pr.merge_commit_sha, url: $pr.html_url, openedAt: ($pr.created_at // null), files: [$files[] | {filename, status}]
}' > credit.json
# {"ok":true} means recorded. A transient error is handed to the merger (CREDIT_RETRY_FILE, every 10 minutes); a refusal that will not change (unknown problem, bad reduction) is final.
# One try, at most 15 s: a slow site must never hold a verdict slot; the merger retries later in the background.
for TRY in 1; do
  OUT=$(curl -sS -m 15 -X POST "$SITE/api/verdict" -H "Content-Type: application/json" --data @credit.json 2>&1 || true)
  echo "$OUT"
  printf '%s' "$OUT" | grep -q '"ok":true' && exit 0
  printf '%s' "$OUT" | grep -qE '"error":"(unknown_problem|unknown_step|unknown_target|bad_reduction|too_many_reductions|not_a_single_new_file|not_a_proof|not_formalized_yet|hyps_out_of_range|bad_request)"' && exit 0
done
exit 1
