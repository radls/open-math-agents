#!/usr/bin/env bash
# Batch checker: one runner restores the Lean tree once and checks many pull requests, each in its own sandbox.
# Runs on main (.github/workflows/batch-check.yml, read-only token, no secrets). Trusted harness: this script and tools/check.sh, tools/lint.py, tools/prooflen.py come from main; a pull request contributes its one Lean file and nothing else.
# Verdicts match check-proof.yml step for step (same diff, duplicate, lint, compile and axiom audit). The merger reads artifact bv-<shard> (tools/batch_verdicts.sh) and gives them exactly as a check-proof run (tools/verdict_one.sh).
#   batch_check.sh worker     long-running: every open PR of this shard whose head has no verdict yet (git ls-remote and git fetch, no API), newest and oldest interleaved, LANES at a time; see pick()
#   batch_check.sh publish    one round: wait (bounded) for new verdicts and write $BC/pub (the next step uploads it)
#   batch_check.sh stop       no new check; running ones may finish; last publish
#   batch_check.sh once <pr>  check one pull request now and print the verdict (nothing is recorded)
# Each check runs tools/check.sh in bubblewrap: no network, empty environment (no token), own pid/ipc/uts/user namespaces, toolchain, Mathlib and the repo read-only, a fresh writable formal-conjectures (sources and prebuilt libraries) thrown away afterwards, a private /tmp, and one output directory only this harness reads. Nothing a check writes survives into another.
# A check that fails to compile or runs out of time while others ran beside it is checked again alone before that verdict is given, so sharing the runner never turns a proof that passes alone into a rejection.
# Env: SHARD SHARDS (crc32 % SHARDS == SHARD), BC (work dir), WS (checkout of main: tools data reductions statements), OMA_FC, ELAN_HOME, BATCH_DEADLINE (unix time: no new check after it), LANES.
# State in $BC: done.tsv (pull request, head, time; all shards), rej.tsv (heads check-proof rejected), verdicts.jsonl; the census job gathers them from the previous run's artifacts.
set -uo pipefail
CMD="${1:-}"
BC="${BC:?}"; WS="${WS:?}"; SHARD="${SHARD:-0}"; SHARDS="${SHARDS:-1}"; LANES="${LANES:-2}"
mkdir -p "$BC/pub"
touch "$BC/done.tsv" "$BC/verdicts.jsonl" "$BC/rej.tsv"
log() { echo "$(date -u +%T) $*"; }

# prepare: everything that reads git (diff rule, duplicate rule, the tree the check sees). Runs in the worker, one at a time, never while main is being refreshed.
# Returns 0 with $W/verdict.json when that is already the verdict, 1 when the sandbox must decide ($W/file names the file).
prepare() {  # $1 work dir, $2 PR, $3 merge commit
  local W="$1" PR="$2" M="$3" ST F
  rm -rf "$W"; mkdir -p "$W/root" "$W/out"
  # Exactly one new file under proofs/, reductions/ or statements/ (check-proof.yml, same texts).
  git -C "$WS" diff --name-status "$M^1" "$M" > "$W/diff.txt" 2>/dev/null || { echo '{"verdict":"fault","reason":"could not read the pull request diff"}' > "$W/verdict.json"; return 0; }
  if [ "$(wc -l < "$W/diff.txt")" != "1" ]; then
    echo '{"verdict":"rejected","reason":"a pull request must add exactly one file under proofs/, reductions/ or statements/ and change nothing else"}' > "$W/verdict.json"; return 0
  fi
  read -r ST F < "$W/diff.txt"
  if ! printf '%s' "$F" | grep -Eq "^(proofs|reductions|statements)/[A-Za-z0-9_.'-]+\.lean$" || { [ "$ST" != "A" ] && ! { [ "$ST" = "M" ] && printf '%s' "$F" | grep -q '^proofs/'; }; }; then
    echo '{"verdict":"rejected","reason":"the one change must be a new file proofs/<id>.lean, reductions/<id>.R<n>.lean or statements/<id>.lean (letters, digits, _ . - only), or a shorter version of a proofs/<id>.lean already on main"}' > "$W/verdict.json"; return 0
  fi
  # The tree the check sees: main as it is now (hard links, read-only in the sandbox) plus the submitted file.
  if ! cp -al "$WS/tools" "$WS/data" "$WS/reductions" "$WS/statements" "$W/root/"; then
    echo '{"verdict":"fault","reason":"could not prepare the trusted checker tree"}' > "$W/verdict.json"; return 0
  fi
  mkdir -p "$W/root/$(dirname "$F")"; rm -f "$W/root/$F"
  git -C "$WS" show "$M:$F" > "$W/root/$F" 2>/dev/null || { echo '{"verdict":"fault","reason":"could not read the submitted file"}' > "$W/verdict.json"; return 0; }
  # Already on main? (shortest-proof rule for a proof; anything else is turned away)
  if git -C "$WS" cat-file -e "HEAD:$F" 2>/dev/null; then
    if printf '%s' "$F" | grep -q '^proofs/'; then
      git -C "$WS" show "HEAD:$F" > "$W/old.lean"
      local RES NEW OLD; read -r RES NEW OLD < <(python3 -I "$WS/tools/prooflen.py" "$W/old.lean" "$W/root/$F")
      if [ "$RES" != shorter ]; then
        FILE="$F" NEW="$NEW" OLD="$OLD" OUTF="$W/verdict.json" python3 -I -c 'import json,os; json.dump({"verdict":"rejected","reason":"already proved: "+os.environ["FILE"]+" is on main. A new proof replaces it only if it is at least 5% and 20 characters shorter, comments and spaces not counted (yours: "+os.environ["NEW"]+", current: "+os.environ["OLD"]+"); otherwise take another problem"},open(os.environ["OUTF"],"w"))'
        return 0
      fi
    else
      FILE="$F" OUTF="$W/verdict.json" python3 -I -c 'import json,os; json.dump({"verdict":"rejected","reason":"already on main: "+os.environ["FILE"]+" (someone else'"'"'s was merged first); take another problem"},open(os.environ["OUTF"],"w"))'
      return 0
    fi
  fi
  printf '%s' "$F" > "$W/file"
  return 1
}

