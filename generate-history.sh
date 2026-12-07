#!/usr/bin/env bash
# ============================================================================
# generate-history.sh v2 — day-complete deterministic backdated history.
#
# Engines: chunked `git fast-import` (default) or porcelain commit loop.
# Append-only. Resumable. Never pushes, never force-pushes.
#
# Usage:
#   ./generate-history.sh [--config PATH] [--dry-run] [--resume] [--yes]
#                         [--engine fast-import|porcelain] [--branch NAME] [--no-reset]
# ============================================================================
set -Eeuo pipefail

VERSION="2.0.0"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="$SCRIPT_DIR/config.json"

DRY_RUN=0; RESUME=0; ASSUME_YES=0; NO_RESET=0
FORCE_ENGINE=""; FORCE_BRANCH=""; TMPD=""

log()  { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$LOG_FILE" >&2; }
step() { printf '\n==> %s\n' "$*" | tee -a "$LOG_FILE" >&2; }
die()  { printf 'ERROR: %s\n' "$*" | tee -a "$LOG_FILE" >&2; exit 1; }
cleanup() { [[ -n "$TMPD" && -d "$TMPD" ]] && rm -rf -- "$TMPD"; }
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)  CONFIG="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --resume)  RESUME=1; shift ;;
    --yes|-y)  ASSUME_YES=1; shift ;;
    --engine)  FORCE_ENGINE="$2"; shift 2 ;;
    --branch)  FORCE_BRANCH="$2"; shift 2 ;;
    --no-reset) NO_RESET=1; shift ;;
    -h|--help) sed -n '3,12p' "$0"; exit 0 ;;
    *) die "unknown flag: $1" ;;
  esac
done

[[ -f "$CONFIG" ]] || die "config not found: $CONFIG"
CONFIG="$(cd -- "$(dirname -- "$CONFIG")" && pwd)/$(basename -- "$CONFIG")"
command -v git >/dev/null || die "git not found"
command -v python3 >/dev/null || die "python3 not found"
[[ -f "$SCRIPT_DIR/plan_engine.py" ]] || die "plan_engine.py missing"

cfg() {
  python3 - "$CONFIG" "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
v = d.get(sys.argv[2], "")
print("\n".join(map(str, v)) if isinstance(v, list) else v)
PY
}

TOTAL=$(cfg total_commits)
REPO=$(cfg repository); REPO="${REPO:-.}"
START_DATE=$(cfg start_date)
END_DATE=$(cfg end_date)
TZNAME=$(cfg timezone); TZNAME="${TZNAME:-Asia/Kolkata}"
SEED=$(cfg seed); SEED="${SEED:-1}"
ENGINE="${FORCE_ENGINE:-$(cfg engine)}"; ENGINE="${ENGINE:-fast-import}"
CKPT=$(cfg checkpoint_every); CKPT="${CKPT:-500}"
ROOT=$(cfg history_root); ROOT="${ROOT:-history}"
STATE_DIR=$(cfg state_dir); STATE_DIR="${STATE_DIR:-.history-gen}"
LOG_FILE=$(cfg log_file); LOG_FILE="${LOG_FILE:-$STATE_DIR/generation.log}"
REPORT_FILE=$(cfg report_file); REPORT_FILE="${REPORT_FILE:-generation-report.json}"

STATE="$STATE_DIR/state.json"
PLAN="$STATE_DIR/plan.tsv"
STATS="$STATE_DIR/plan-stats.json"

[[ "$ENGINE" == "fast-import" || "$ENGINE" == "porcelain" ]] || die "bad engine: $ENGINE"

GNU_DATE=1
date -d @0 +%s >/dev/null 2>&1 || GNU_DATE=0
parse_date() {
  if (( GNU_DATE )); then TZ="$TZNAME" date -d "$1" +%s
  else TZ="$TZNAME" date -j -f "%Y-%m-%dT%H:%M:%S" "$1" +%s; fi
}

