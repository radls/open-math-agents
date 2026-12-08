# The ordinary capacity comes from the existing runner and disk settings. The
# trusted control file can temporarily request more workers on the same runner.
review_worker_target() {
  TARGET_SLOTS=$SLOTS; TRIAL_END=0
  local mode="" count="" expiry="" extra=""
  local control="$ROOT/base/.github/merger-workers"
  [[ -r "$control" ]] || return 0
  read -r mode count expiry extra < "$control" || return 0
  [[ "$mode" == use && -z "$extra" && "$count" =~ ^[1-9][0-9]$ && "$expiry" =~ ^[1-9][0-9]{9}$ ]] || return 0
  if (( $1 < expiry && count > SLOTS && count <= ${MAX_TRIAL_SLOTS:-48} )); then
    TRIAL_END=$expiry
    TARGET_SLOTS=$(( count < MAXS ? count : MAXS ))
  fi
}

# Some App responses alternate between reset windows. Only pair readings from the same token generation and both reset clocks, at most one minute apart.
# A window's cap is independent; the lowest recent cap governs admissions.
declare -A WINDOW_TIME=() WINDOW_REM=() WINDOW_BURN=() WINDOW_CAP=()
restore_budget_window() {
  local key
  for key in "${!WINDOW_TIME[@]}"; do
    if (( NOWB - WINDOW_TIME[$key] > 60 )); then
      unset 'WINDOW_TIME[$key]' 'WINDOW_REM[$key]' 'WINDOW_BURN[$key]' 'WINDOW_CAP[$key]'
    fi
  done
  PREV_T=${WINDOW_TIME[$WINDOW_KEY]:-0}; PREV_REM=${WINDOW_REM[$WINDOW_KEY]:-}
  PREV_RESET=$reset
  if [[ -n ${WINDOW_BURN[$WINDOW_KEY]:-} ]]; then
    BURN_AVG=${WINDOW_BURN[$WINDOW_KEY]}
  else
    unset BURN_AVG
  fi
}

record_budget_window() {
  local key independent=$CAP
  WINDOW_TIME[$WINDOW_KEY]=$NOWB; WINDOW_REM[$WINDOW_KEY]=$rem
  WINDOW_BURN[$WINDOW_KEY]=${BURN_AVG:-}; WINDOW_CAP[$WINDOW_KEY]=$independent
  for key in "${!WINDOW_CAP[@]}"; do
    (( WINDOW_CAP[$key] >= CAP )) || CAP=${WINDOW_CAP[$key]}
  done
  echo "$(date -u +%H:%M:%S) budget windows: reset $reset, prior age $(( PREV_T ? NOWB - PREV_T : 0 )), independent $independent, allowed $CAP" >> "$ROOT/merger_out.txt"
}

# A lower cap stops new admissions immediately. Older workers in higher-numbered
# slots still hold their leases and finish their verdict, publication and credit.
running_reviews() {
  RUNNING_REVIEWS=0
  local pid
  for pid in "${SPID[@]}"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then RUNNING_REVIEWS=$(( RUNNING_REVIEWS + 1 )); fi
  done
}

can_admit_review_slot() {
  local slot=$1 cap=$SLOTS grant=0 now
  [[ ! -e "$ROOT/budget_low" ]] && (( slot <= TARGET_SLOTS )) || return 1
  if [[ -s "$ROOT/slots_cap" ]]; then read -r cap < "$ROOT/slots_cap" || return 1; fi
  [[ "$cap" =~ ^[1-9][0-9]*$ ]] && (( RUNNING_REVIEWS < cap && RUNNING_REVIEWS < TARGET_SLOTS )) || return 1
  if (( slot <= SLOTS && RUNNING_REVIEWS < SLOTS )); then return 0; fi
  # Additional concurrency can change the first solver on competing files.
  # The same-path ordering trial must cover each additional admission.
  [[ ${OMA_ORDER_MODE:-off} = use ]] || return 1
  # A stopped poller cannot leave extra slots enabled on an old budget sample.
  [[ -s "$ROOT/extra_slots_until" ]] && read -r grant < "$ROOT/extra_slots_until" || return 1
  now=${EPOCHSECONDS:-$(date -u +%s)}
  [[ "$grant" =~ ^[1-9][0-9]{9}$ ]] && (( now < grant && now < TRIAL_END && now < ORDER_END ))
}

