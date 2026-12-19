#!/usr/bin/env bash
# auto-rebase.sh - keep mphinance's open PRs against LuxAlgo/Vela rebased.
#
# Finds open PRs authored by mphinance whose head branch lives in the
# tradernetwork/Vela fork, and for each one that GitHub reports as CONFLICTING
# rebases it onto upstream `dev`. A conflict confined to CHANGELOG.md is
# resolved mechanically; anything else is escalated as an issue in the fork.
#
# Usage: scripts/auto-rebase.sh [--dry-run]
#
# Environment:
#   GH_TOKEN / GITHUB_TOKEN  used only to push to the fork and to file the
#                            escalation issue there; never sent to LuxAlgo/Vela
#   DRY_RUN=true             same as --dry-run
#   AUTO_REBASE_GH=1         read PR data with gh (authenticated) instead of the
#                            default unauthenticated public REST API
#
# Exit status: non-zero only on infrastructure failure (auth, network, git
# error outside a conflict). An escalated conflict is not a failure.
set -euo pipefail

UPSTREAM_REPO="LuxAlgo/Vela"
UPSTREAM_BASE="dev"
FORK_OWNER="tradernetwork"
FORK_REPO="tradernetwork/Vela"
PR_AUTHOR="mphinance"
POLL_TRIES=12
POLL_SLEEP=5

DRY_RUN="${DRY_RUN:-false}"
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[ "$DRY_RUN" = "true" ] && DRY_RUN=1 || DRY_RUN=0

TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
[ -n "$TOKEN" ] && export GH_TOKEN="$TOKEN"

# Reads of LuxAlgo/Vela go through the public REST API with no Authorization
# header, so token scope cannot break them. gh is opt-in (AUTO_REBASE_GH=1).
USE_GH=0
[ "${AUTO_REBASE_GH:-}" = "1" ] && USE_GH=1
command -v curl >/dev/null 2>&1 || { echo "error: curl is required" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "error: jq is required" >&2; exit 1; }
# The token is used only to push to the fork and to file the escalation issue.
if [ "$DRY_RUN" -ne 1 ] && ! command -v gh >/dev/null 2>&1; then
  echo "error: gh is required for a real run (escalation issues)" >&2
  exit 1
fi

log() { printf '%s\n' "$*"; }

WORK="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/auto-rebase.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Authenticate git for the fork only, through the environment so the token never
# appears on a command line.
if [ -n "$TOKEN" ]; then
  b64="$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')"
  [ "${GITHUB_ACTIONS:-}" = "true" ] && echo "::add-mask::$b64"
  export GIT_CONFIG_COUNT=1
  export GIT_CONFIG_KEY_0="http.https://github.com/${FORK_REPO}.extraheader"
  export GIT_CONFIG_VALUE_0="AUTHORIZATION: basic ${b64}"
fi
export GIT_TERMINAL_PROMPT=0

INFRA_FAIL=0
SUMMARY=()
PUSH_CMDS=()

# ---------------------------------------------------------------- GitHub reads

# Prints one TSV row per open PR by $PR_AUTHOR: number, head branch, head owner,
# mergeable (MERGEABLE | CONFLICTING | UNKNOWN).
list_prs() {
  if [ "$USE_GH" -eq 1 ]; then
    gh pr list --repo "$UPSTREAM_REPO" --author "$PR_AUTHOR" --state open --limit 100 \
      --json number,headRefName,headRepositoryOwner,mergeable \
      --jq '.[] | [.number, .headRefName, (.headRepositoryOwner.login // ""), .mergeable] | @tsv'
  else
    curl -fsS "https://api.github.com/repos/${UPSTREAM_REPO}/pulls?state=open&per_page=100" |
      jq -r --arg a "$PR_AUTHOR" \
        '.[] | select(.user.login == $a) | [.number, .head.ref, (.head.repo.owner.login // ""), "UNKNOWN"] | @tsv'
  fi
}