validate() {
  cd -- "$REPO" || die "cannot enter repository: $REPO"
  git rev-parse --git-dir >/dev/null 2>&1 || die "not a Git repository: $REPO"

  local dirty
  dirty="$(git status --porcelain --untracked-files=normal | grep -v -E "^.. (\"?${STATE_DIR}/|\"?${REPORT_FILE}\"?$)" || true)"
  if [[ -n "$dirty" ]]; then
    if (( RESUME )); then log "working tree dirty (resume, continuing)"
    else die "working tree not clean; commit or stash first"; fi
  fi

  mkdir -p "$STATE_DIR" "$(dirname -- "$LOG_FILE")"
  step "generate-history v$VERSION"
  step "Pre-flight checks"

  BRANCH="${FORCE_BRANCH:-$(cfg branch)}"
  if [[ -z "$BRANCH" ]]; then
    BRANCH="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
    [[ -z "$BRANCH" ]] && BRANCH="main"
  fi
  git check-ref-format --branch "$BRANCH" >/dev/null 2>&1 || die "invalid branch: $BRANCH"
  log "branch=$BRANCH engine=$ENGINE dry_run=$DRY_RUN resume=$RESUME"

  NAME="$(git config user.name || true)"
  EMAIL="$(git config user.email || true)"
  [[ -n "$NAME" && -n "$EMAIL" ]] || die "git user.name / user.email not configured"

  BASE="$(git rev-parse --verify --quiet "refs/heads/$BRANCH" || true)"
  if [[ -n "$BASE" ]]; then log "appending to existing tip $BASE"
  else log "branch $BRANCH absent — a new root history will be created"; fi

  if git remote get-url origin >/dev/null 2>&1; then
    log "origin: $(git remote get-url origin)"
  else
    log "no 'origin' remote configured"
  fi

  START=$(parse_date "$START_DATE") || die "unparsable start_date"
  END=$(parse_date "$END_DATE") || die "unparsable end_date"
  (( END > START )) || die "end_date must be after start_date"

  python3 - "$CONFIG" "$TOTAL" <<'PY' || die "coverage infeasible"
import json, sys
from datetime import date
c = json.load(open(sys.argv[1]))
n = int(sys.argv[2])
d = (date.fromisoformat(c["end_date"][:10]) - date.fromisoformat(c["start_date"][:10])).days + 1
f = c["coverage"]["min_per_day"]
if f * d > n:
    raise SystemExit(f"{d} days x {f} floor = {f * d} > {n} commits")
print(f"coverage feasible: {d} days, floor {f} = {f * d}, discretionary {n - f * d}")
PY
}

confirm() {
  (( ASSUME_YES )) && return 0
  printf '\n%s\n' "$1"
  read -r -p "Proceed? [y/N] " ans
  [[ "$ans" == "y" || "$ans" == "Y" ]]
}

build_plan() {
  mkdir -p "$STATE_DIR" "$(dirname -- "$LOG_FILE")"
  step "Generating day-complete plan"
  python3 "$SCRIPT_DIR/plan_engine.py" \
    --config "$CONFIG" --out "$PLAN" --stats "$STATS" | tee -a "$LOG_FILE"
  PLAN_SHA="$(sha256sum "$PLAN" 2>/dev/null | cut -d' ' -f1 || shasum -a 256 "$PLAN" | cut -d' ' -f1)"
  log "plan sha256: $PLAN_SHA"
}

state_write() {
  printf '{"next_index":%d,"base":"%s","branch":"%s","seed":%s,"plan_sha":"%s"}\n' \
    "$1" "${BASE:-}" "$BRANCH" "$SEED" "${PLAN_SHA:-}" > "$STATE"
}

run_fastimport() {
  local from_idx=$1 n=$2
  local chunk="$TMPD/chunk.fi" body
  body="$(cfg message_body)"

  {
    echo "feature done"
    awk -F'\t' \
        -v a="$from_idx" -v n="$n" -v nm="$NAME" -v em="$EMAIL" \
        -v br="refs/heads/$BRANCH" -v par="${PARENT:-}" -v body="$body" \
        -v tot="$TOTAL" -v sd="$SEED" -v rt="$ROOT" '
      function data(s) { print "data " length(s); print s }
      NR < a { next }
      NR >= a + n { exit }
      {
        m = ""
        for (i = 8; i <= NF; i++) m = m (i > 8 ? "\t" : "") $i
        b = body
        gsub(/\{index\}/, $1, b); gsub(/\{total\}/, tot, b)
        gsub(/\{iso\}/, $4, b);   gsub(/\{seed\}/, sd, b)
        print "commit " br
        print "author " nm " <" em "> " $2 " " $3
        print "committer " nm " <" em "> " $2 " " $3
        data(m "\n\n" b)
        if ($1 == a && par != "") print "from " par
        print "M 100644 inline " $5
        data($4 " " $6 "(" $7 ")\n" m "\nsynthetic commit " $1 "/" tot)
        print "M 100644 inline " rt "/latest.txt"
        data(sprintf("%06d\t%s\t%s", $1, $4, m))
        print ""
      }' "$PLAN"
    echo "done"
  } > "$chunk"

  git fast-import --quiet --force < "$chunk" || die "fast-import failed at index $from_idx"
}

