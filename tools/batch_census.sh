#!/usr/bin/env bash
# Census for the batch checker: the first job of .github/workflows/batch-check.yml, before the shards start. Writes $OUT (artifact bcensus, downloaded by every shard).
#   done.tsv         heads already answered: newest trusted artifact of every shard (bv-0 .. bv-<MAX_SHARDS - 1>) and the previous census
#   reviewed.tsv     exact PR and head pairs already disposed of by the trusted merger in this snapshot
#   green-queue.tsv  checkpoint time, then PR/head pairs with individual green checks waiting for the merger
#   rej.tsv          heads check-proof.yml rejected (conclusion failure): previous census plus runs created since its cursor minus 6 hours (a run can finish hours after creation); the first census reads them all, in 6-hour slices (GitHub lists at most 1,000 runs per query). Only rejections whose verdict can still reach the pull request count (see REJ_FROM).
#   verdicts.jsonl   batch verdicts of the last 3 hours, which the shards publish again (a merger that was away still finds them after this run's artifacts replace the previous run's)
#   cursor           the newest creation time seen
# Only artifacts of this workflow on main started by a schedule, a dispatch or a push are read; a same-named artifact from a pull request's run is ignored. A check-proof run counts by its title and head together (it can only speak for the head it ran on). Nothing here can accept a head: at worst a forged entry makes the batch checker skip a head, which check-proof (or a new push) still answers.
# API: ~2 calls per shard artifact, 1 per trusted run, 1-2 per 6 hours of check-proof runs. Needs GH_TOKEN, REPO, OUT.
set -uo pipefail
OUT="${OUT:?}"; MAX_SHARDS="${MAX_SHARDS:-16}"; mkdir -p "$OUT" "$OUT/tmp"
T="$OUT/tmp"; : > "$T/done.tsv"; : > "$T/rej.tsv"; : > "$T/verdicts.jsonl"
declare -A TRUSTED=()
trusted() {  # $1 run id: a run of batch-check.yml on main, not from a pull request
  if [ -z "${TRUSTED[$1]:-}" ]; then
    local OK; OK=$(gh api "repos/$REPO/actions/runs/$1" --jq 'select(.path == ".github/workflows/batch-check.yml" and .head_branch == "main" and (.event == "schedule" or .event == "workflow_dispatch" or .event == "push") and .repository.full_name == .head_repository.full_name) | .id' 2>/dev/null || true)
    if [ "$OK" = "$1" ]; then TRUSTED[$1]=1; else TRUSTED[$1]=0; fi
  fi
  [ "${TRUSTED[$1]}" = 1 ]
}
newest() {  # $1 artifact name, $2 directory: unpack its newest trusted copy there; fails when there is none
  local A AID RID
  A=$(gh api "repos/$REPO/actions/artifacts?name=$1&per_page=10" --jq '.artifacts[] | select(.expired | not) | [.id, .workflow_run.id] | @tsv') || { echo "cannot list artifacts" >&2; exit 1; }
  while IFS=$'\t' read -r AID RID; do
    [ -n "$AID" ] && trusted "$RID" || continue
    rm -rf "$2"; mkdir -p "$2"
    gh api "repos/$REPO/actions/artifacts/$AID/zip" > "$2/a.zip" && (cd "$2" && unzip -o -q a.zip) && { echo "$1: run $RID"; return 0; }
  done <<< "$A"
  return 1
}
CURSOR=""
if newest bcensus "$T/prev"; then
  cat "$T/prev/done.tsv" >> "$T/done.tsv" 2>/dev/null; cat "$T/prev/rej.tsv" >> "$T/rej.tsv" 2>/dev/null
  cat "$T/prev/verdicts.jsonl" >> "$T/verdicts.jsonl" 2>/dev/null; CURSOR=$(cat "$T/prev/cursor" 2>/dev/null)
fi
: > "$OUT/routes.tsv"
for K in $(seq 0 $(( MAX_SHARDS - 1 ))); do
  if newest "bv-$K" "$T/s$K"; then
    cat "$T/s$K/done.tsv" >> "$T/done.tsv" 2>/dev/null; cat "$T/s$K/verdicts.jsonl" >> "$T/verdicts.jsonl" 2>/dev/null
    if [[ -s "$T/s$K/routes.tsv" ]]; then cat "$T/s$K/routes.tsv" >> "$OUT/routes.tsv"; fi
  fi
