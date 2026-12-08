#!/usr/bin/env bash
# Merge an accepted pull request with git when GitHub's merge API refuses this workflow's token ("Resource not accessible by integration").
# Called by tools/verdict_one.sh after its checks passed (one-file rule from the merge ref, head pinned, trusted re-lint, shortest-proof rule). Trusted: never runs pull request code.
# Each merge is one commit on main whose tree is main plus exactly the checked file (the blob at HEAD_SHA), with the pull request's head as second parent so GitHub marks it merged. The commit must change that one path and nothing else; duplicate and shortest-proof rules run again against main at push time. Pushes never force (a moved main means start again).
# Slots leave requests in a spool and wait for the main lock. Whoever takes it fetches main once, builds one merge commit per waiting request on the previous tip (same checks, against the chain tip), pushes once and writes each slot its result. One push starts the workflows on main once. A request whose objects cannot be fetched, or a chain GitHub refuses for any reason other than a moved main, goes back to the slot, which merges alone.
# If GitHub refuses a two-parent push (a token that may not add the head's history), the same tree goes in as a single-parent commit and the pull request is closed with a pointer to it (one-by-one path only).
# Prints the new commit on success. Exit 2: not merged for a rule (already on main, not shorter); 1: failure.
# Needs: REPO PR HEAD_SHA FPATH MODE (new|replace) TITLE; base/ (a checkout of main whose credentials can push).
set -uo pipefail
G="git -C base"
fail() { echo "$1" >&2; exit "${2:-1}"; }
[[ "$PR" =~ ^[0-9]+$ && "$HEAD_SHA" =~ ^[0-9a-f]{40}$ ]] || fail "bad arguments"
[[ "$MODE" = new || "$MODE" = replace ]] || fail "bad mode"
printf '%s' "$FPATH" | grep -Eq "^(proofs|reductions|statements)/[A-Za-z0-9_.'-]+\.lean$" || fail "bad path"
# The checked head must still be current. The optional narrow advertisement still reads the live remote; only a complete positive reply can replace ls-remote. Shadow mode always uses the ordinary read.
verify_current_head() {
  local policy="${GITHUB_WORKSPACE:-}/base/.github/merger-head-reads"
  local slot="${PWD##*/work_}" mode limit expiry extra start matched=no current
  if [[ -n ${GITHUB_WORKSPACE:-} && -r $policy && $slot =~ ^[1-9][0-9]*$ ]] &&
      read -r mode limit expiry extra < "$policy" &&
      [[ ( $mode == use || $mode == shadow ) && -z $extra && $limit =~ ^[1-9][0-9]?$ &&
         $expiry =~ ^[1-9][0-9]{9}$ ]] &&
      (( slot <= limit && ${EPOCHSECONDS:-$(date -u +%s)} < expiry )); then
    start=$(date +%s%3N)
    python3 -I base/tools/verify_writer_head.py && matched=yes
    if [[ $PR == *0 || $matched == no ]]; then
      echo "$(date -u +%H:%M:%S) writer head: $mode #$PR matched=$matched ms=$(( $(date +%s%3N) - start ))" >> "$GITHUB_WORKSPACE/merger_out.txt"
    fi
    [[ $mode != use || $matched != yes ]] || return 0
  else
    mode=ordinary
  fi
  current=$($G ls-remote origin "refs/pull/$PR/head" 2>/dev/null | cut -f1) || return 1
  if [[ $mode == shadow && $matched == yes && $current != "$HEAD_SHA" ]]; then
    echo "$(date -u +%H:%M:%S) writer head: shadow disagreement for #$PR" >> "$GITHUB_WORKSPACE/merger_out.txt"
  fi
  [[ $current == "$HEAD_SHA" ]]
}
verify_current_head || fail "the pull request's head moved"
$G cat-file -e "$HEAD_SHA^{commit}" 2>/dev/null || $G fetch -q --no-tags --depth 1 origin "refs/pull/$PR/head" || fail "cannot fetch the head"
BLOB=$($G rev-parse "$HEAD_SHA:$FPATH" 2>/dev/null) || fail "the file is not in the head"
MSG="${TITLE:-$FPATH} (#$PR)"
ID=(-c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com")
# one merge of a given file at a time on this runner (the merger works several pull requests at once, oldest first):
# two copies of the same proof never race (nor sit in the same chain), and the one taken first (the older) goes first
exec 9> "/tmp/oma-git-merge-$(printf '%s' "$FPATH" | sha1sum | cut -c1-16).lock"; flock -w 600 9 || fail "file locked"
# One push to main at a time on this runner (global lock, taken after the file lock, always in that order: no deadlock).
exec 8> /tmp/oma-git-merge-main.lock
# What GitHub answers when main moved under a push (start again on the new main). Not "rejected" alone: a refusal such
# as a missing permission also says "[remote rejected] ... main" and retrying it ten times changes nothing.
RACE="fetch first|non-fast-forward|failed to update ref|cannot lock|incorrect old value"

# One-by-one merge, used when the group commit hands a request back.
merge_alone() {
  local TRY C OUT MAIN CHANGES TREE RES
  for TRY in 1 2 3 4 5 6 7 8 9 10; do
    flock -w 900 8 || fail "main locked"
    $G fetch -q --no-tags --depth 1 origin main || { flock -u 8; sleep 5; continue; }
    MAIN=$($G rev-parse FETCH_HEAD)
    if $G cat-file -e "$MAIN:$FPATH" 2>/dev/null; then
      [ "$MODE" = replace ] || fail "already on main" 2
      $G show "$MAIN:$FPATH" > gm_old.lean; $G show "$BLOB" > gm_new.lean
      read -r RES _ _ < <(python3 -I base/tools/prooflen.py gm_old.lean gm_new.lean)
      [ "$RES" = shorter ] || fail "not shorter than the proof on main" 2
    fi
    export GIT_INDEX_FILE="$PWD/gm_index"; rm -f "$GIT_INDEX_FILE"
    $G read-tree "$MAIN" && $G update-index --add --cacheinfo "100644,$BLOB,$FPATH" && TREE=$($G write-tree) || fail "cannot build the tree"
    unset GIT_INDEX_FILE
    CHANGES=$($G diff-tree -r --name-status "$MAIN" "$TREE")
    [ "$CHANGES" = "$(printf 'A\t%s' "$FPATH")" ] || [ "$CHANGES" = "$(printf 'M\t%s' "$FPATH")" ] || fail "unexpected change: $CHANGES"
    C=$($G "${ID[@]}" commit-tree "$TREE" -p "$MAIN" -p "$HEAD_SHA" -m "$MSG") || fail "cannot commit"
    if OUT=$($G -c push.negotiate=true push -q origin "$C:refs/heads/main" 2>&1); then echo "$C"; exit 0; fi
    if printf '%s' "$OUT" | grep -qiE "$RACE"; then
      flock -u 8; sleep 1; continue
    fi
    echo "two-parent push refused: ${OUT:0:200}" >&2
    C=$($G "${ID[@]}" commit-tree "$TREE" -p "$MAIN" -m "$MSG") || fail "cannot commit"
    if OUT=$($G push -q origin "$C:refs/heads/main" 2>&1); then
      gh api -X PATCH "repos/$REPO/pulls/$PR" -f state=closed >/dev/null 2>&1 || true
      echo "$C"; exit 0
    fi
    printf '%s' "$OUT" | grep -qiE "fetch first|non-fast-forward" && { flock -u 8; sleep 1; continue; }
    fail "push refused: ${OUT:0:200}"
  done
  fail "main kept moving"
}
[ -n "${OMA_MERGE_ALONE:-}" ] && merge_alone

Q=/tmp/oma-merge-spool; mkdir -p "$Q/req" "$Q/res"
RID="$(date +%s%N).$PR.$$"
# The leader takes this head from this slot's own repository (a local fetch, a fraction of a second) instead of
# fetching it from GitHub again: the ref below points at it, and the request gives the repository's path.
$G update-ref "refs/oma/req/$PR" "$HEAD_SHA" 2>/dev/null || true
MYREPO=$(cd base && git rev-parse --absolute-git-dir 2>/dev/null || echo -)
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$PR" "$HEAD_SHA" "$FPATH" "$MODE" "$$" "$(printf '%s' "$MSG" | base64 -w0)" "$MYREPO" > "$Q/req/.$RID"
mv "$Q/req/.$RID" "$Q/req/$RID"
MAXCHAIN=${OMA_MAX_CHAIN:-60}

# Trusted, expiring rollout for group leaders in work_<slot>. A missing or
# expired instruction uses the established builder on this very same group.
try_group_build() {
  local control="${GITHUB_WORKSPACE:-}/base/.github/merger-group-build"
  local slot="${PWD##*/work_}" mode limit expiry extra
  [[ ${#REQS[@]} -ge $1 && -n ${GITHUB_WORKSPACE:-} && -s $control &&
      $slot =~ ^[1-9][0-9]*$ ]] || return 1
  read -r mode limit expiry extra < "$control" || return 1
  [[ $mode == use && -z $extra && $limit =~ ^[1-9][0-9]?$ &&
      $expiry =~ ^[1-9][0-9]{9}$ ]] && (( slot <= limit && ${EPOCHSECONDS:-$(date -u +%s)} < expiry )) || return 1
  timeout -k 5 30 python3 -I base/tools/group_commits.py "$MAIN" "$Q/req" "${REQS[@]}" > gm_results || return 1
  TIP=$(awk -F '\t' '$2 == "OK" {tip=$3} END {print tip}' gm_results)
  [[ "$TIP" =~ ^[0-9a-f]{40}$ ]]
}

# The original per-request builder also reports individual rule and retry outcomes.
build_group() {
  INDEX_TIP=""
  : > gm_results
  for R in "${REQS[@]}"; do
    IFS=$'\t' read -r P H F M PID B64 SRC < "$Q/req/$R"
    B=$($G rev-parse "$H:$F" 2>/dev/null) || { printf '%s\tALONE\t-\n' "$R" >> gm_results; continue; }
    if $G cat-file -e "$TIP:$F" 2>/dev/null; then
      [ "$M" = replace ] || { printf '%s\tRULE\talready on main\n' "$R" >> gm_results; continue; }
      $G show "$TIP:$F" > gm_old.lean; $G show "$B" > gm_new.lean
      read -r RES _ _ < <(python3 -I base/tools/prooflen.py gm_old.lean gm_new.lean)
      [ "$RES" = shorter ] || { printf '%s\tRULE\tnot shorter than the proof on main\n' "$R" >> gm_results; continue; }
    fi
    if [ "$INDEX_TIP" != "$TIP" ]; then
      rm -f "$IDX"
      GIT_INDEX_FILE="$IDX" $G read-tree "$TIP" || { printf '%s\tALONE\t-\n' "$R" >> gm_results; continue; }
    fi
    # A partial update or a refused commit must rebuild from TIP for the next request.
    INDEX_TIP=""
    TREE=$(GIT_INDEX_FILE="$IDX" $G update-index --add --cacheinfo "100644,$B,$F" && GIT_INDEX_FILE="$IDX" $G write-tree) \
      || { printf '%s\tALONE\t-\n' "$R" >> gm_results; continue; }
    CHANGES=$($G diff-tree -r --name-status "$TIP" "$TREE")
    [ "$CHANGES" = "$(printf 'A\t%s' "$F")" ] || [ "$CHANGES" = "$(printf 'M\t%s' "$F")" ] \
      || { printf '%s\tFAIL\tunexpected change\n' "$R" >> gm_results; continue; }
    C=$(printf '%s' "$B64" | base64 -d | $G "${ID[@]}" commit-tree "$TREE" -p "$TIP" -p "$H") || { printf '%s\tALONE\t-\n' "$R" >> gm_results; continue; }
    printf '%s\tOK\t%s\n' "$R" "$C" >> gm_results; TIP=$C; INDEX_TIP=$C
  done
}

# Waiting workers hold their private Git objects until they receive a result. The temporary reader gets the objects by hash and reconfirms every live head.
# Only this builder and its push may read the workers' object directories.
build_from_slots() {
  local stage head ref pair
  local -a refs=()
  for pair in "${pins[@]}"; do refs+=("refs/pull/${pair%% *}/head"); done
  timeout 15 $G ls-remote --refs origin "${refs[@]}" > gm_remote_heads || return 1
  [[ $(wc -l < gm_remote_heads) -eq ${#pins[@]} ]] || return 1
  for pair in "${pins[@]}"; do
    head=${pair#* }; ref="refs/pull/${pair%% *}/head"
    grep -Fqx -- "$head"$'\t'"$ref" gm_remote_heads || return 1
  done
  timeout 15 $G fetch -q --depth=1 --no-tags origin "+refs/heads/main:refs/oma/main" &&
    MAIN=$($G rev-parse --verify refs/oma/main) || return 1
  stage=$(mktemp -d "$PWD/gm-slots.XXXXXXXX") && git init -q --bare "$stage" &&
    git --git-dir="$stage" config include.path "$MYREPO/config" || return 1
  # The server already owns main and the checked heads. Reproduce the same
  # depth-one boundaries used by the ordinary grouped fetch.
  { echo "$MAIN"; cut -f1 gm_remote_heads; } | sort -u > "$stage/shallow" || return 1
  {
    printf 'update refs/oma/main %s\n' "$MAIN"
    while IFS=$'\t' read -r head ref; do printf 'update %s %s\n' "$ref" "$head"; done < gm_remote_heads
  } | GIT_ALTERNATE_OBJECT_DIRECTORIES="$slot_objects" git --git-dir="$stage" update-ref --stdin || return 1
  T1=$(date +%s.%N)
  GIT_DIR="$stage" GIT_ALTERNATE_OBJECT_DIRECTORIES="$slot_objects" try_group_build "$minimum" || return 1
  push_context=(--no-lazy-fetch --git-dir="$stage")
  push_env=("GIT_ALTERNATE_OBJECT_DIRECTORIES=$slot_objects")
  BUILDER=slots; transfer_note=""
}

transport_retry_mode() {
  local policy="${GITHUB_WORKSPACE:-}/base/.github/merger-transport-retry"
  local slot=$1 mode limit expiry extra
  [[ -n ${GITHUB_WORKSPACE:-} && $slot =~ ^[1-9][0-9]*$ && -r $policy ]] || return 1
  read -r mode limit expiry extra < "$policy" || return 1
  [[ ( $mode == use || $mode == complete ) && -z $extra && $limit =~ ^[1-9][0-9]?$ &&
      $expiry =~ ^[1-9][0-9]{9}$ ]] && (( slot <= limit && ${EPOCHSECONDS:-$(date -u +%s)} < expiry )) || return 1
  printf '%s\n' "$mode"
}

# The private slot stays a complete repository. Only this disposable group repository may fetch filtered objects.
# The group's verified receipts and the ordinary non-forced push share one writer lock on either path.
try_filtered_group() {
  local policy="${GITHUB_WORKSPACE:-}/base/.github/merger-filtered-groups"
  local slot="${PWD##*/work_}" mode limit until slot_limit extra r pr head path change pid title src blob source_slot
  local -a wants=("+refs/heads/main:refs/oma/main") pins=()
  local minimum slot_objects="$MYREPO/objects"
  [[ ${#REQS[@]} -ge 3 && -n ${GITHUB_WORKSPACE:-} && $slot =~ ^[1-9][0-9]*$ && -r $policy ]] || return 1
  read -r mode limit until slot_limit extra < "$policy" || return 1
  case "$mode" in
    use) [[ -z $slot_limit ]] || return 1; minimum=4 ;;
    use-triples) [[ -z $slot_limit ]] || return 1; minimum=3 ;;
    use-small)
      [[ -z $slot_limit ]] || return 1
      if (( ${#REQS[@]} > 7 )); then
        # Only opted-in recovery leaders can try a larger filtered group.
        (( ${#REQS[@]} <= 16 )) && [[ $(transport_retry_mode "$slot") == complete ]] || return 1
      fi
      minimum=4 ;;
    use-slot-objects)
      [[ $slot_limit =~ ^[1-9][0-9]?$ && $limit =~ ^[1-9][0-9]?$ ]] && (( slot_limit <= limit )) || return 1
      # Other leaders keep their existing filtered transfer.
      (( slot <= slot_limit )) || mode=use
      minimum=4 ;;
    *) return 1 ;;
  esac
  [[ ${#REQS[@]} -ge $minimum && -z $extra && $limit =~ ^[1-9][0-9]?$ &&
      $until =~ ^[1-9][0-9]{9}$ ]] && (( slot <= limit && ${EPOCHSECONDS:-$(date -u +%s)} < until )) || return 1
  transfer_note=" filtered-fallback"
  local free
  free=$(df -Pm "$PWD" | awk 'NR == 2 {print $4}') || return 1
  [[ $free =~ ^[0-9]+$ ]] && (( free >= 4096 )) || return 1
  git --no-lazy-fetch --version >/dev/null 2>&1 || return 1
  for r in "${REQS[@]}"; do
    IFS=$'\t' read -r pr head path change pid title src < "$Q/req/$r" || return 1
    source_slot=${src#"$GITHUB_WORKSPACE/base_"}
    [[ $pr =~ ^[1-9][0-9]*$ && $head =~ ^[0-9a-f]{40}$ && $source_slot != "$src" &&
        $source_slot =~ ^[1-9][0-9]*/\.git$ ]] || return 1
    pins+=("$pr $head")
    if [[ $mode == use-slot-objects ]]; then
      [[ $src != *:* && -d $src/objects ]] || return 1
      slot_objects+=":$src/objects"
      continue
    fi
    # The submitting slot has already read this blob. Its ID is only a fetch
    # hint. The builder independently resolves head:path and verifies the diff.
    blob=$(git --git-dir="$src" rev-parse --verify "$head:$path") && [[ $blob =~ ^[0-9a-f]{40}$ ]] || return 1
    wants+=("+refs/pull/$pr/head:refs/oma/heads/$pr" "$blob")
  done
  if [[ $mode == use-slot-objects ]]; then
    build_from_slots; return $?
  fi
  if [[ ! -d $stage ]]; then
    git init -q --bare "$stage" &&
      git --git-dir="$stage" config include.path "$MYREPO/config" &&
      git --git-dir="$stage" config remote.origin.promisor true &&
      git --git-dir="$stage" config remote.origin.partialclonefilter blob:none || return 1
  fi
  timeout 15 git --git-dir="$stage" fetch -q --depth=1 --no-tags --filter=blob:none origin "${wants[@]}" || return 1
  local pin
  for pin in "${pins[@]}"; do
    [[ $(git --git-dir="$stage" rev-parse --verify "refs/oma/heads/${pin%% *}") == "${pin#* }" ]] || return 1
  done
  MAIN=$(git --git-dir="$stage" rev-parse --verify refs/oma/main) || return 1
  T1=$(date +%s.%N)
  GIT_DIR="$stage" try_group_build "$minimum" || return 1
  # Sending a small verified chain must never hydrate an entire partial clone.
  push_context=(--no-lazy-fetch --git-dir="$stage")
  transfer_note=""
  BUILDER=filtered
}

# For two or three requests, one network fetch can finish faster under the
# writer lock than packing the missing heads in separate requesting checkouts.
fetch_small_group() {
  local control="${GITHUB_WORKSPACE:-}/base/.github/merger-small-fetch"
  local slot="${PWD##*/work_}" mode limit expiry extra
  (( ${#REQS[@]} >= 2 && ${#REQS[@]} <= 3 && ${#HEADS[@]} >= 1 && ${#HEADS[@]} <= 2 )) || return 1
  [[ -n ${GITHUB_WORKSPACE:-} && $slot =~ ^[1-9][0-9]*$ && -r $control ]] || return 1
  read -r mode limit expiry extra < "$control" || return 1
  [[ $mode == use && -z $extra && $limit =~ ^[1-9][0-9]?$ && $expiry =~ ^[1-9][0-9]{9}$ ]] &&
    (( slot <= limit && ${EPOCHSECONDS:-$(date -u +%s)} < expiry )) || return 1
  transfer_note=" small-fetch-fallback"
  timeout 15 $G fetch -q --no-tags --depth 1 origin "+refs/heads/main:refs/oma/main" "${HEADS[@]}" 2>/dev/null || return 1
  # A moved remote ref might not have supplied the pinned commit. Let the
  # ordinary fetch recover the exact objects from the requesting checkout.
  local request number head rest
  for request in "${REQS[@]}"; do
    IFS=$'\t' read -r number head rest < "$Q/req/$request" &&
      $G cat-file -e "$head^{commit}" 2>/dev/null || return 1
  done
  transfer_note=" small-fetch"
}

prepare_group() {
  HEADS=(); LOCAL=()
  for R in "${REQS[@]}"; do
    IFS=$'\t' read -r P H F M PID B64 SRC < "$Q/req/$R"
    $G cat-file -e "$H^{commit}" 2>/dev/null && continue
    HEADS+=("refs/pull/$P/head"); LOCAL+=("$P"$'\t'"${SRC:--}")
  done
  if ! fetch_small_group; then
    # One or two missing heads come from the requesting slots (local, under a second each). More: one batched fetch from GitHub with main (one round trip), because each local fetch packs a ~400 MB repository in series (~1 s per head, 10-21 s per chain).
    if [ "${#LOCAL[@]}" -le 2 ]; then
      HEADS=()
      for L in "${LOCAL[@]}"; do
        P=${L%%$'\t'*}; SRC=${L#*$'\t'}
        { [ "$SRC" != - ] && [ -d "$SRC" ] && $G fetch -q --no-tags --depth 1 "file://$SRC" "refs/oma/req/$P" 2>/dev/null; } || HEADS+=("refs/pull/$P/head")
      done
    fi
    $G fetch -q --no-tags --depth 1 origin "+refs/heads/main:refs/oma/main" "${HEADS[@]}" 2>/dev/null \
      || $G fetch -q --no-tags --depth 1 origin "+refs/heads/main:refs/oma/main" || return 1
  fi
  MAIN=$($G rev-parse refs/oma/main); TIP=$MAIN; T1=$(date +%s.%N)
  BUILDER=index
  if try_group_build 4; then BUILDER=group; else TIP=$MAIN; build_group; fi
}

# Retain one bounded diagnostic when a group hands requests back to individual
# writers. The worker clears its private Git log before its next review.
log_individual_fallback() {
  local log="${GITHUB_WORKSPACE:-}/merger_out.txt" slot="${PWD##*/work_}"
  [[ -n ${GITHUB_WORKSPACE:-} && -f $log && $slot =~ ^[1-9][0-9]*$ ]] || return 0
  printf '%s writer fallback: %d/%d individual, slot=%s, builder=%s, reason=%s\n' \
    "$(date -u +%H:%M:%S)" "$1" "${#REQS[@]}" "$slot" "$BUILDER" "$2" >> "$log" || :
}

# The filtered checkout owns the verified merge commits and changed trees. Fetch their existing parents into the ordinary checkout and copy only the new Git objects across.
# The retry can then send the exact same tip from a full store.
prepare_complete_push() (
  set -o pipefail
  local free
  free=$(df -Pm "$PWD" | awk 'NR == 2 {print $4}') || return 1
  [[ $free =~ ^[0-9]+$ ]] && (( free >= 4096 )) || return 1
  timeout 25 $G fetch -q --no-tags --no-write-fetch-head --depth=1 origin "${refs[@]}" || return 1
  printf '%s\n' "$TIP" "^$MAIN" "${exclude_heads[@]}" |
    timeout 15 env "${push_env[@]}" $G "${push_context[@]}" pack-objects --revs --stdout |
    timeout 15 $G index-pack --stdin >/dev/null
)

# A transport failure can arrive before or after the receiver updates main. Under the writer lock, confirm this exact chain or retry that same chain once.
# A different main or submitted head always takes the usual fallback.
recover_group_transport() {
  local slot="${PWD##*/work_}" mode request pr head rest lookup live
  local -a refs=(refs/heads/main) pins=() exclude_heads=()
  local pass retry_note=" retried-push"
  [[ $BUILDER == filtered ]] && mode=$(transport_retry_mode "$slot") || return 1
  case "$OUT" in *"403"*|*"HTTP 429"*|*"remote rejected"*|*"unpack failed"*|*"non-fast-forward"*|*"protected branch"*) return 1 ;; esac
  case "$OUT" in *"RPC failed"*|*"hung up unexpectedly"*|*"timed out"*) ;; *) return 1 ;; esac
  for request in "${REQS[@]}"; do
    IFS=$'\t' read -r pr head rest < "$Q/req/$request" || return 1
    [[ $pr =~ ^[1-9][0-9]*$ && $head =~ ^[0-9a-f]{40}$ ]] || return 1
    refs+=("refs/pull/$pr/head"); pins+=("$head"$'\t'"refs/pull/$pr/head"); exclude_heads+=("^$head")
  done
  # Check again after fetching full objects. The first attempt may have reached
  # GitHub during the fetch, or a contributor may have changed their head.
  for pass in 1 2; do
    lookup=$(timeout 6 $G ls-remote --refs origin "${refs[@]}") || return 1
    live=$(awk -F'\t' '$2 == "refs/heads/main" {print $1}' <<< "$lookup")
    if [[ $live == "$TIP" ]]; then transfer_note=" confirmed-push"; return 0; fi
    [[ $live == "$MAIN" ]] || return 1
    for head in "${pins[@]}"; do grep -Fqx -- "$head" <<< "$lookup" || return 1; done
    if [[ $mode != complete || $pass == 2 ]] || (( ${#REQS[@]} < 8 )); then break; fi
    prepare_complete_push || return 1
    push_context=(--no-lazy-fetch); push_env=(); retry_note=" complete-retry"
  done
  # Never rebuild or force: even a delayed first push and this retry can only
  # publish one set of commits. Recheck main if the second reply is lost too.
  [[ $(transport_retry_mode "$slot") == "$mode" ]] || return 1
  if timeout 15 env "${push_env[@]}" $G "${push_context[@]}" -c push.negotiate=true push -q origin "$TIP:refs/heads/main" >/dev/null 2>&1; then
    transfer_note=$retry_note; return 0
  fi
  lookup=$(timeout 6 $G ls-remote --refs origin refs/heads/main) || return 1
  [[ $lookup == "$TIP"$'\t'refs/heads/main ]] || return 1
  transfer_note=" confirmed-push"
}

# The leader, holding the main lock: every live request in the spool (oldest first, at most MAXCHAIN) in one push.
lead() {
  local TRY REQS R P H F M PID B64 SRC MAIN TIP C TREE CHANGES RES OUT HEADS INDEX_TIP BUILDER N=0 IDX="$PWD/gm_index_lead"
  local stage="$PWD/gm-filtered.git" transfer_note="" complete_objects=0 individual reason push_refused
  local leader_slot="${PWD##*/work_}"
  [[ $leader_slot =~ ^[1-9][0-9]*$ ]] || leader_slot=unknown
  BUILDER=unprepared
  local -a push_context=() push_env=()
  find "$Q/res" -type f -mmin +30 -delete 2>/dev/null   # results nobody came back for
  for TRY in 1 2 3 4 5 6 7 8 9 10; do
    REQS=()
    for R in $(ls "$Q/req" 2>/dev/null | grep -v '^\.' | sort | head -n "$MAXCHAIN"); do
      IFS=$'\t' read -r P H F M PID B64 SRC < "$Q/req/$R" 2>/dev/null || { rm -f "$Q/req/$R"; continue; }
      kill -0 "$PID" 2>/dev/null || { rm -f "$Q/req/$R"; continue; }   # its slot gave up (timeout): not merged for it
      REQS+=("$R")
    done
    [ "${#REQS[@]}" -gt 0 ] || return 0
    # At most one group push every PUSH_GAP seconds (base/.github/merger-push-gap overrides; 0 disables): a burst of merge pushes swamped GitHub's event pipeline (push workflows did not run, dispatches answered 502). Requests that arrive meanwhile join the same chain.
    if [ "$TRY" = 1 ]; then
      local gap last wait_s
      gap=$(tr -cd '0-9' < base/.github/merger-push-gap 2>/dev/null); gap=${gap:-${OMA_PUSH_GAP:-60}}
      last=$(cat /tmp/oma-last-group-push 2>/dev/null | tr -cd '0-9'); last=${last:-0}
      wait_s=$(( last + gap - $(date +%s) ))
      if (( wait_s > 0 )); then
        sleep "$wait_s"
        continue   # re-read the spool: the chain has grown while we waited
      fi
    fi
    # main and every head not here yet, in one fetch
    T0=$(date +%s.%N)
    push_context=(); push_env=(); transfer_note=""
    if (( complete_objects )) || ! try_filtered_group; then
      prepare_group || { sleep 5; continue; }
      if (( complete_objects )); then transfer_note=" pack-retry"; fi
    fi
    T2=$(date +%s.%N)
    reason=unbuilt-request; push_refused=0
    if [ "$TIP" != "$MAIN" ]; then
      # push.negotiate: find what GitHub already has through the fetch protocol, which sees refs/pull/*, so the heads'
      # trees and blobs (already on GitHub) are not sent again; without it a chain of ten merges uploaded ten trees
      if OUT=$(env "${push_env[@]}" $G "${push_context[@]}" -c push.negotiate=true push -q origin "$TIP:refs/heads/main" 2>&1) || recover_group_transport; then
        date +%s > /tmp/oma-last-group-push
        N=$(grep -c $'\tOK\t' gm_results)
        echo "group commit: $N merges in one push ($TIP) fetch=$(echo "$T1 - $T0" | bc)s build=$(echo "$T2 - $T1" | bc)s push=$(echo "$(date +%s.%N) - $T2" | bc)s builder=$BUILDER$transfer_note slot=$leader_slot requests=${#REQS[@]}" >&2
      elif [[ ( $BUILDER == filtered || $BUILDER == slots ) && $OUT == *"from promisor remote"* && $OUT == *"unpack failed"* ]]; then
        # The receiver rejected this incomplete pack. Re-read main and rebuild
        # with the ordinary checkout before returning individual receipts.
        complete_objects=1
        echo "filtered transfer: incomplete pack refused, retrying the group" >&2
        continue
      elif printf '%s' "$OUT" | grep -qiE "$RACE"; then
        sleep 1; continue   # main moved (a push from elsewhere): the whole chain again on the new main
      else
        case "$OUT" in
          *"shallow update not allowed"*) reason=shallow-update ;;
          *"unpack failed"*|*"missing necessary objects"*) reason=incomplete-pack ;;
          *"403"*|*"protected branch"*|*"repository rule"*) reason=policy-refusal ;;
          *"timed out"*|*"RPC failed"*|*"hung up unexpectedly"*) reason=transport ;;
          *) reason=other-refusal ;;
        esac
        echo "group push refused: ${OUT:0:200}" >&2
        push_refused=1
      fi
    fi
    individual=0
    while IFS=$'\t' read -r R S X; do
      if (( push_refused )) && [[ $S == OK ]]; then S=ALONE; X=-; fi
      [[ $S != ALONE ]] || individual=$((individual + 1))
      printf '%s\t%s\n' "$S" "$X" > "$Q/res/.$R"; mv "$Q/res/.$R" "$Q/res/$R"; rm -f "$Q/req/$R"
    done < gm_results
    (( individual == 0 )) || log_individual_fallback "$individual" "$reason"
    return 0
  done
  log_individual_fallback "${#REQS[@]}" attempts-exhausted
  for R in "${REQS[@]}"; do printf 'ALONE\t-\n' > "$Q/res/.$R"; mv "$Q/res/.$R" "$Q/res/$R"; rm -f "$Q/req/$R"; done
}

for ROUND in 1 2 3 4 5 6 7 8 9 10 11 12; do
  flock -w 900 8 || { rm -f "$Q/req/$RID"; fail "main locked"; }
  [ -f "$Q/res/$RID" ] || lead
  flock -u 8
  if [ -f "$Q/res/$RID" ]; then
    IFS=$'\t' read -r S X < "$Q/res/$RID"; rm -f "$Q/res/$RID"
    case "$S" in
      OK) echo "$X"; exit 0 ;;
      RULE) fail "$X" 2 ;;
      FAIL) fail "$X" ;;
      *) merge_alone ;;
    esac
  fi
done
rm -f "$Q/req/$RID"; merge_alone
