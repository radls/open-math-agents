#!/usr/bin/env bash
# Compile one submitted proof against the pinned formal-conjectures and audit its axioms.
# Usage: tools/check.sh proofs/<id>.lean [verdict.json]
# Needs OMA_FC = a formal-conjectures checkout at the commit in data/catalog.json, with the Mathlib cache.
set -uo pipefail
FILE="$1"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# The script later cds into formal-conjectures, so a relative verdict path would land there instead of where the caller looks.
if [ -n "${2:-}" ]; then OUT="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"; else OUT=/dev/stdout; fi
FC="${OMA_FC:-$ROOT/.oma/formal-conjectures}"
LINT="$(python3 -I "$ROOT/tools/lint.py" "$FILE" "$ROOT/data/catalog.json")"; LINT_OK=$?
# Keep only the log's end: one argv may not exceed 128 KB, and a long compiler log made python fail to start (empty verdict for a proof that merely failed).
emit() { local L="${3:-}"; [ "${#L}" -le 6000 ] || L="${L: -6000}"
  python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); d.update(verdict=sys.argv[2], reason=sys.argv[3], log=sys.argv[4][-6000:]); print(json.dumps(d, ensure_ascii=False))' "$LINT" "$1" "$2" "$L" > "$OUT"; }
if [ $LINT_OK -ne 0 ]; then emit rejected "lint: $(python3 -I -c 'import json,sys;print("; ".join(json.loads(sys.argv[1])["errors"]))' "$LINT")"; exit 1; fi
field() { python3 -I -c 'import json,sys;print(json.loads(sys.argv[1])[sys.argv[2]])' "$LINT" "$1"; }
MODULE="$(field imports)"; THM="$(field theorem)"
WANT="$(python3 -I -c 'import json;print(json.load(open("'"$ROOT"'/data/catalog.json"))["meta"]["upstreamCommit"])')"
HAVE="$(git -C "$FC" rev-parse HEAD 2>/dev/null || echo none)"
[ "$HAVE" = "$WANT" ] || { emit fault "formal-conjectures checkout is at $HAVE, expected $WANT (run tools/oma.sh setup)"; exit 2; }
cd "$FC"
# Keep Bash's glob order: two historical filenames can map to the same Lean
# module. Feed the paths on stdin so large catalogues never hit the argv limit.
prepare_library() {
  local source="$ROOT/$1" library=$2 prefix=$3
  [ -d "$source" ] || return 0
  mkdir -p "$library" || return 1
  printf '%s\0' "$source"/*.lean | python3 -I -c '
import os, re, shutil, sys
library, prefix = sys.argv[1:]
for raw in sys.stdin.buffer.read().split(b"\0"):
    if raw and os.path.exists(raw):
        name = os.fsdecode(os.path.basename(raw))[:-5]
        module = prefix + re.sub(r"[^A-Za-z0-9]", "_", name) + ".lean"
        shutil.copyfile(raw, os.path.join(library, module))
' "$library" "$prefix" || return 1
  grep -q "name = \"$library\"" lakefile.toml ||
    printf '\n[[lean_lib]]\nname = "%s"\nglobs = ["%s.+"]\n' "$library" "$library" >> lakefile.toml
}
if ! prepare_library reductions OMAReductions R_ || ! prepare_library statements OMAStatements S_; then
  emit fault "could not prepare merged Lean modules"
  exit 2
fi
TYPE="$(field type)"
if [ "$MODULE" != "Mathlib" ]; then
  # Build only what the submission imports (one problem, or a chain of merged reductions). 20 minutes, so with 30 for the submission the check ends inside the job's 60-minute limit.
  LOG="$(timeout 1200 lake build "$MODULE" 2>&1)" || { emit fault "could not build imported module $MODULE" "$LOG"; exit 2; }
fi
SUB="OMASubmission_$$.lean"
# A problem that asks for a value: audit with the placeholder's value skipped (tools/oma_audit.lean).
SKIP="$(python3 -I -c 'import json,sys;print(" ".join(json.loads(sys.argv[1]).get("skipAxiomsOf") or []))' "$LINT")"
# Statement guard: `type_of% @X` elaborates with namespace OMA open, so a file that declares its own OMA.X (or a lemma X in a reduction namespace) would prove that and still pass the axiom audit.
# Appended after the file, this re-states the expected type from the root namespace and checks the submitted theorem against it; anything else does not compile.
GUARD="$(python3 -I -c '
import json, sys
d = json.loads(sys.argv[1]); t = d.get("target") or ""; th = d.get("theorem") or ""; ty = d.get("type")
if not t or not th or ty == "statement":
    sys.exit()
root = ("type_of% @_root_." + t[len("type_of% @"):]) if t.startswith("type_of% @") else ("_root_." + t)
if ty == "reduction":
    ns = th[: -len(".main")]
    chain = "".join("_root_.%s.H%d → " % (ns, i) for i in range(1, len(d.get("hypotheses") or []) + 1))
    print("example : %s%s := _root_.%s" % (chain, root, th))
elif d.get("skipAxiomsOf"):
    print("example : _root_.%s = _root_.OMA.answer → %s := _root_.%s" % (d["skipAxiomsOf"][0], root, th))
elif th.endswith(".disproof"):
    print("example : ¬ (%s) := _root_.%s" % (root, th))
else:
    print("example : %s := _root_.%s" % (root, th))
' "$LINT")"
if [ -n "$SKIP" ]; then
  { cat "$ROOT/$FILE" 2>/dev/null || cat "$FILE"; printf '\n%s\n' "$GUARD"; cat "$ROOT/tools/oma_audit.lean"; printf '\n#oma_axioms %s skipping %s\n' "$THM" "$SKIP"; } > "$SUB"
else
  { cat "$ROOT/$FILE" 2>/dev/null || cat "$FILE"; printf '\n%s\n#print axioms %s\n' "$GUARD" "$THM"; } > "$SUB"
fi
LOG="$(timeout 1800 lake env lean "$SUB" 2>&1)"; RC=$?
rm -f "$SUB"
[ $RC -eq 124 ] && { emit rejected "timeout: over 30 minutes" "$LOG"; exit 1; }
[ $RC -ne 0 ] && { emit rejected "does not compile" "$LOG"; exit 1; }
# Read the whole pipe. With grep -q an early match can close it while printf is
# still writing, making pipefail hide the match behind a SIGPIPE.
SCAN_RC=0
printf '%s\n' "$LOG" | grep -aE '(^|:)[0-9]+:[0-9]+: error' >/dev/null || SCAN_RC=$?
case "$SCAN_RC" in
  0) emit rejected "compiler reported errors" "$LOG"; exit 1 ;;
  1) ;;
  *) emit fault "compiler diagnostic scan failed" "$LOG"; exit 2 ;;
esac
if [ "$TYPE" = "statement" ]; then
  # A statement keeps exactly one sorry (the body of main); the only question a machine can answer is
  # whether it elaborates. Whether it says what the problem says is decided by a person.
  emit accepted "the statement compiles; it now needs a human review of the translation" "$LOG"; exit 0
fi
# Stream the full log to avoid the per-argument size limit. Decode it the same
# way Python decoded argv.
if ! AX="$(printf '%s' "$LOG" | python3 -I -c '
import os, re, sys
log, thm = os.fsdecode(sys.stdin.buffer.read()), sys.argv[1]
quoted_thm = re.escape("\x27" + thm + "\x27")
if re.search(quoted_thm + r" does not depend on any axioms", log):
    print("OK"); sys.exit()
m = re.search(quoted_thm + r" depends on axioms: \[(.*?)\]", log, re.S)
if not m:
    print("NOAX"); sys.exit()
ax = {a.strip() for a in m.group(1).replace("\n", " ").split(",") if a.strip()}
bad = ax - {"propext", "Classical.choice", "Quot.sound"}
print("OK" if not bad else "BAD " + ", ".join(sorted(bad)))
' "$THM")"; then
  emit fault "axiom audit failed" "$LOG"
  exit 2
fi
case "$AX" in
  OK) emit accepted "kernel accepted; axioms within propext, Classical.choice, Quot.sound" "$LOG"; exit 0 ;;
  NOAX) emit rejected "no axiom report for $THM" "$LOG"; exit 1 ;;
  'BAD '?*) emit rejected "uses forbidden axioms: ${AX#BAD }" "$LOG"; exit 1 ;;
  *) emit fault "axiom audit returned an unexpected result" "$LOG"; exit 2 ;;
esac