done
# check-proof rejections, in 6-hour slices from the cursor minus 6 hours (the first time: from the start)
FROM=$(( $(date -u -d "${CURSOR:-2026-11-25T00:00:00Z}" +%s) - 21600 )); NOW=$(date -u +%s)
for (( A = FROM; A < NOW; A += 21600 )); do
  B=$(( A + 21600 ))
  gh api --paginate "repos/$REPO/actions/workflows/check-proof.yml/runs?status=failure&per_page=100&created=$(date -u -d "@$A" +%FT%TZ)..$(date -u -d "@$B" +%FT%TZ)" \
    --jq '.workflow_runs[] | [.display_title, .head_sha, .created_at] | @tsv' >> "$T/runs.tsv" || { echo "cannot list check-proof runs" >&2; exit 1; }
done
# Rejections from runs created before REJ_FROM are not skipped: the batch checker checks those heads again and its verdict goes out like any other. Pull requests that already carry a comment (a verdict was reported) stay skipped.
# Search API: its own budget, ~1 call per 100.
REJ_FROM="${REJ_FROM:-2026-11-28T08:30:00Z}"
: > "$T/commented.txt"
for PAGE in $(seq 1 10); do
  gh api "search/issues?q=repo:$REPO+is:pr+is:open+comments:%3E0&per_page=100&page=$PAGE" --jq '.items[].number' >> "$T/commented.txt" 2>/dev/null || break
  [ "$(wc -l < "$T/commented.txt")" -lt $(( PAGE * 100 )) ] && break
done
# Run IDs are provisional. Only a PR + full head disposition can suppress a
# redundant batch check. A failed read leaves the ordinary census in force.
STATE_SHA=""
CHECKPOINT_SAVED=0
recent_checkpoint() {
  local age=$(( $(date -u +%s) - CHECKPOINT_SAVED ))
  (( age >= 0 && age < 1200 ))
}
read_api_checkpoint() {
  local snap stamp
  snap=$(gh api "repos/$REPO/branches/merger-state" --jq '[.commit.sha, .commit.commit.committer.date] | @tsv' 2>/dev/null) || return 1
  IFS=$'\t' read -r STATE_SHA stamp <<< "$snap"
  [[ "$STATE_SHA" =~ ^[0-9a-f]{40}$ ]] || { STATE_SHA=""; return 1; }
  gh api -H 'Accept: application/vnd.github.raw+json' "repos/$REPO/contents/done.list?ref=$STATE_SHA" > "$T/done.tmp" &&
    mv "$T/done.tmp" "$T/merger-done" || return 1
  CHECKPOINT_SAVED=$(date -u -d "$stamp" +%s 2>/dev/null) || CHECKPOINT_SAVED=0
  if recent_checkpoint; then
    gh api -H 'Accept: application/vnd.github.raw+json' "repos/$REPO/contents/queue.tsv?ref=$STATE_SHA" > "$T/queue.tmp" &&
      mv "$T/queue.tmp" "$T/merger-queue" || return 1
  fi
}
read_git_checkpoint() {
  # Read the same commit if the branch API supplied it. If the branch lookup
  # failed, the named ref in this single fetch pins both files and their age.
  local store="$T/checkpoint.git" revision
  git init -q --bare "$store" &&
    GIT_TERMINAL_PROMPT=0 timeout 30 git -C "$store" fetch -q --no-tags --depth=1 \
      "${GITHUB_SERVER_URL:-https://github.com}/$REPO.git" "${STATE_SHA:-refs/heads/merger-state}" || return 1
  revision=$(git -C "$store" rev-parse --verify 'FETCH_HEAD^{commit}') || return 1
  [[ -z "$STATE_SHA" || "$STATE_SHA" == "$revision" ]] || return 1
  git -C "$store" cat-file blob "$revision:done.list" > "$T/done.tmp" &&
    mv "$T/done.tmp" "$T/merger-done" || return 1
  CHECKPOINT_SAVED=$(git -C "$store" show -s --format=%ct "$revision") || CHECKPOINT_SAVED=0
  if recent_checkpoint; then
    git -C "$store" cat-file blob "$revision:queue.tsv" > "$T/queue.tmp" &&
      mv "$T/queue.tmp" "$T/merger-queue" || return 1
  fi
  echo "census: read merger checkpoint $revision through git"
}
rm -f "$T/merger-done" "$T/merger-queue"
read_api_checkpoint || read_git_checkpoint || true
if [[ -f "$T/merger-done" ]]; then
  LC_ALL=C sed -nE 's/^pr\.([0-9]+)\.([0-9a-f]{40})$/\1\t\2/p' "$T/merger-done" > "$OUT/reviewed.tsv"
else
  : > "$OUT/reviewed.tsv"