# An idle slot can keep its own directory entry for the source's immutable Git pack data. Repacking or removing either repo cannot remove the other's link.
# All indexes, refs, config, working files and new objects stay private.
seed_review_packs() {
  local slot=$1 source=$2 dest=$3 mode limit expiry rest pack name
  local control="$source/.github/merger-pack-slots"
  [[ -r $control ]] && read -r mode limit expiry rest < "$control" || return 0
  [[ $mode == use && -z $rest && $limit =~ ^[1-9][0-9]?$ &&
      $expiry =~ ^[1-9][0-9]{9}$ ]] && (( slot <= limit && ${EPOCHSECONDS:-$(date +%s)} < expiry )) || return 0
  [[ -d $source/.git/objects/pack ]] || return 0
  mkdir -p "$dest/.git/objects/pack" || return 0
  for pack in "$source"/.git/objects/pack/pack-*.pack; do
    name=${pack##*/}
    [[ $name =~ ^pack-[0-9a-f]{40}\.pack$ && -f $pack && ! -L $pack &&
        ! -e "$dest/.git/objects/pack/$name" ]] || continue
    # A missing source, different filesystem or refused link uses normal rsync.
    ln -- "$pack" "$dest/.git/objects/pack/$name" 2>/dev/null || true
  done
}

# Each slot reads historical proofs from Git and writes out the submitted blob before lint or credit.
# A sparse checkout keeps the index and all Git objects while omitting unrelated proof files from the private working tree.
copy_review_checkout() {
  local slot=$1 source="$ROOT/base" dest="$ROOT/base_$1"
  local policy="$source/.github/merger-sparse-slots" mode="" limit="" expiry="" rest=""
  if ! command -v rsync >/dev/null; then rm -rf "$dest" && cp -a "$source" "$dest"; return; fi
  seed_review_packs "$slot" "$source" "$dest"
  if [[ -r "$policy" && -d "$source/.git" ]] &&
      read -r mode limit expiry rest < "$policy" &&
      [[ $mode == use && -z $rest && $limit =~ ^[1-9][0-9]?$ && $expiry =~ ^[1-9][0-9]{9}$ ]] &&
      (( slot <= limit && ${EPOCHSECONDS:-$(date -u +%s)} < expiry )) &&
      [[ $(git -C "$source" config --bool core.sparseCheckout) != true ]]; then
    if rsync -a --delete --delete-excluded --exclude='/proofs/' "$source/" "$dest/" &&
        git -C "$dest" sparse-checkout set --no-cone '/*' '!/proofs/'; then
      echo "$(date -u +%H:%M:%S) merger: prepared sparse checkout for slot $slot" >> "$ROOT/merger_out.txt"
      return 0
    fi
    echo "merger: sparse checkout failed for slot $slot, refreshing the full copy" >&2
  fi
  rsync -a --delete "$source/" "$dest/"
}

# These three programs run on batch-check runners. A maintainer can pin the complete tools tree whose review dependencies they inspected. Any other change, even a new tool, keeps the ordinary full-tree refresh.
# Each slot still uses its own creation time for the 15-minute refresh.
use_reviewed_checkout_revision() {
  local base="$ROOT/base" control="$ROOT/base/.github/merger-checkout-revision"
  local mode pinned expiry extra
  [[ -r $control ]] && read -r mode pinned expiry extra < "$control" || return 0
  [[ $mode == batch-only && -z $extra && $pinned =~ ^[0-9a-f]{40}$ &&
      $TOOLS_REV =~ ^[0-9a-f]{40}$ && $expiry =~ ^[1-9][0-9]{9}$ ]] || return 0
  (( ${EPOCHSECONDS:-$(date -u +%s)} < expiry )) || return 0
  [[ $pinned != "$TOOLS_REV" ]] || return 0
  # A shallow checkout may lack the pinned tree. Never fetch it for this hint.
  if [[ $(git --no-lazy-fetch -C "$base" cat-file -t "$pinned" 2>/dev/null) == tree &&
        $(git --no-lazy-fetch -C "$base" cat-file -t "$TOOLS_REV" 2>/dev/null) == tree ]] &&
      git --no-lazy-fetch -C "$base" diff-tree --quiet --no-renames --ignore-submodules=none \
        "$pinned" "$TOOLS_REV" -- . ':(top,exclude,literal)batch_census.sh' \
        ':(top,exclude,literal)batch_check.sh' ':(top,exclude,literal)batch_check_yml.py'; then
    TOOLS_REV=$pinned
  fi
}

review_disk_free() {
  local report free
  report=$(df -Pm "$ROOT" 2>/dev/null) || return 1
  free=$(awk 'NR == 2 {print $4}' <<< "$report")
  [[ "$free" =~ ^(0|[1-9][0-9]{0,12})$ ]] || return 1
  printf '%s\n' "$free"
}

review_disk_fits() {
  local free
  free=$(review_disk_free) && (( free >= 3072 + $1 ))
}

# One reading per dispatch pass, before a slot can take a queue row. Keep
# the existing reserve for in-flight reviews, credits and the checkpoint.
review_disk_allows_work() {
  if [[ ${REVIEW_DISK_AT:-} != "$NOW" ]]; then
    REVIEW_DISK_AT=$NOW
    REVIEW_DISK_FREE=$(review_disk_free) || REVIEW_DISK_FREE=""
    if [[ -z $REVIEW_DISK_FREE ]] || (( REVIEW_DISK_FREE < 3072 )); then
      if [[ ${REVIEW_DISK_PAUSED:-0} = 0 ]]; then
        echo "merger: pausing new reviews (${REVIEW_DISK_FREE:-unknown} MiB free), active reviews can finish" | tee -a "$ROOT/merger_out.txt" >&2
      fi
      REVIEW_DISK_PAUSED=1
    else
      if [[ ${REVIEW_DISK_PAUSED:-0} = 1 ]]; then
        echo "merger: resuming new reviews ($REVIEW_DISK_FREE MiB free)" | tee -a "$ROOT/merger_out.txt" >&2
      fi
      REVIEW_DISK_PAUSED=0
    fi
  fi
  [[ $REVIEW_DISK_PAUSED = 0 ]]
}

# Both new and reused checkouts can need a full copy's worth of space.
can_prepare_review_slot() {
  review_disk_allows_work || return 1
  local required=$(( 3072 + (${#SYNC_PIDS[@]} + 1) * SZ ))
  if (( REVIEW_DISK_FREE < required )); then
    if (( NOW - ${REVIEW_DISK_COPY_LOG:-0} >= 60 )); then
      REVIEW_DISK_COPY_LOG=$NOW
      echo "merger: deferring checkout copy ($REVIEW_DISK_FREE MiB free, $required MiB needed with reserve)" | tee -a "$ROOT/merger_out.txt" >&2
    fi
    return 1
  fi
  (( $1 > SLOTS )) && [[ ! -d "$ROOT/base_$1" ]] || return 0
  [[ "$NEW_CHECKOUT" = 0 ]] || return 1
  NEW_CHECKOUT=1
}

# Reap each private copy independently. A tools update during a copy leaves
# the older revision recorded, so the dispatcher refreshes it before use.
finish_slot_sync() {
  local slot
  for slot in "${!SYNC_PIDS[@]}"; do
    if [[ ${1:-} != wait ]] && kill -0 "${SYNC_PIDS[$slot]}" 2>/dev/null; then continue; fi
    if wait "${SYNC_PIDS[$slot]}"; then
      SYNCED[$slot]=${SYNC_REVS[$slot]}
      SYNCED_AT[$slot]=$(date +%s)
    else
      SYNC_RETRY[$slot]=$(( $(date +%s) + 30 ))
      echo "merger: checkout refresh failed in slot $slot, will retry" >&2
    fi
    unset "SYNC_PIDS[$slot]" "SYNC_REVS[$slot]"
    if [[ $COLD_SYNC == "$slot" ]]; then COLD_SYNC=""; fi
  done
}

can_overlap_checkout() {
  local control="$ROOT/base/.github/merger-warm-checkouts" mode expiry rest
  (( ${#SYNC_PIDS[@]} == 1 )) && [[ -z $COLD_SYNC && -f "$ROOT/base_$1/.git/HEAD" &&
      -r $control && ${LAST_WARM_CHECK:-} != "$NOW" ]] || return 1
  LAST_WARM_CHECK=$NOW
  read -r mode expiry rest < "$control" && [[ $mode == pair && -z $rest &&
      $expiry =~ ^[1-9][0-9]{9}$ ]] && (( NOW < expiry ))
}

ready_review_slot() {
  local slot=$1
  [[ -z ${SYNC_PIDS[$slot]:-} ]] || return 1
  review_disk_allows_work || return 1
  if [[ -d "$ROOT/base_$slot" && ${SYNCED[$slot]:-} == "$TOOLS_REV" ]] &&
      (( NOW - ${SYNCED_AT[$slot]:-0} < 900 )); then return 0; fi
  (( NOW >= ${SYNC_RETRY[$slot]:-0} )) || return 1
  (( ${#SYNC_PIDS[@]} == 0 )) || can_overlap_checkout "$slot" || return 1
  can_prepare_review_slot "$slot" || return 1
  if [[ ! -f "$ROOT/base_$slot/.git/HEAD" ]]; then COLD_SYNC=$slot; fi
  # A failed copy may have modified the checkout. Never reuse its prior stamp.
  unset 'SYNCED[$slot]' 'SYNCED_AT[$slot]'
  SYNC_REVS[$slot]=$TOOLS_REV
  sync_slot "$slot" & SYNC_PIDS[$slot]=$!
  return 1
}