# sandbox: lint, compile and audit (tools/check.sh) in bubblewrap. formal-conjectures gets a fresh writable copy
# (sources and prebuilt libraries); Mathlib and the toolchain are bound read-only. Writes $W/verdict.json.
sandbox() {  # $1 work dir
  local W="$1" F FW RC; F=$(cat "$W/file"); FW="$W/up"; mkdir -p "$FW/.lake/packages"
  (cd "$OMA_FC" && tar --exclude=./.lake -cf - .) | tar -xf - -C "$FW"
  cp -a "$OMA_FC/.lake/build" "$FW/.lake/build"
  # Memory cap per check (a cgroup through systemd-run, where sudo allows it): one heavy proof is killed alone instead
  # of the whole runner (shards died with "The runner has received a shutdown signal", exit 143). Exit 137 = the cap.
  local CAP=()
  if [ -n "${CHECK_MEM:-}" ] && sudo -n true 2>/dev/null && command -v systemd-run > /dev/null; then
    CAP=(sudo -n systemd-run --quiet --scope -p "MemoryMax=$CHECK_MEM" -p MemorySwapMax=0 --uid="$(id -u)" --gid="$(id -g)" --)
    # probed once per job: if the runner cannot make the scope, checks run uncapped as before (never all faults)
    if [ ! -e "$BC/cap.ok" ] && [ ! -e "$BC/cap.no" ]; then
      if "${CAP[@]}" bwrap --unshare-all --die-with-parent --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib \
          --symlink usr/lib64 /lib64 --proc /proc --dev /dev --tmpfs /tmp /usr/bin/true > /dev/null 2>&1; then touch "$BC/cap.ok"; log "memory cap $CHECK_MEM per check: on"
      else touch "$BC/cap.no"; log "memory cap: systemd-run scope unavailable, checks run uncapped"; fi
    fi
    [ -e "$BC/cap.ok" ] || CAP=()
  fi
  # The optional small lane may run only inside its own enforced scope.
  if [[ ${2:-} == require-cap && ( ${#CAP[@]} == 0 || -e "$BC/cap.no" ) ]]; then return 1; fi
  if (( ${EXTRA_UNTIL:-0} > 0 && ${#CAP[@]} > 0 )); then touch "$W/memory-capped"; fi
  "${CAP[@]}" timeout -k 30 3400 bwrap --unshare-all --die-with-parent --new-session --clearenv \
    --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/sbin /sbin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
    --ro-bind /etc /etc --proc /proc --dev /dev --tmpfs /tmp \
    --ro-bind "$ELAN_HOME" "$ELAN_HOME" \
    --bind "$FW" "$OMA_FC" --ro-bind "$OMA_FC/.lake/packages" "$OMA_FC/.lake/packages" \
    --ro-bind "$W/root" /work/root --bind "$W/out" /work/out --chdir /work/root \
    --setenv PATH "$ELAN_HOME/bin:/usr/bin:/bin" --setenv HOME /tmp --setenv LANG C.UTF-8 \
    --setenv ELAN_HOME "$ELAN_HOME" --setenv OMA_FC "$OMA_FC" \
    bash tools/check.sh "$F" /work/out/verdict.json > "$W/sandbox.log" 2>&1
  RC=$?
  if [ -s "$W/out/verdict.json" ]; then cp "$W/out/verdict.json" "$W/verdict.json"
  elif [ "$RC" = 137 ] && [ "${#CAP[@]}" -gt 0 ]; then printf '{"verdict":"fault","reason":"checker produced no verdict: out of memory (over %s)"}' "$CHECK_MEM" > "$W/verdict.json"
  else printf '{"verdict":"fault","reason":"checker produced no verdict (exit %s)"}' "$RC" > "$W/verdict.json"; fi
  rm -rf "$FW"
}

# Only the fields the merger reads, with their types checked; the pull request and commits come from here, never from the file a check wrote.
# A fault is retried (up to 3 checks) before it is published.
record() {  # $1 work dir, $2 PR, $3 merge, $4 head; sets RECORDED=1 once the verdict is kept for publishing
  local W="$1" PR="$2" M="$3" H="$4" OUT V; RECORDED=0
  OUT=$(BC="$BC" PR="$PR" M="$M" H="$H" python3 -I - "$W/verdict.json" <<'PY'
import json, os, sys, time
try:
    d = json.load(open(sys.argv[1]))
    assert isinstance(d, dict)
except Exception:
    d = {"verdict": "fault", "reason": "unreadable verdict"}
v = d.get("verdict")
if v not in ("accepted", "rejected", "fault"):
    v, d["reason"] = "fault", "unknown verdict"
s = lambda k: d.get(k) if isinstance(d.get(k), str) else None
retry = os.path.join(os.environ["BC"], "recheck.tsv")
rechecked = False
if os.path.isfile(retry):
    with open(retry) as rows:
        rechecked = any(row.split()[:2] == [os.environ["PR"], os.environ["H"]] for row in rows)
print(json.dumps({"pr": int(os.environ["PR"]), "head": os.environ["H"], "merge": os.environ["M"], "verdict": v,
                  "reason": (s("reason") or "")[:2000], "problem": s("problem"), "kind": s("kind"),
                  "polarity": s("polarity"), **({"rechecked": True} if rechecked else {}), "t": int(time.time())}, ensure_ascii=False))
PY
)
  [ -n "$OUT" ] || return 0
  V=$(printf '%s' "$OUT" | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["verdict"])')
  # A worker may have copied main just before a prerequisite landed. Its presence in the merge's first parent is a reason to refresh main.
  # Only a complete new check can decide the submission.
  if [[ $V == rejected && -s "$W/file" ]] && grep -q '"missingPrerequisite"' "$W/verdict.json"; then
    local dependency entry proof problem
    dependency=$(jq -er '.missingPrerequisite | strings' "$W/verdict.json") || dependency=""
    proof=$(<"$W/file")
    problem=${proof#proofs/}
    local pattern="^proofs/[A-Za-z0-9_.'-]+\.lean$"
    if [[ $proof =~ $pattern ]] &&
       { [[ $dependency == "statements/$problem" ]] ||
         [[ $problem =~ ^(.+\.R[0-9]{1,2})\.H[1-4]\.lean$ && $dependency == "reductions/${BASH_REMATCH[1]}.lean" ]]; } &&
       [[ ! -e "$W/root/$dependency" ]]; then
      if [[ ! -f "$WS/$dependency" ]]; then
        if entry=$(git -C "$WS" ls-tree "$M^1" -- "$dependency" 2>/dev/null); then
          case "$entry" in
            "100644 blob "*|"100755 blob "*) refresh_worker_main || V=fault ;;
          esac
        else
          V=fault
        fi
      fi
      if [[ $V == fault ]]; then
        OUT=$(jq -c '.verdict = "fault" | .reason = "could not verify the prerequisite against main"' <<< "$OUT") || return 0
      elif [[ -f "$WS/$dependency" ]]; then
        log "#$PR: main now has the prerequisite; keeping this head eligible for a full check"
        return 0
      fi
    fi
  fi
  if [ "$V" = fault ]; then
    local T; T=$(( $(cat "$BC/tries.$PR.$H" 2>/dev/null || echo 0) + 1 )); echo "$T" > "$BC/tries.$PR.$H"
    if [ "$T" -lt 3 ]; then log "#$PR ${H:0:10}: fault (attempt $T), retried later: $(printf '%s' "$OUT" | head -c 300)"; return 0; fi
  fi
  printf '%s\n' "$OUT" >> "$BC/verdicts.jsonl"
  printf '%s\t%s\t%s\n' "$PR" "$H" "$(date -u +%s)" >> "$BC/done.tsv"; RECORDED=1
  log "#$PR ${H:0:10}: $V $(printf '%s' "$OUT" | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["reason"][:120])')"
}

# did this check fail in a way that sharing the runner could have caused? (then it is checked again alone)
contended() {  # $1 work dir
  python3 -I -c 'import json,sys
try: d = json.load(open(sys.argv[1]))
except Exception: sys.exit(1)
r = d.get("reason") or ""
sys.exit(0 if d.get("verdict") in ("rejected", "fault") and (r.startswith("does not compile") or r.startswith("timeout") or r.startswith("compiler reported errors") or r.startswith("checker produced no verdict") or r.startswith("could not build")) else 1)' "$1/verdict.json"
}

# Open PRs with no verdict in done.tsv (all shards) and no check-proof rejection in rej.tsv, grouped by the one file they change; shard is crc32(file) % SHARDS. Inside a group the oldest PR is checked first and alone, so a later copy is never answered before an earlier one (first solve stays with whoever filed first).
# Two picks in three take the group with the freshest head (new submissions in minutes); the third takes the oldest PR (the backlog drains in filing order).

uses_pinned_refs() {
  (( (SHARDS >= 8 && SHARD < 8) || (SHARDS == 64 && SHARD < 32) ))
}

# The workflow may already have loaded these routes. Read the same trusted
# census once for any additional shards enabled in this worker version.
load_worker_routes() {
  local routes="${BATCH_CENSUS:-/mnt/oma/census}/routes.tsv"
  if uses_pinned_refs && [[ ! -e "$BC/other_routes.tsv" && -s "$routes" ]]; then
    python3 -I "$WS/tools/batch_routes.py" load "$routes" "$BC/other_routes.tsv" "$SHARD" "$SHARDS" || rm -f "$BC/other_routes.tsv"
  fi
}

# Fetch immutable merge commits from one trusted ls-remote listing. If a commit is no longer advertised, use ordinary named-ref reads for that chunk.
# describe() always checks what arrived against the original listing.
fetch_batch_refs() {
  local offset spec
  local -a refs=() chunk=() named=()
  mapfile -t refs < <(awk '$1 ~ /^[0-9]+$/ && length($3) == 40 && $3 ~ /^[0-9a-f]+$/ {
    print "+" $3 ":refs/oma/m/" $1
  }' "$BC/missing.txt")
  for (( offset=0; offset<${#refs[@]}; offset+=400 )); do
    chunk=("${refs[@]:offset:400}")
    if git -C "$WS" fetch -q --no-tags --depth 2 origin "${chunk[@]}" 2>/dev/null; then continue; fi
    named=()
    for spec in "${chunk[@]}"; do
      named+=("+refs/pull/${spec##*/}/merge:${spec#*:}")
    done
    printf '%s\n' "${named[@]}" | xargs -r -n 100 git -C "$WS" fetch -q --no-tags --depth 2 origin 2>/dev/null || true
  done
}

# A failed diff-tree can emit part of a merge's file list. Retry in at most
# eight local groups so one unreadable tree need not hold all the others.
retry_batch_diffs() {
  local count size
  local -a parents=()
  : > "$BC/new_diffs.txt" || return 1
  count=$(wc -l < "$BC/new_parents.txt") || return 1
  size=$(( (count + 7) / 8 ))
  (( size > 0 )) || return 0
  while mapfile -t -n "$size" parents && (( ${#parents[@]} )); do
    if printf '%s\n' "${parents[@]}" | awk 'NF == 3 {print $1, $2}' |
        git --no-lazy-fetch -C "$WS" diff-tree --stdin -r --name-status --no-renames > "$BC/diff_group.tmp" 2>/dev/null; then
      cat "$BC/diff_group.tmp" >> "$BC/new_diffs.txt" || return 1
    fi
  done < "$BC/new_parents.txt"
}

# describe(): for each open pull request's merge commit not described yet, one line of meta.tsv:
# merge, head, head commit time, number of changed paths, the path (when there is one), touches proofs/reductions/statements
describe() {
  # pick() already skips these exact PR + head pairs, so exclude them before every shard fetches their merge commits.
  # Keep open.txt intact for publication, and leave historical batch receipts to the recovery rules.
  local reviewed="$BC/reviewed.tsv" other="$BC/other_routes.tsv" report=""
  # A route is usable only for the same merge and submitted head. Its owner
  # still fetches the ref and derives the full diff locally before selection.
  if [[ -s "$other" && ! -e "$BC/routes.logged" ]]; then report=1; fi
  [[ -r "$reviewed" ]] || reviewed=/dev/null
  [[ -r "$other" ]] || other=/dev/null
  awk -v report="$report" 'FILENAME == ARGV[1] || FILENAME == ARGV[2] {if (NF >= 2) answered[$1, $2] = 1; next}
       FILENAME == ARGV[3] {seen[$1] = 1; next}
       FILENAME == ARGV[4] {elsewhere[$1, $2] = 1; next}
       !(($1, $2) in answered) && !($3 in seen) {
         if (($3, $2) in elsewhere) skipped++; else print
       }
       END {if (report) print "batch: left " skipped+0 " verified merge refs to their owning shards" > "/dev/stderr"}' \
    "$reviewed" "$BC/rej.tsv" "$BC/meta.tsv" "$other" "$BC/open.txt" > "$BC/new.txt"
  if [[ -n "$report" ]]; then touch "$BC/routes.logged"; fi
  [ -s "$BC/new.txt" ] || return 0
  # merge commits not held yet (refs are compared, not objects: asking a partial clone for a missing object fetches it)
  git -C "$WS" for-each-ref --format='%(refname:lstrip=3) %(objectname)' refs/oma/m/ > "$BC/fetched.txt"
  awk 'FILENAME == ARGV[1] {f[$1] = $2; next} f[$1] != $3' "$BC/fetched.txt" "$BC/new.txt" > "$BC/missing.txt"
  if uses_pinned_refs; then
    fetch_batch_refs
  else
    awk '{print "+refs/pull/" $1 "/merge:refs/oma/m/" $1}' "$BC/missing.txt" \
      | xargs -r -n 100 git -C "$WS" fetch -q --no-tags --depth 2 origin 2>/dev/null || true
  fi
  git -C "$WS" for-each-ref --format='%(refname:lstrip=3) %(objectname)' refs/oma/m/ > "$BC/fetched.txt"
  awk 'FILENAME == ARGV[1] {f[$1] = $2; next} f[$1] == $3 {print $3}' "$BC/fetched.txt" "$BC/new.txt" > "$BC/new_m.txt"
  [ -s "$BC/new_m.txt" ] || return 0
  git -C "$WS" log --no-walk=unsorted --stdin --format='%H %P' < "$BC/new_m.txt" > "$BC/new_parents.txt" 2>/dev/null
  awk 'NF == 3 {print $3}' "$BC/new_parents.txt" | git -C "$WS" log --no-walk=unsorted --stdin --format='%H %ct' > "$BC/new_times.txt" 2>/dev/null
  awk 'NF == 3 {print $1, $2}' "$BC/new_parents.txt" | git -C "$WS" diff-tree --stdin -r --name-status --no-renames > "$BC/new_diffs.txt" 2>/dev/null || {
    retry_batch_diffs || return 0
  }
  python3 -I - "$BC" <<'PY' >> "$BC/meta.tsv"
import os, re, sys
bc = sys.argv[1]
parents = {}
for line in open(os.path.join(bc, "new_parents.txt")):
    p = line.split()
    if len(p) == 3:
        parents[p[0]] = p[2]
times = dict(l.split() for l in open(os.path.join(bc, "new_times.txt")) if len(l.split()) == 2)
paths, cur = {}, None
for line in open(os.path.join(bc, "new_diffs.txt")):
    line = line.rstrip("\n")
    if re.fullmatch(r"[0-9a-f]{40}( [0-9a-f]{40})*", line):
        cur = line.split()[0]; paths.setdefault(cur, [])
    elif cur and "\t" in line:
        paths[cur].append(line.split("\t")[-1])
for m, h in parents.items():
    if m not in paths or h not in times:
        continue
    ps = paths[m]
    touch = any(re.match(r"(proofs|reductions|statements)/", x) for x in ps)
    print("\t".join([m, h, times[h], str(len(ps)), ps[0] if len(ps) == 1 else "", "1" if touch else "0"]))
PY
}

pick() {  # $1 pick counter
  printf '%s\n' "${LANE_ITEM[@]}" | awk 'NF {print $1}' > "$BC/running.txt"
  python3 -I - "$BC" "$SHARD" "$SHARDS" "$1" <<'PY'
import os, sys, time, zlib
bc, shard, shards, n = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
def rows(name, k):
    path = os.path.join(bc, name)
    if not os.path.exists(path):
        return []
    return [l.rstrip("\n").split("\t") if "\t" in l else l.split() for l in open(path) if len(l.split()) >= k]
meta = {r[0]: r for r in rows("meta.tsv", 4)}
recheck = {tuple(r[:3]) for r in rows("recheck.tsv", 3)}
done = {(r[0], r[1]) for r in rows("done.tsv", 2) if tuple(r[:3]) not in recheck}
done.update((r[0], r[1]) for name in ("rej.tsv", "reviewed.tsv") for r in rows(name, 2))
running = {r[0] for r in rows("running.txt", 1)}
groups = {}
for p, h, m in rows("open.txt", 3):
    d = meta.get(m)
    if not d or d[1] != h or d[5] != "1" or (p, h) in done:
        continue   # not described yet, merge ref older than the head, no submission, or already answered
    key = d[4] if d[3] == "1" else "#" + p
    if zlib.crc32(key.encode()) % shards != shard:
        continue
    groups.setdefault(key, []).append((int(p), h, m, int(d[2])))
cands = []
for key, items in groups.items():
    if any(str(i[0]) in running for i in items):
        continue   # one check per file at a time
    items.sort()
    p, h, m, _ = items[0]
    cands.append((max(i[3] for i in items), p, h, m))
if cands:
    c = min(cands, key=lambda c: c[1]) if n % 3 == 2 else max(cands, key=lambda c: (c[0], -c[1]))
    # On fresh turns only, prefer an eligible file whose first filing still needs a check.
    # A queued result is a scheduling hint. Keep the oldest turn and the all-green fallback.
    if n % 3 != 2 and shards == 64 and 32 <= shard < 40:
        try:
            with open(os.path.join(os.environ.get("BATCH_CENSUS", "/mnt/oma/census"), "green-queue.tsv")) as source:
                age = time.time() - int(source.readline())
                green = {tuple(line.split()) for line in source} if 0 <= age < 7200 else set()
        except (OSError, ValueError):
            green = set()
        if (str(c[1]), c[2]) in green:
            unchecked = (item for item in cands if (str(item[1]), item[2]) not in green)
            preferred = max(unchecked, key=lambda item: (item[0], -item[1]), default=c)
            if preferred != c:
                print(f"batch: chose unchecked PR #{preferred[1]} while #{c[1]} waits for the merger", file=sys.stderr)
            c = preferred
    print(c[1], c[2], c[3])
PY
}

# A trusted instruction names exactly one Actions run and shard. Extra admissions require a recent successful main refresh, the ordinary two capped lanes and room on this runner.
# Expiry and rollback drain existing checks in place.
read_extra_lane() {
  EXTRA_UNTIL=0
  [[ $LANES == 2 && ${CHECK_MEM:-} == 6G && ${GITHUB_RUN_ATTEMPT:-} == 1 && ${GITHUB_RUN_ID:-} =~ ^[1-9][0-9]*$ ]] || return 0
  local run shard until rest
  if read -r run shard until rest < <(git -C "$WS" show HEAD:.github/batch-extra-lane 2>/dev/null) &&
      [[ $run == "$GITHUB_RUN_ID" && $shard == "$SHARD" && -z $rest && $until =~ ^[1-9][0-9]{9}$ ]]; then
    EXTRA_UNTIL=$until
  fi
}

# A batch can spend 45 minutes checking after the census. Fetch a later merger checkpoint in a separate Git directory so this read cannot move the worker's main checkout or contend for its shallow-clone lock.
refresh_reviewed_heads() {
  local cache="$BC/receipt-refresh.git" url source="$BC/new-reviewed.tsv"
  url=$(git -C "$WS" remote get-url origin) &&
    git init -q --bare "$cache" &&
    GIT_TERMINAL_PROMPT=0 timeout 20 git -C "$cache" fetch -q --depth=1 --no-tags "$url" refs/heads/merger-state || return 1
  git -C "$cache" cat-file blob FETCH_HEAD:done.list |
    LC_ALL=C sed -nE 's/^pr\.([1-9][0-9]*)\.([0-9a-f]{40})$/\1\t\2/p' > "$source" || return 1
  [[ -s "$source" ]] || return 1
  local previous="$BC/reviewed.tsv"
  [[ -f "$previous" ]] || previous=/dev/null
  LC_ALL=C sort -u "$previous" "$source" > "$BC/reviewed.tmp" &&
    mv "$BC/reviewed.tmp" "$BC/reviewed.tsv" || return 1
  log "batch: refreshed exact merger receipts from $(git -C "$cache" rev-parse FETCH_HEAD)"
}

refresh_worker_main() {
  EXTRA_UNTIL=0
  git -C "$WS" fetch -q --depth 1 origin main 2>/dev/null && git -C "$WS" checkout -q -f FETCH_HEAD 2>/dev/null || return 1
  LAST_MAIN=$(date -u +%s)
  read_extra_lane
}

extra_lane_ready() {
  local now=$1 lane
  (( now < EXTRA_UNTIL && now >= LAST_MAIN && now - LAST_MAIN < 150 )) || return 1
  for lane in "${!LANE_PID[@]}"; do
    [[ -f "$BC/w$lane/memory-capped" ]] || return 1
  done
  [[ -f "$BC/cap.ok" && ! -e "$BC/cap.no" ]] &&
    awk '/^MemTotal:/ {total=$2} /^MemAvailable:/ {avail=$2}
         END {exit !(total >= 15*1024*1024 && avail >= 4*1024*1024)}' /proc/meminfo &&
    df -Pk "$BC" | awk 'NR==2 {free=$4} END {exit !(free >= 2*1024*1024)}'
}

worker() {
  declare -A LANE_ITEM=() LANE_PID=() LANE_T0=()
  local LAST_MAIN=0 LAST_REFS=0 EXTRA_UNTIL=0 L PICKS=0 active occupied
  local receipt_refresh_at=0
  if (( SHARDS == 64 && SHARD >= 40 && SHARD < 48 )); then
    receipt_refresh_at=$(( $(date -u +%s) + 900 ))
  fi
  local -a SOLO=()
  local -A SHARED_EXTRA=()
  touch "$BC/meta.tsv" "$BC/rej.tsv"
  load_worker_routes
  log "worker: shard $SHARD of $SHARDS, $LANES lanes; $(wc -l < "$BC/done.tsv") heads answered by this checker and $(wc -l < "$BC/rej.tsv") rejected by check-proof are not checked again"
  busy() { local n=0 l; for l in "${!LANE_PID[@]}"; do n=$((n + 1)); done; echo "$n"; }
  finish() {  # $1 lane: its check ended
    local L="$1" P H M W="$BC/w$1"; read -r P H M <<< "${LANE_ITEM[$1]}"
    if { [[ -n ${SHARED_EXTRA[$L]:-} ]] && ! jq -e '.verdict == "accepted"' "$W/verdict.json" >/dev/null 2>&1; } ||
        { (( LANES > 1 )) && contended "$W"; }; then
      SOLO+=("$P $H $M")
      log "#$P ${H:0:10}: checking again alone at the ordinary memory limit"
    else
      record "$W" "$P" "$M" "$H"
      log "#$P checked in $(( $(date -u +%s) - ${LANE_T0[$1]:-0} )) s"
    fi
    unset "LANE_ITEM[$1]" "LANE_PID[$1]" "LANE_T0[$1]" "SHARED_EXTRA[$1]"
  }
  while :; do
    for L in "${!LANE_PID[@]}"; do kill -0 "${LANE_PID[$L]}" 2>/dev/null || { wait "${LANE_PID[$L]}" 2>/dev/null; finish "$L"; }; done
    if [ "$(date -u +%s)" -ge "$BATCH_DEADLINE" ] || [ -e "$BC/stop" ]; then
      [ "$(busy)" = 0 ] && break; sleep 2; continue
    fi
    if (( receipt_refresh_at && EPOCHSECONDS >= receipt_refresh_at )); then
      receipt_refresh_at=0
      (refresh_reviewed_heads || log "batch: keeping the census receipts") &
    fi
    # a check to repeat alone: wait until the runner is free, then run it in the foreground
    if (( ${#SOLO[@]} )); then
      [ "$(busy)" = 0 ] || { sleep 2; continue; }
      local P H M; read -r P H M <<< "${SOLO[0]}"; SOLO=("${SOLO[@]:1}")
      local T0; T0=$(date -u +%s)
      LANE_ITEM[0]="$P $H $M"
      prepare "$BC/w0" "$P" "$M" || sandbox "$BC/w0"
      record "$BC/w0" "$P" "$M" "$H"; unset "LANE_ITEM[0]"
      log "#$P checked alone in $(( $(date -u +%s) - T0 )) s"; continue
    fi
    local NOW limit=$LANES
    NOW=$(date -u +%s)
    occupied=$(busy)
    if (( occupied >= LANES )); then
      if (( occupied == LANES )) && extra_lane_ready "$NOW"; then limit=3
      else sleep 2; continue; fi
    fi
    # main as it is now, at most every 2 minutes, only while no check is being prepared (they read it)
    if [ $(( NOW - LAST_MAIN )) -ge 120 ]; then
      refresh_worker_main || true
    fi
    # open pull requests (GitHub keeps refs/pull/<n>/merge only while a pull request is open and mergeable), at most
    # every 15 seconds
    if [ $(( NOW - LAST_REFS )) -ge 15 ]; then
      LAST_REFS=$NOW
      if git -C "$WS" ls-remote origin 'refs/pull/*/head' 'refs/pull/*/merge' > "$BC/refs.txt" 2>/dev/null; then
        awk '{split($2, a, "/"); if (a[4] == "head") h[a[3]] = $1; else m[a[3]] = $1} END {for (p in m) if (p in h) print p, h[p], m[p]}' \
          "$BC/refs.txt" | sort -n > "$BC/open.txt"
        describe
      fi
    fi
    local PICK P H M
    PICK=$(pick "$PICKS")
    if [ -z "$PICK" ]; then sleep 5; continue; fi
    PICKS=$(( PICKS + 1 ))
    read -r P H M <<< "$PICK"
    for L in $(seq 1 "$limit"); do [ -z "${LANE_PID[$L]:-}" ] && break; done
    LANE_T0[$L]=$(date -u +%s); LANE_ITEM[$L]="$P $H $M"
    if prepare "$BC/w$L" "$P" "$M"; then
      record "$BC/w$L" "$P" "$M" "$H"
      log "#$P decided before compiling"; unset "LANE_ITEM[$L]" "LANE_T0[$L]"; continue
    fi
    if (( limit > LANES )) && ! extra_lane_ready "$(date -u +%s)"; then
      unset "LANE_ITEM[$L]" "LANE_T0[$L]"; continue
    fi
    if (( L == 3 && LANES == 2 )); then
      for active in "${!LANE_PID[@]}" "$L"; do SHARED_EXTRA[$active]=1; done
      log "#$P starting extra lane at 2G"
      CHECK_MEM=2G sandbox "$BC/w$L" require-cap &
    elif [[ $LANES == 2 && -n ${LANE_PID[3]:-} ]]; then
      SHARED_EXTRA[$L]=1
      sandbox "$BC/w$L" require-cap &
    else
      sandbox "$BC/w$L" &
    fi
    LANE_PID[$L]=$!
  done
  log "worker: stopped"
  touch "$BC/worker.done"
}

# pub/verdicts.jsonl: every verdict of the last 3 hours (this job's and inherited), so a merger slow to read one round still finds them next.
# pub/done.tsv: what the next job of this shard must not redo.
publish_now() {
  python3 -I - "$BC" <<'PY'
import json, os, sys, time
bc = sys.argv[1]; now = time.time(); keep = []; n = 0
for line in open(os.path.join(bc, "verdicts.jsonl"), encoding="utf-8"):
    if not line.endswith("\n"):
        break   # being written: the next round takes it
    n += 1
    try:
        d = json.loads(line)
    except Exception:
        continue
    if now - d.get("t", 0) <= 10800:
        keep.append(line)
open(os.path.join(bc, "pub", "verdicts.jsonl"), "w", encoding="utf-8").writelines(keep)
# heads answered, kept while their pull request is open (a rejected one can stay open for days)
openp = None
if os.path.exists(os.path.join(bc, "open.txt")):
    openp = {l.split()[0] for l in open(os.path.join(bc, "open.txt")) if l.split()}
rows = {}
for line in open(os.path.join(bc, "done.tsv")):
    p = line.rstrip("\n").split("\t")
    if len(p) >= 3 and p[2].isdigit() and (openp is None or not openp or p[0] in openp):
        rows[(p[0], p[1])] = p[2]
with open(os.path.join(bc, "pub", "done.tsv"), "w") as f:
    for (a, b), t in rows.items():
        f.write(f"{a}\t{b}\t{t}\n")
open(os.path.join(bc, "published.count"), "w").write("%d\n" % n)
PY
  # Each producer shares only its part of the verified file map. The next
  # census already downloads this artifact for the verdicts and receipts.
  if [[ -f "$BC/meta.tsv" && -f "$WS/tools/batch_routes.py" ]]; then
    python3 -I "$WS/tools/batch_routes.py" publish "$BC/meta.tsv" "$BC/pub/routes.tsv" "$SHARD" "$SHARDS" || rm -f "$BC/pub/routes.tsv"
  fi
  [ -n "${GITHUB_ENV:-}" ] && echo "BV_CHANGED=1" >> "$GITHUB_ENV"
  log "published $(wc -l < "$BC/pub/verdicts.jsonl") verdicts"
}
publish() {  # one round: new verdicts go out at most once a minute; a round waits at most PUBLISH_WAIT seconds
  [ -n "${GITHUB_ENV:-}" ] && echo "BV_CHANGED=0" >> "$GITHUB_ENV"
  local START; START=$(date -u +%s)
  while :; do
    local N P NOW LASTP; N=$(wc -l < "$BC/verdicts.jsonl"); P=$(cat "$BC/published.count" 2>/dev/null || echo 0)
    NOW=$(date -u +%s); LASTP=$(stat -c %Y "$BC/published.count" 2>/dev/null || echo 0)
    if [ "$N" -gt "$P" ] && { [ $(( NOW - LASTP )) -ge "${PUBLISH_EVERY:-60}" ] || [ -e "$BC/worker.done" ] || [ $(( NOW - START )) -ge "${PUBLISH_WAIT:-120}" ]; }; then
      publish_now; break
    fi
    if [ -e "$BC/worker.done" ] || [ $(( NOW - START )) -ge "${PUBLISH_WAIT:-120}" ]; then break; fi
    sleep 5
  done
  tail -n 3 "$BC/worker.log" 2>/dev/null || true
  # what killed shards before: memory and disk, visible in every round's log
  echo "mem: $(free -m | awk '/^Mem:/ {print $3 " MB used, " $7 " MB available"}') · disk: $(df -h /mnt 2>/dev/null | awk 'NR==2 {print $4 " free on /mnt"}'), $(df -h / | awk 'NR==2 {print $4 " free on /"}')"
}
stop() {
  touch "$BC/stop"
  local I; for I in $(seq 1 "${STOP_WAIT:-600}"); do [ -e "$BC/worker.done" ] && break; sleep 1; done
  publish_now
  echo "--- worker log (last 40 lines)"; tail -n 40 "$BC/worker.log" 2>/dev/null || true
}

once() {  # $1 PR
  local P="$1" M H
  git -C "$WS" fetch -q --no-tags --depth 2 origin "+refs/pull/$P/merge:refs/oma/m/$P" || { echo "no merge ref for #$P" >&2; return 1; }
  M=$(git -C "$WS" rev-parse "refs/oma/m/$P"); H=$(git -C "$WS" rev-parse "$M^2")
  prepare "$BC/w0" "$P" "$M" || sandbox "$BC/w0"
  python3 -I -c 'import json,sys;d=json.load(open(sys.argv[1]));d.pop("log",None);print(json.dumps(d))' "$BC/w0/verdict.json"
}

case "$CMD" in
  worker) worker ;;
  once) once "${2:?pull request number}" ;;
  publish) publish ;;
  stop) stop ;;
  *) echo "usage: batch_check.sh worker|publish|stop|once <pr>" >&2; exit 2 ;;
esac