run_porcelain() {
  local a=$1 n=$2 b=$(( $1 + $2 - 1 ))
  awk -F'\t' -v a="$a" -v b="$b" 'NR >= a && NR <= b' "$PLAN" |
  while IFS=$'\t' read -r i ts off iso path ty sc msg; do
    mkdir -p "$(dirname -- "$path")"
    printf '%s %s(%s)\n%s\n' "$iso" "$ty" "$sc" "$msg" > "$path"
    mkdir -p "$ROOT"
    printf '%s\t%s\t%s\n' "$i" "$iso" "$msg" > "$ROOT/latest.txt"
    export GIT_AUTHOR_DATE="$iso$off"
    export GIT_COMMITTER_DATE="$iso$off"
    git add -- "$path" "$ROOT/latest.txt"
    git commit --quiet -m "$msg"
  done
}

execute() {
  if ! confirm "About to append $TOTAL commits to branch '$BRANCH' in $(pwd) via engine '$ENGINE'."; then
    log "aborted by user"; exit 0
  fi

  PLAN_SHA="$(sha256sum "$PLAN" 2>/dev/null | cut -d' ' -f1 || shasum -a 256 "$PLAN" | cut -d' ' -f1)"

  if (( RESUME )); then
    [[ -f "$STATE" ]] || die "no checkpoint to resume from"
    NEXT=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["next_index"])' "$STATE")
    BASE=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["base"])' "$STATE")
    log "resuming at index $NEXT"
  else
    mkdir -p "$STATE_DIR"
    if [[ -n "$BASE" ]]; then
      local recov="refs/history-gen/backup-$(date -u +%Y%m%dT%H%M%SZ)"
      git update-ref "$recov" "$BASE"
      log "recovery reference: $recov -> $BASE"
    fi
    NEXT=1
  fi

  PARENT="$(git rev-parse --verify --quiet "refs/heads/$BRANCH" || true)"
  state_write "$NEXT"

  while (( NEXT <= TOTAL )); do
    local n=$CKPT
    (( NEXT + n - 1 > TOTAL )) && n=$(( TOTAL - NEXT + 1 ))
    if [[ "$ENGINE" == "porcelain" ]]; then run_porcelain "$NEXT" "$n"
    else run_fastimport "$NEXT" "$n"; fi
    NEXT=$(( NEXT + n ))
    PARENT="$(git rev-parse --verify --quiet "refs/heads/$BRANCH" || true)"
    state_write "$NEXT"
    log "progress: $(( NEXT - 1 ))/$TOTAL"
  done

  if (( ! NO_RESET )); then
    git reset --hard --quiet "refs/heads/$BRANCH" \
      || log "warning: reset --hard failed; run it manually"
  fi
}

write_report() {
  local status="$1"
  python3 - "$REPORT_FILE" "$STATS" <<PY
import datetime, json, sys
stats = json.load(open(sys.argv[2]))
json.dump({
  "tool": {"name": "generate-history", "version": "$VERSION",
           "engine": "$ENGINE", "dry_run": bool($DRY_RUN)},
  "repository": "$(pwd)",
  "branch": "$BRANCH",
  "base_commit": "${BASE:-}",
  "new_tip": "$(git rev-parse "refs/heads/$BRANCH" 2>/dev/null || echo)",
  "config": {"total_commits": $TOTAL, "seed": $SEED,
             "start": "$START_DATE", "end": "$END_DATE", "timezone": "$TZNAME"},
  "plan_stats": stats,
  "result": {"status": "$status", "published": "pending"},
  "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
  "note": "Synthetic timestamps, deterministic seed, day-complete coverage."
}, open(sys.argv[1], "w"), indent=2)
PY
  log "report: $REPORT_FILE"
}

# ---------------------------------------------------------------- main
validate
TMPD="$(mktemp -d)"
mkdir -p "$STATE_DIR" "$(dirname -- "$LOG_FILE")"

if (( RESUME )) && [[ -f "$PLAN" ]]; then
  log "reusing existing deterministic plan"
  PLAN_SHA="$(sha256sum "$PLAN" 2>/dev/null | cut -d' ' -f1 || shasum -a 256 "$PLAN" | cut -d' ' -f1)"
else
  build_plan
fi

python3 -c 'import json,sys;s=json.load(open(sys.argv[1]));print(json.dumps(s,indent=2))' "$STATS" >&2

if (( DRY_RUN )); then
  write_report "dry-run"
  log "dry run complete — no repository writes"
  exit 0
fi

execute
write_report "generated"
REV_SPEC="${BASE:+${BASE}..}refs/heads/$BRANCH"
step "Done — $(git rev-list --count "$REV_SPEC") commits appended"
cat <<EOF

Verify:  python3 verify-history.py --repo "$(pwd)" --base '${BASE:-}' --config '$CONFIG'
Publish: git push origin '$BRANCH'
EOF