# Prints the mergeable state of PR $1.
pr_mergeable() {
  if [ "$USE_GH" -eq 1 ]; then
    gh pr view "$1" --repo "$UPSTREAM_REPO" --json mergeable --jq '.mergeable'
  else
    curl -fsS "https://api.github.com/repos/${UPSTREAM_REPO}/pulls/$1" |
      jq -r 'if .mergeable == true then "MERGEABLE" elif .mergeable == false then "CONFLICTING" else "UNKNOWN" end'
  fi
}

# ------------------------------------------------------------ CHANGELOG helper

# Insert the entries listed in TSV file $2 (heading <TAB> bullet) into the
# CHANGELOG at $1, under `## [Unreleased]` (created at the top if missing) and
# the matching `### <heading>`.
insert_unreleased() {
  local file="$1" items="$2"
  awk -v items="$items" '
    function bullets(h,   i, s) {
      s = ""
      for (i = 1; i <= cnt[h]; i++) s = s b[h, i] "\n"
      return s
    }
    function sect(h) { return "### " h "\n\n" bullets(h) "\n" }
    BEGIN {
      while ((getline line < items) > 0) {
        split(line, a, "\t")
        if (!(a[1] in seen)) { seen[a[1]] = 1; order[++nh] = a[1] }
        cnt[a[1]]++
        b[a[1], cnt[a[1]]] = a[2]
      }
    }
    { L[++N] = $0 }
    END {
      u = 0
      for (i = 1; i <= N; i++) if (L[i] ~ /^## \[Unreleased\]/) { u = i; break }
      if (!u) {
        f = N + 1
        for (i = 1; i <= N; i++) if (L[i] ~ /^## \[/) { f = i; break }
        blk = "## [Unreleased]\n"
        for (k = 1; k <= nh; k++) blk = blk "\n" sect(order[k])
        ins[f] = blk
      } else {
        e = N + 1
        for (i = u + 1; i <= N; i++) if (L[i] ~ /^## \[/) { e = i; break }
        for (k = 1; k <= nh; k++) {
          h = order[k]; hl = 0
          for (i = u + 1; i < e; i++) if (L[i] == "### " h) { hl = i; break }
          if (hl) { p = hl + 1; if (L[p] == "") p++; ins[p] = ins[p] bullets(h) }
          else    { p = u + 1;  if (L[p] == "") p++; ins[p] = ins[p] sect(h) }
        }
      }
      for (i = 1; i <= N + 1; i++) {
        if (i in ins) printf "%s", ins[i]
        if (i <= N) print L[i]
      }
    }' "$file"
}

# Resolve a CHANGELOG.md conflict for the commit currently being applied.
# Takes upstream's file and re-adds the commit's own added bullets under
# [Unreleased]. Returns 1 (touching nothing) if the commit's CHANGELOG change is
# anything but plain added bullets.
resolve_changelog() {
  local tmp="$WORK/cl"; mkdir -p "$tmp"
  local diff="$tmp/diff"
  git diff -U0 REBASE_HEAD^ REBASE_HEAD -- CHANGELOG.md > "$diff"

  # Removed or modified lines: not a pure addition, so not ours to resolve.
  if grep -E '^-' "$diff" | grep -vqE '^---'; then return 1; fi
  # Added lines other than bullets, blank lines and headings: also not ours.
  if grep -E '^\+' "$diff" | grep -vE '^\+\+\+' | grep -vE '^\+(- |#|$)' | grep -q .; then return 1; fi

  grep -E '^\+- ' "$diff" | sed 's/^+//' > "$tmp/bullets" || true
  [ -s "$tmp/bullets" ] || return 1

  # Pair each bullet with the ### heading it sits under in the commit's file.
  git show REBASE_HEAD:CHANGELOG.md | awk -v bl="$tmp/bullets" '
    BEGIN { while ((getline l < bl) > 0) want[l] = 1 }
    /^### / { h = substr($0, 5); next }
    ($0 in want) { print (h == "" ? "Fixed" : h) "\t" $0 }' > "$tmp/items.all"
  [ -s "$tmp/items.all" ] || return 1

  git checkout --ours -- CHANGELOG.md
  # Skip anything upstream's file already carries.
  : > "$tmp/items"
  while IFS= read -r row; do
    grep -qxF -- "${row#*$'\t'}" CHANGELOG.md || printf '%s\n' "$row" >> "$tmp/items"
  done < "$tmp/items.all"

  if [ -s "$tmp/items" ]; then
    insert_unreleased CHANGELOG.md "$tmp/items" > "$tmp/CHANGELOG.new"
    cat "$tmp/CHANGELOG.new" > CHANGELOG.md
  fi
  git add CHANGELOG.md
}

# --------------------------------------------------------------- rebase a PR

# Rebase branch $1 onto upstream/$UPSTREAM_BASE inside the clone in $REPO.
# Sets RESULT (rebased | escalated | infra), NEW_SHA, CONFLICTS.
rebase_branch() {
  local b="$1" step=0 unmerged others rc
  RESULT=""; NEW_SHA=""; CONFLICTS=""
  git checkout -q -B "$b" "origin/$b"
  rc=0; git rebase -q "upstream/$UPSTREAM_BASE" >/dev/null 2>&1 || rc=$?
  while [ "$rc" -ne 0 ]; do
    step=$((step + 1))
    unmerged="$(git diff --name-only --diff-filter=U)"
    if [ -z "$unmerged" ]; then
      # Failed without a conflict: not ours to explain.
      git rebase --abort >/dev/null 2>&1 || true
      RESULT=infra; return 0
    fi
    others="$(printf '%s\n' "$unmerged" | grep -vx 'CHANGELOG.md' || true)"
    if [ -n "$others" ] || [ "$step" -gt 25 ] || ! resolve_changelog; then
      CONFLICTS="$(printf '%s' "$unmerged" | tr '\n' ' ' | sed 's/ $//')"
      git rebase --abort >/dev/null 2>&1 || true
      RESULT=escalated; return 0
    fi
    rc=0; GIT_EDITOR=true git rebase --continue >/dev/null 2>&1 || rc=$?
  done
  if ! git merge-base --is-ancestor "upstream/$UPSTREAM_BASE" HEAD; then
    RESULT=infra; return 0
  fi
  NEW_SHA="$(git rev-parse HEAD)"
  RESULT=rebased
}

escalate() {
  local b="$1" pr="$2" old="$3" up="$4" files="$5"
  local title="auto-rebase: ${b} needs a human"
  local body
  body="$(printf '%s\n' \
    "The scheduled auto-rebase could not rebase \`${b}\` (PR https://github.com/${UPSTREAM_REPO}/pull/${pr}) onto \`${UPSTREAM_BASE}\` by itself." \
    "" \
    "- Conflicted paths: ${files}" \
    "- Branch head: \`${old}\`" \
    "- Upstream ${UPSTREAM_BASE}: \`${up}\`" \
    "" \
    "The branch was left untouched. Rebase it by hand; once the PR is mergeable the job stops looking at it.")"
  local existing
  existing="$(gh issue list --repo "$FORK_REPO" --state open --search "\"$title\" in:title" \
    --json number,title,body --jq "[.[] | select(.title == \"$title\")][0] // empty")"
  if [ -n "$existing" ]; then
    local n cur
    n="$(printf '%s' "$existing" | jq -r .number)"
    cur="$(printf '%s' "$existing" | jq -r .body)"
    if [ "$cur" = "$body" ]; then
      log "  issue #$n already up to date"
    else
      gh issue edit "$n" --repo "$FORK_REPO" --body "$body" >/dev/null
      log "  updated issue #$n"
    fi
  else
    gh issue create --repo "$FORK_REPO" --title "$title" --body "$body" >/dev/null
    log "  created issue \"$title\""
  fi
}

# ------------------------------------------------------------------------ main

log "auto-rebase: $UPSTREAM_REPO PRs by $PR_AUTHOR headed in $FORK_REPO (dry run: $DRY_RUN)"

ROWS="$(list_prs)" || { echo "error: could not list PRs" >&2; exit 1; }
[ -n "$ROWS" ] || { log "no open PRs found"; exit 0; }

TARGETS=()   # "number<TAB>branch" for each PR that needs a rebase
while IFS=$'\t' read -r num branch owner state; do
  [ -n "$num" ] || continue
  if [ "$owner" != "$FORK_OWNER" ]; then
    log "#$num $branch: head repo owner '$owner' is not $FORK_OWNER, ignored"
    continue
  fi
  tries=0
  while [ "$state" = "UNKNOWN" ] && [ "$tries" -lt "$POLL_TRIES" ]; do
    sleep "$POLL_SLEEP"
    state="$(pr_mergeable "$num")" || { echo "error: could not read PR #$num" >&2; exit 1; }
    tries=$((tries + 1))
  done
  log "#$num $branch: $state"
  if [ "$state" = "CONFLICTING" ]; then
    TARGETS+=("$num"$'\t'"$branch")
  else
    SUMMARY+=("#$num $branch: skipped (${state,,})")
  fi
done <<< "$ROWS"

if [ "${#TARGETS[@]}" -gt 0 ]; then
  REPO="$WORK/fork"
  git init -q "$REPO"
  cd "$REPO"
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git remote add origin "https://github.com/${FORK_REPO}"
  git remote add upstream "https://github.com/${UPSTREAM_REPO}"
  git fetch -q --no-tags upstream "$UPSTREAM_BASE:refs/remotes/upstream/$UPSTREAM_BASE" ||
    { echo "error: could not fetch upstream" >&2; exit 1; }
  UP_SHA="$(git rev-parse "upstream/$UPSTREAM_BASE")"

  for t in "${TARGETS[@]}"; do
    num="${t%%$'\t'*}"; b="${t#*$'\t'}"
    case "$b" in main|master|"$UPSTREAM_BASE")
      SUMMARY+=("#$num $b: skipped (protected branch name)"); continue ;;
    esac
    log "#$num $b: rebasing"
    if ! git fetch -q --no-tags origin "+refs/heads/$b:refs/remotes/origin/$b"; then
      echo "error: could not fetch $b" >&2
      SUMMARY+=("#$num $b: infra failure (fetch)"); INFRA_FAIL=1; continue
    fi
    OLD_SHA="$(git rev-parse "origin/$b")"
    rebase_branch "$b"
    case "$RESULT" in
      rebased)
        log "  rebased tree $(git rev-parse 'HEAD^{tree}')"
        if [ "$DRY_RUN" -eq 1 ]; then
          log "  dry run: would push --force-with-lease=refs/heads/$b:$OLD_SHA origin $b"
          SUMMARY+=("#$num $b: would rebase ${OLD_SHA:0:9}..${NEW_SHA:0:9}")
        elif git push -q --force-with-lease="refs/heads/$b:$OLD_SHA" origin "HEAD:refs/heads/$b"; then
          SUMMARY+=("#$num $b: rebased ${OLD_SHA:0:9}..${NEW_SHA:0:9}")
        else
          SUMMARY+=("#$num $b: infra failure (push rejected)"); INFRA_FAIL=1
        fi
        ;;
      escalated)
        if [ "$DRY_RUN" -eq 1 ]; then
          log "  dry run: would escalate ($CONFLICTS)"
          SUMMARY+=("#$num $b: would escalate ($CONFLICTS)")
        elif escalate "$b" "$num" "$OLD_SHA" "$UP_SHA" "$CONFLICTS"; then
          SUMMARY+=("#$num $b: escalated ($CONFLICTS)")
        else
          SUMMARY+=("#$num $b: infra failure (issue)"); INFRA_FAIL=1
        fi
        ;;
      *)
        SUMMARY+=("#$num $b: infra failure (git)"); INFRA_FAIL=1 ;;
    esac
  done
fi

log ""
log "=== auto-rebase summary (upstream ${UPSTREAM_BASE}${UP_SHA:+ @ ${UP_SHA:0:9}}) ==="
for s in "${SUMMARY[@]}"; do log "  $s"; done
log "==="
exit "$INFRA_FAIL"
