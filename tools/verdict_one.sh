#!/usr/bin/env bash
# Verdict for one finished check-proof run. Trusted: never runs pull request code. Called only by the merger (tools/merger_loop.sh, including batch verdicts); verdict.yml does not call it.
# Needs: GH_TOKEN REPO RUN_URL RUN_ID RUN_ATTEMPT HEAD_SHA [OMA_SITE]; cwd holds artifact/ (the run's verdict) and base/ (main, with tools/ and data/).
set -euo pipefail
T0=$(date +%s); TL=""; tick() { TL="$TL $1=$(( $(date +%s) - T0 ))"; }
trap 'tick end; echo "Tphases=${TL# }"' EXIT
# Comments and labels go through REST: the GraphQL budget of GITHUB_TOKEN (about 1,000 points an hour for the whole
# repository) is kept for the merge itself.
comment() { gh api "repos/$REPO/issues/$PR/comments" -f body="$1" >/dev/null; }
comment_gate() {  # one rejection comment per 8 seconds for all the merger's slots
  local G=/tmp/oma-comment-gate L N; exec 6> "$G.lock"; flock -w 5 6 || return 1
  L=$(cat "$G" 2>/dev/null || echo 0); N=$(date -u +%s)
  if [ $(( N - L )) -ge "${OMA_COMMENT_EVERY:-8}" ]; then echo "$N" > "$G"; flock -u 6; return 0; fi
  flock -u 6; return 1
}
# An older merger, started before tools/merger.v2, must not report twice: it does nothing here.
if [ -e base/tools/merger.v2 ] && [ -z "${MERGER_V2:-}" ]; then exit 0; fi
if [ -e base/tools/merger.v3 ] && [ -z "${MERGER_V3:-}" ]; then exit 0; fi   # the v3 merger has taken over
PR=$(head -c 12 artifact/pr.txt | tr -cd '0-9')
[ -n "$PR" ] || exit 0
# A trusted rejection cannot reach the writer. Earlier publication lets
# unrelated reviews proceed while this worker still verifies and reports it.
release_rejected_turn() {
  local slot=${PWD##*/work_} mode limit expiry extra
  local control="${GITHUB_WORKSPACE:-}/base/.github/merger-early-rejections"
  [[ ${OMA_ORDER_MODE:-} == use && -n ${OMA_ORDER_TICKET:-} && -n ${GITHUB_WORKSPACE:-} &&
     $slot =~ ^[1-9][0-9]*$ && -r $control ]] || return 1
  read -r mode limit expiry extra < "$control" || return 1
  [[ $mode == use && -z $extra && $limit =~ ^[1-9][0-9]?$ && $expiry =~ ^[1-9][0-9]{9}$ ]] &&
    (( slot <= limit && ${EPOCHSECONDS:-$(date -u +%s)} < expiry )) || return 1
  jq -se 'length == 1 and .[0].verdict == "rejected"' artifact/verdict.json >/dev/null 2>&1 || return 1
  printf 'none\n' > "$OMA_ORDER_TICKET.path.tmp" && mv -- "$OMA_ORDER_TICKET.path.tmp" "$OMA_ORDER_TICKET.path"
}
if release_rejected_turn; then tick nonwriter; fi
tick pr
if [[ -n ${GITHUB_WORKSPACE:-} && -r "$GITHUB_WORKSPACE/base/.github/merger-pr-reads" ]]; then
  source base/tools/merger_step_read.sh
  source base/tools/merger_pr_read.sh
  read_current_review_pr
else
  gh api "repos/$REPO/pulls/$PR" > pr.json
fi
[ "$(jq -r .state pr.json)" = open ] || exit 0   # merged or closed meanwhile: nothing to report
# Only pull requests into main are ever merged or credited: a pull request into another branch runs whatever copy of
# check-proof that branch holds, which proves nothing.
[ "$(jq -r .base.ref pr.json)" = main ] || { echo "not into main: ignored"; exit 0; }
# A moved head has no decision. Its ordinary run can retire, but a later
# force-push back to this head must remain eligible for trusted review.
current_head=$(jq -er '.head.sha | select(type == "string" and test("^[0-9a-f]{40}$"))' pr.json)
if [[ $current_head != "$HEAD_SHA" ]]; then
  touch stale.flag
  echo "skip: stale (head moved)"
  exit 0
fi
# The changed files and the checked file come from git (GitHub's merge ref of the pull request), which does not use
# the API budget; the API is the fallback when the merge ref is missing or not at the checked commit.
GITREF=0
if [[ -n ${GITHUB_WORKSPACE:-} && -r "$GITHUB_WORKSPACE/base/.github/merger-rejected-diff" ]] &&
    PR="$PR" bash base/tools/rejected_diff.sh > files.json; then
  tick filteredrefs
elif git -C base fetch -q --depth 2 origin "refs/pull/$PR/merge" 2>/dev/null \
   && [ "$(git -C base rev-parse FETCH_HEAD^2 2>/dev/null)" = "$HEAD_SHA" ]; then
  git -C base diff --name-status FETCH_HEAD^1 FETCH_HEAD > names.txt
  python3 -I -c '
import json
st = {"A": "added", "M": "modified", "D": "removed"}
rows = [l.rstrip("\n").split("\t") for l in open("names.txt") if l.strip()]
json.dump([{"filename": r[-1], "status": st.get(r[0][0], r[0])} for r in rows], open("files.json", "w"))'
  git -C base rev-parse FETCH_HEAD^1 > mergebase.txt   # main as GitHub merged it (parent shas kept: later fetches move FETCH_HEAD)
  GITREF=1
else
  gh api "repos/$REPO/pulls/$PR/files" > files.json
fi
tick refs; python3 -I - <<'PY' > decision.txt
import json, re
files = json.load(open("files.json")); v = json.load(open("artifact/verdict.json"))
cat = {p["id"]: p for p in json.load(open("base/data/catalog.json"))["problems"]}
verdict, reason = v.get("verdict", "fault"), v.get("reason", "")
st = files[0]["status"] if len(files) == 1 else ""
m = re.fullmatch(r"(proofs|reductions|statements)/([A-Za-z0-9_.'\-]+)\.lean", files[0]["filename"]) if st == "added" or (st == "modified" and files[0]["filename"].startswith("proofs/")) else None
path = files[0]["filename"] if m else ""
pid = m.group(2) if m else None
if not m or v.get("problem") not in (None, pid):
    verdict, reason = "rejected", "a pull request must add exactly one file proofs/<id>.lean, reductions/<id>.R<n>.lean or statements/<id>.lean"
print(verdict); print(path); print(v.get("kind", "")); print(v.get("polarity", "proof")); print(reason.replace("\n", " ")[:900]); print("replace" if st == "modified" else "new")
PY
mapfile -t D < decision.txt
VERDICT="${D[0]}"; FPATH="${D[1]}"; KIND="${D[2]}"; POL="${D[3]}"; REASON="${D[4]}"; MODE="${D[5]:-new}"
PID="$(basename "$FPATH" .lean)"
if [[ -n ${OMA_ORDER_TICKET:-} && ${OMA_ORDER_MODE:-off} != off ]]; then
  # Publish only the path from the existing trusted one-file and head checks.
  # A rejected submission cannot write to main; let other writers proceed.
  ORDER_PATH=none
  [[ "$VERDICT" = accepted ]] && ORDER_PATH="$FPATH"
  if ! { printf '%s\n' "$ORDER_PATH" > "$OMA_ORDER_TICKET.path.tmp" && mv "$OMA_ORDER_TICKET.path.tmp" "$OMA_ORDER_TICKET.path"; }; then
    [[ "$OMA_ORDER_MODE" = observe ]] || exit 1
    tick orderunavailable
  fi
fi
# The merger runs this script from work_<slot>. Its shared base is refreshed from main;
# changing the rollout limit there takes effect without restarting the dispatcher.
trusted_lint() {
  local output="${RELINT:-/tmp/relint.json}" mode="" limit="" slot="${PWD##*/work_}"
  local control="${GITHUB_WORKSPACE:-}/base/.github/merger-lint-catalog"
  local rc=0 trial_rc=0
  if [[ -n "${GITHUB_WORKSPACE:-}" && -n "${RUNNER_TEMP:-}" && "$slot" =~ ^[1-9][0-9]*$ && -r "$control" ]]; then
    read -r mode limit < "$control" || mode=""
  fi
  if ! [[ "$limit" =~ ^[1-9][0-9]*$ ]] || (( slot > limit )); then mode=""; fi
  if [ "$mode" = use ]; then
    (cd base && python3 -I tools/lint.py "$FPATH" data/catalog.json --id-cache "$RUNNER_TEMP/oma-lint-ids") > "$output" || rc=$?
    if jq -e --argjson rc "$rc" '(.ok == true and $rc == 0) or (.ok == false and $rc == 1)' "$output" >/dev/null; then
      tick indexed; return "$rc"
    fi
    tick indexfallback; rc=0
  fi
  (cd base && python3 -I tools/lint.py "$FPATH" data/catalog.json) > "$output" || rc=$?
  if [ "$mode" = shadow ]; then
    (cd base && python3 -I tools/lint.py "$FPATH" data/catalog.json --id-cache "$RUNNER_TEMP/oma-lint-ids") > trial-lint.json || trial_rc=$?
    if [ "$rc" = "$trial_rc" ] && [ -s "$output" ] && cmp -s "$output" trial-lint.json; then
      tick indexmatch
    else
      tick indexmismatch
    fi
  fi
  return "$rc"
}
# Defence in depth: re-run the linter from main (trusted code) on the exact file at the checked commit.
# Its verdict on kind and polarity replaces whatever the untrusted artifact claimed.
tick decide
if [ "$VERDICT" = "accepted" ]; then
  # main moves every few seconds (merges): lint against its latest statements, reductions and catalogue, so a proof of a
  # problem whose statement was merged minutes ago is not refused for a missing statement
  git -C base fetch -q --depth 1 origin main 2>/dev/null && git -C base checkout -q FETCH_HEAD -- statements reductions data 2>/dev/null || true
  git -C base checkout -q FETCH_HEAD -- content/proposals 2>/dev/null || true  # accepted community proposals wait for statements
  mkdir -p "base/$(dirname "$FPATH")"
  if [ "$MODE" = replace ]; then
    # Shortest-proof rule, re-checked here with trusted code: the proof on main right now against the checked one.
    if [ "$GITREF" = 1 ] && git -C base show "$(cat mergebase.txt):$FPATH" > old.lean 2>/dev/null; then :; else
      gh api "repos/$REPO/contents/$FPATH?ref=main" --jq .content | base64 -d > old.lean
    fi
  fi
  if [ "$GITREF" = 1 ] && git -C base show "$HEAD_SHA:$FPATH" > checked.lean 2>/dev/null; then
    cp checked.lean "base/$FPATH"
  else
    gh api "repos/$REPO/contents/$FPATH?ref=$HEAD_SHA" --jq .content | base64 -d > "base/$FPATH"
  fi
  if [ "$MODE" = replace ]; then
    read -r RES NEWLEN OLDLEN < <(python3 -I base/tools/prooflen.py old.lean "base/$FPATH")
    if [ "$RES" != shorter ]; then
      VERDICT=rejected; REASON="already proved: \`$FPATH\` is on main; a new proof replaces it only if it is at least 5% and 20 characters shorter, comments and spaces not counted (yours: $NEWLEN, current: $OLDLEN)"
    fi
  fi
tick lintprep
  if [ "$VERDICT" != accepted ]; then :
  elif ! trusted_lint; then
    VERDICT=rejected; REASON="lint (trusted re-check): $(python3 -I -c 'import json,os;print("; ".join(json.load(open(os.environ.get("RELINT","/tmp/relint.json")))["errors"]))')"
  else
    POL=$(python3 -I -c 'import json,os;print(json.load(open(os.environ.get("RELINT","/tmp/relint.json")))["polarity"])')
    KIND=$(python3 -I -c 'import json,os;d=json.load(open(os.environ.get("RELINT","/tmp/relint.json")));print(d["type"] if d["type"] in ("reduction","statement") else d["kind"])')
  fi
fi
tick lint
case "$VERDICT" in
  accepted)
    if [[ -n ${OMA_ORDER_TICKET:-} && ${OMA_ORDER_MODE:-off} != off ]]; then
      tick orderstart
      if ORDER_RESULT=$(python3 -I base/tools/merger_turn.py "$OMA_ORDER_MODE" "$OMA_ORDER_TICKET" "$FPATH"); then
        tick "order$ORDER_RESULT"
        if [[ "$OMA_ORDER_MODE" != observe && "$ORDER_RESULT" != clear && -n ${GITHUB_WORKSPACE:-} ]]; then
          HOLD="$GITHUB_WORKSPACE/base/tools/merger_hold.txt"
          if [[ -s "$HOLD" ]] && grep -qx "$PR" <(sed 's/#.*//; s/[^0-9]//g' "$HOLD"); then
            touch order_hold.flag; echo "held before merge"; exit 0
          fi
        fi
      elif [[ "$OMA_ORDER_MODE" = observe ]]; then tick orderunavailable
      else exit 1
      fi
    fi
    # Everything Lean accepts is merged and credited at once (no human gate). A proof of an open problem shows on the site as "proof accepted, statement being verified" until its formal statement is checked against the original problem (content/open_review.json); a statement merged here is checked the same way.
    if [ "$MODE" = replace ]; then
      MSG="**ACCEPTED: shorter proof** of \`$PID\` ($NEWLEN characters against $OLDLEN, comments and spaces not counted). Merged: it replaces the previous proof, and you are credited with the shortest proof of this problem (the first solve stays with whoever proved it first). [Run]($RUN_URL)"
    elif [ "$KIND" = "statement" ]; then
      MSG="**ACCEPTED: the statement compiles.** Merged now: \`$PID\` becomes provable by everyone, and the formalization is credited to you. Its faithfulness to the source is checked separately; a statement found unfaithful is corrected and its proofs are labelled accordingly. [Run]($RUN_URL)"
    elif [ "$KIND" = "open" ]; then
      MSG="**ACCEPTED by the Lean checker** ($POL of \`$PID\`). Merged and credited now. On the site it shows as *proof accepted, statement being verified* until the formal statement is checked against the original problem (a mistranslated statement is the usual reason an open problem falls easily); then it counts as an open problem solved. [Run]($RUN_URL)"
    else
      MSG="**ACCEPTED** ($POL of \`$PID\`): ${REASON:-the Lean kernel accepted it and its axioms passed the audit}. Merged and credited. [Run]($RUN_URL)"
    fi
    if jq -e '.labels | map(.name) | index("needs-human-review")' pr.json >/dev/null; then
      gh api -X DELETE "repos/$REPO/issues/$PR/labels/needs-human-review" >/dev/null 2>&1 || true
    fi
    {
      MERGED=0; GMRC=1; OUT=""
      gitmerge() { PR="$PR" HEAD_SHA="$HEAD_SHA" FPATH="$FPATH" MODE="$MODE" TITLE="$(jq -r '.title // ""' pr.json)" bash base/tools/git_merge.sh 2> git_merge.log; }
      # Merge by git first while tools/merge_by_git is on main (delete that file to use the merge API). tools/git_merge.sh pushes one commit on main that adds exactly the checked file of the pinned head, second parent the head, after duplicate and shortest-proof rules at push time. No API call: the merge API costs one or two and refuses some pull requests. The merged pull request is the verdict (no comment).
      # Exit 2: a rule says no (handled below); any other failure falls back to the merge API.
      if [ -f base/tools/merge_by_git ] && [ -f base/tools/git_merge.sh ]; then
        tick premerge; if GM="$(gitmerge)"; then MERGED=1; MERGE_SHA="$GM"; echo "merged by git: $GM"; else GMRC=$?; echo "git merge ($GMRC): $(tail -c 300 git_merge.log)"; fi
      fi
      if [ "$MERGED" = 0 ] && [ "$GMRC" != 2 ]; then
      if [ "${REMERGE:-0}" = 0 ]; then comment "$MSG"; fi   # a merge retry does not repeat the verdict
      # Many verdicts merge at once: GitHub refuses a merge when main moved a moment before ("Base branch was modified"). That is a race, not a rejection: retry with a random pause, a few times.
      # GitHub never merges a draft: an accepted draft is marked ready first.
      if [ "$(jq -r .draft pr.json)" = "true" ]; then
        gh pr ready "$PR" --repo "$REPO" || true
      fi
      for TRY in 1 2 3 4 5 6 7 8; do
                # REST first (its answer carries the merge commit and it spares the small GraphQL budget); when it answers
        # "Resource not accessible by integration", as it does for many of these pull requests, gh pr merge (GraphQL).
        if OUT="$(gh api -X PUT "repos/$REPO/pulls/$PR/merge" -f merge_method=squash -f sha="$HEAD_SHA" 2>&1)"; then
          MERGED=1; MERGE_SHA="$(printf '%s' "$OUT" | jq -r '.sha // empty' 2>/dev/null || true)"; break
        elif printf '%s' "$OUT" | grep -q "not accessible by integration" && OUT="$(gh pr merge "$PR" --repo "$REPO" --squash --match-head-commit "$HEAD_SHA" 2>&1)"; then
          # the squash commit's sha from git (no API call; the REST answer can lag behind a GraphQL merge)
          MERGE_SHA="$(git -C base fetch -q --depth 100 origin main 2>/dev/null && git -C base log -100 --format='%H %s' FETCH_HEAD | grep -m1 -E " \(#$PR\)\$" | cut -d' ' -f1 || true)"
          MERGED=1; break
        fi
        echo "merge attempt $TRY: $OUT"
        echo "$OUT" | grep -qiE "base branch was modified|try the merge again|is not mergeable|still a draft|timeout|502|503" || break
        sleep $(( (RANDOM % 20) + 5 * TRY ))
      done
      # Both merge APIs refuse this token for some pull requests ("Resource not accessible by integration"): the same merge by git, if not tried above.
      if [ "$MERGED" = 0 ] && [ ! -f base/tools/merge_by_git ] && printf '%s' "$OUT" | grep -q "not accessible by integration" && [ -f base/tools/git_merge.sh ]; then
        if GM="$(gitmerge)"; then MERGED=1; MERGE_SHA="$GM"; echo "merged by git: $GM"; else GMRC=$?; echo "git merge ($GMRC): $(tail -c 300 git_merge.log)"; fi
      fi
      fi
      if [ "$MERGED" = 1 ]; then
        tick merged
        # A merge made with GITHUB_TOKEN triggers no other workflow, so credit it here.
        CREDIT_FILES=files.json CREDIT_PR=pr.json MERGE_SHA="${MERGE_SHA:-}" bash base/tools/credit.sh "$PR" || true
      elif [ "$GMRC" = 2 ] && grep -q "not shorter" git_merge.log; then
        printf 'a shorter proof was merged first\n' > reason.txt
        comment "Not merged: a proof of \`$PID\` at least as short was merged on main meanwhile (the shortest-proof rule is checked again when merging)."
      elif [ "$GMRC" = 2 ] || { [ "$MODE" = new ] && gh api "repos/$REPO/contents/$FPATH?ref=main" >/dev/null 2>&1; }; then
        printf 'already on main: another proof of this problem was merged first\n' > reason.txt
        comment "Not merged: \`$FPATH\` is already on main (someone else's proof was merged first)."
      elif [ "${REMERGE:-0}" -lt 6 ]; then
        # a refused merge is retried by the merger a few minutes later (the check itself is not re-run)
        touch remerge.flag
        if [ "${REMERGE:-0}" = 0 ]; then comment "Accepted. GitHub refused the merge for now (${OUT:0:160}); the merge is retried automatically in a few minutes, nothing for you to do."; fi
      else
        comment "Accepted, but GitHub kept refusing the merge (${OUT:0:200}). A maintainer will merge it; nothing for you to do."
      fi
    } ;;
  rejected) printf '%s\n' "$REASON" > reason.txt   # for the merger: the submission status on the site
    # GitHub allows about 80 comments a minute and 500 an hour (secondary rate limit, whatever the token): rejection comments share one gate on the runner, one per 8 seconds.
    # Over it, a check-proof rejection is shown by its red check, and every rejection (batch ones too) shows its reason on the site (reason.txt), without a comment.
    if comment_gate; then
      comment "**REJECTED**: $REASON. Push a fixed file to this pull request, or move on. [Run]($RUN_URL)"
    else
      echo "REJECTED without a comment (gate): the check and the site show it"
    fi ;;
  *)
    # A fault is ours (a download that failed, a runner problem): re-run the same check, up to 3 attempts.
    if [ "${RUN_ATTEMPT:-1}" -lt 3 ] && gh api -X POST "repos/$REPO/actions/runs/$RUN_ID/rerun" >/dev/null; then
      touch rerun.flag
      comment "**FAULT** (our side, not your proof): $REASON. Re-running the check automatically (attempt $((RUN_ATTEMPT + 1)) of 3). [Run]($RUN_URL)"
    else
      comment "**FAULT** (our side, not your proof): $REASON. Three attempts failed; a maintainer has been notified. Pushing any new commit also re-runs the check. [Run]($RUN_URL)"
    fi ;;
esac