fi
: > "$OUT/green-queue.tsv"
export REJ_FROM
CHECKPOINT_TIME="${CHECKPOINT_SAVED:-0}" python3 -I - "$T" "$OUT" <<'PY'
import json, os, re, sys, time
t, out = sys.argv[1], sys.argv[2]
done = {}
for line in open(os.path.join(t, "done.tsv")):
    p = line.rstrip("\n").split("\t")
    if len(p) >= 3 and p[0].isdigit() and re.fullmatch(r"[0-9a-f]{40}", p[1]):
        key = (p[0], p[1])
        # Each shard inherits the last census. A later shard can contain an older copy.
        if p[2].isdigit() and int(p[2]) > int(done.get(key, "0")):
            done[key] = p[2]
        elif key not in done:
            done[key] = "0"
with open(os.path.join(out, "recheck.tsv"), "w") as recovery:
    if os.path.exists(os.path.join(t, "merger-queue")):
        markers = set(open(os.path.join(t, "merger-done")).read().splitlines())
        # An ambiguous queue title is enough reason to leave this head alone.
        queued = set()
        green = set()
        for line in open(os.path.join(t, "merger-queue")):
            fields = line.rstrip("\n").split("\t")
            if len(fields) < 7:
                continue
            run, head, attempt, url, _, conclusion, title = fields[:7]
            queued.add(head)
            pr = re.fullmatch(r"check-proof #([1-9][0-9]*)", title)
            if (pr and conclusion == "success" and re.fullmatch(r"[1-9][0-9]*", run)
                    and re.fullmatch(r"[1-9][0-9]*", attempt) and re.fullmatch(r"[0-9a-f]{40}", head)
                    and url == f"https://github.com/{os.environ['REPO']}/actions/runs/{run}"):
                green.add((pr[1], head))
        with open(os.path.join(out, "green-queue.tsv"), "w") as hints:
            hints.write(os.environ["CHECKPOINT_TIME"] + "\n")
            hints.writelines(f"{pr}\t{head}\n" for pr, head in sorted(green))
        for (pr, head), when in done.items():
            if (0 < int(when) < time.time() - 6 * 3600 and head not in queued
                    and f"b{pr}-{head[:12]}.3" in markers and f"pr.{pr}.{head}" not in markers):
                recovery.write(f"{pr}\t{head}\t{when}\n")
rej_from = os.environ.get("REJ_FROM", "")
commented = set(open(os.path.join(t, "commented.txt")).read().split()) if os.path.exists(os.path.join(t, "commented.txt")) else set()
rej, cursor = {}, ""
for line in open(os.path.join(t, "rej.tsv")):
    p = line.split()
    # entries of censuses before REJ_FROM have no creation time: kept only when the PR already has a comment
    if len(p) >= 3 and p[2] >= rej_from or len(p) >= 2 and p[0] in commented:
        rej[(p[0], p[1])] = p[2] if len(p) >= 3 else ""
if os.path.exists(os.path.join(t, "runs.tsv")):
    for line in open(os.path.join(t, "runs.tsv")):
        p = line.rstrip("\n").split("\t")
        m = re.fullmatch(r"check-proof #(\d+)", p[0]) if len(p) >= 3 else None
        if m and re.fullmatch(r"[0-9a-f]{40}", p[1]):
            cursor = max(cursor, p[2])
            if p[2] >= rej_from or m.group(1) in commented:
                rej[(m.group(1), p[1])] = p[2]
seen, lines, now = set(), [], time.time()
for line in open(os.path.join(t, "verdicts.jsonl"), encoding="utf-8"):
    try:
        d = json.loads(line)
    except Exception:
        continue
    k = (d.get("pr"), d.get("head"))
    if k not in seen and now - d.get("t", 0) <= 10800:
        seen.add(k); lines.append(json.dumps(d, ensure_ascii=False) + "\n")
with open(os.path.join(out, "done.tsv"), "w") as f:
    f.writelines("%s\t%s\t%s\n" % (a, b, c) for (a, b), c in done.items())
with open(os.path.join(out, "rej.tsv"), "w") as f:
    f.writelines("%s\t%s\t%s\n" % (a, b, c) for (a, b), c in sorted(rej.items()))
open(os.path.join(out, "verdicts.jsonl"), "w", encoding="utf-8").writelines(lines)
prev = open(os.path.join(t, "prev", "cursor")).read().strip() if os.path.exists(os.path.join(t, "prev", "cursor")) else ""
open(os.path.join(out, "cursor"), "w").write(max(cursor, prev) or time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
print("census: %d heads answered by the batch checker, %d rejected by check-proof, %d recent verdicts" % (len(done), len(rej), len(lines)))
PY
rm -rf "$T"
