#!/usr/bin/env bash
# Publish bin-day-brain.pages.dev: push main to GitHub; Cloudflare Pages ("bin-day-brain") builds it from GitHub.
# Runs ON THE PI from ~/repos/bin-day-brain, only for a clean main that matches forge/main.
# No keys are read or needed here beyond the existing git remotes. No installs. Never force-pushes.
# Pages serves web-app/ only (root dir 'web-app', no build command); scripts/ is not served.
#
#   scripts/deploy.sh               same as --dry-run
#   scripts/deploy.sh --dry-run     checks, then show what GitHub would receive; push nothing
#   scripts/deploy.sh --publish     ... fast-forward GitHub main, wait for the new files to be live, check live URLs
#   scripts/deploy.sh --check-live  only check the live URLs
set -euo pipefail

NAME=bin-day-brain
BRANCH=main
REMOTE_URL=ssh://git@forge.internal:2222/scott/bin-day-brain.git
OUTDIR="web-app"                                  # Pages build output, relative to the repo ("" = repo root)
PAGES_URL="${DEPLOY_PAGES_URL:-https://bin-day-brain.pages.dev}"   # freshness check (no zone rewrites)
SITE="${DEPLOY_SITE:-https://bin-day-brain.pages.dev}"                      # override only for local testing
ATTEMPTS="${DEPLOY_LIVE_ATTEMPTS:-12}"             # live-check rounds, 10s apart
FRESH_ATTEMPTS="${DEPLOY_FRESH_ATTEMPTS:-30}"      # wait up to 5 min for Cloudflare's GitHub build
STATE="$HOME/.local/state"
LOG="$STATE/$NAME-deploy.log"

# path|text that must appear on the live page
CHECKS=(
  "/|<title>Bin Day Brain - Wollongong Smart Bin Reminders</title>"
  "/manifest.json|\"name\": \"Bin Day Brain\""
  "/app.js|Bin Day Brain - Web App"
)

stop() { echo "deploy.sh: $*" >&2; exit 1; }

site_check() {
  local f
  for f in web-app/app.js web-app/sw.js web-app/cloudflare-worker.js; do node --check "$f" || { echo "syntax error: $f"; return 1; }; done
  python3 -c 'import json; json.load(open("web-app/manifest.json"))' || { echo "invalid web-app/manifest.json"; return 1; }
  echo "Site check OK: JS syntax and manifest.json"
}

check_live() {
  local attempt entry path url want code body failed
  for attempt in $(seq 1 "$ATTEMPTS"); do
    failed=0
    for entry in "${CHECKS[@]}"; do
      path="${entry%%|*}"; want="${entry#*|}"
      url="$path"; [[ "$url" == http* ]] || url="$SITE$path"   # full URL or a path on $SITE
      body="$(curl --silent --connect-timeout 10 --max-time 30 -H 'Cache-Control: no-cache' -w '\n%{http_code}' "$url?v=$(date +%s)" || true)"
      code="${body##*$'\n'}"
      if [[ "$code" == 200 ]] && grep -qF -- "$want" <<<"$body"; then
        echo "OK   $code $url"
      else
        echo "FAIL ${code:-000} $url (expected text not found or not 200)"
        failed=1
      fi
    done
    [[ $failed == 0 ]] && { echo "All ${#CHECKS[@]} URLs return 200 with the expected content."; return 0; }
    [[ $attempt -lt $ATTEMPTS ]] && { echo "Not all live yet; retrying in 10s ($attempt/$ATTEMPTS)"; sleep 10; }
  done
  return 1
}

# Served files changed between two commits, as "url-path|repo-path" (static output only, no build step).
changed_urls() {
  local f rel url
  git diff --name-only --diff-filter=AM "$1" "$2" -- "${OUTDIR:-.}" | while read -r f; do
    rel="${f#"${OUTDIR:+$OUTDIR/}"}"
    case "$rel" in _*|*/_*|.*|*/.*) continue ;; esac
    case "$rel" in
      index.html) url="/" ;;
      */index.html) url="/${rel%index.html}" ;;
      *.html) url="/${rel%.html}" ;;
      *) url="/$rel" ;;
    esac
    echo "$url|$f"
  done | head -n 5
}

wait_fresh() {   # every changed served file must be byte-identical on $PAGES_URL
  local list attempt entry url f want have pending
  list="$(changed_urls "$1" "$2")"
  [[ -n "$list" ]] || { echo "No served files changed; skipping the freshness wait."; return 0; }
  for attempt in $(seq 1 "$FRESH_ATTEMPTS"); do
    pending=0
    while IFS= read -r entry; do
      url="${entry%%|*}"; f="${entry#*|}"
      want="$(git show "$2:$f" | sha256sum | cut -d' ' -f1)"
      have="$(curl --silent --location --connect-timeout 10 --max-time 60 -H 'Cache-Control: no-cache' "$PAGES_URL$url?v=$(date +%s)" | sha256sum | cut -d' ' -f1)"
      [[ "$want" == "$have" ]] || pending=1
    done <<<"$list"
    [[ $pending == 0 ]] && { echo "New files are live on $PAGES_URL ($(wc -l <<<"$list") checked)."; return 0; }
    echo "Cloudflare build not live yet; retrying in 10s ($attempt/$FRESH_ATTEMPTS)"; sleep 10
  done
  return 1
}

[[ $# -le 1 ]] || stop "use one of --dry-run, --publish, --check-live (or no argument for --dry-run)"
MODE="${1:---dry-run}"
case "$MODE" in --dry-run|--publish|--check-live) ;; *) stop "unknown option '$MODE': use --dry-run, --publish or --check-live" ;; esac

mkdir -p "$STATE"
exec > >(tee -a "$LOG") 2>&1
echo "=== $(date -Is) $NAME deploy.sh $MODE"
exec 9>"$STATE/$NAME-deploy.lock"
flock -n 9 || stop "another $NAME deploy is running"

if [[ "$MODE" == --check-live ]]; then
  check_live || stop "live check failed: do not report this as published"
  exit 0
fi

ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || stop "refusing: not inside a git checkout"
cd -- "$ROOT"
[[ "$(git remote get-url forge 2>/dev/null)" == "$REMOTE_URL" ]] || stop "refusing: forge remote is not $REMOTE_URL"
git remote get-url origin >/dev/null 2>&1 || stop "refusing: no origin (GitHub) remote"
CUR="$(git rev-parse --abbrev-ref HEAD)"
[[ "$CUR" == "$BRANCH" ]] || stop "refusing: on branch '$CUR', must be $BRANCH"
[[ -z "$(git status --porcelain --untracked-files=no)" ]] || stop "refusing: tracked files have uncommitted changes"
git fetch --quiet forge || stop "refusing: git fetch forge failed"
git fetch --quiet origin || stop "refusing: git fetch origin failed"
COMMIT="$(git rev-parse HEAD)"
[[ "$COMMIT" == "$(git rev-parse "forge/$BRANCH")" ]] || stop "refusing: HEAD ${COMMIT:0:7} does not match forge/$BRANCH (push to forge first, or pull --ff-only)"
GH="$(git rev-parse "origin/$BRANCH")"
git merge-base --is-ancestor "$GH" "$COMMIT" || stop "refusing: GitHub $BRANCH (${GH:0:7}) has commits that are not in ${COMMIT:0:7}; ask Scott (never force-push)"
echo "Checkout OK: $BRANCH at ${COMMIT:0:7} = forge/$BRANCH, clean; GitHub at ${GH:0:7}"
site_check || stop "site check failed"

if [[ "$GH" == "$COMMIT" ]]; then
  echo "nothing to publish: GitHub $BRANCH already has ${COMMIT:0:7}"
  [[ "$MODE" == --publish ]] && { check_live || stop "live check failed"; }
  exit 0
fi
echo "Would publish to GitHub $BRANCH (${GH:0:7}..${COMMIT:0:7}):"
git log --oneline "$GH..$COMMIT"
git diff --stat "$GH" "$COMMIT"

if [[ "$MODE" == --dry-run ]]; then
  echo "Dry run passed for ${COMMIT:0:7}; nothing pushed."
  exit 0
fi

# --publish: fast-forward only (no --force; GitHub refuses a non-fast-forward anyway)
git push origin "$COMMIT:refs/heads/$BRANCH" || stop "git push origin failed"
echo "Pushed ${COMMIT:0:7} to GitHub $BRANCH; waiting for Cloudflare Pages to build it"
wait_fresh "$GH" "$COMMIT" || stop "pushed ${COMMIT:0:7}, but the new files did not appear on $PAGES_URL within $((FRESH_ATTEMPTS * 10))s"
check_live || stop "pushed ${COMMIT:0:7}, but the live check failed: do not report this as published"
echo "Published and verified: ${COMMIT:0:7}"
