# Auto-rebase

A scheduled job (`.github/workflows/auto-rebase.yml`, logic in `scripts/auto-rebase.sh`) keeps our open pull requests against `LuxAlgo/Vela` mergeable. The upstream integration branch is `dev`, and it moves faster than a reviewed PR does.

## What it does

Every six hours, or on demand from the Actions tab:

1. Lists open PRs in `LuxAlgo/Vela` authored by `mphinance`. It only acts on PRs whose head branch lives in this fork (`tradernetwork/Vela`).
2. Skips every PR GitHub reports as mergeable. Only a PR that is already `CONFLICTING` is touched.
3. Rebases each conflicting branch onto `upstream/dev`.
4. If the only conflict is `CHANGELOG.md`, it resolves it the way CONTRIBUTING.md asks: it takes upstream's file and puts the branch's own added entries under `## [Unreleased]`, in the matching `###` section. Merge commits in the branch are dropped by the rebase.
5. Pushes the result with `--force-with-lease`, pinned to the head SHA it started from.
6. If anything else conflicts, or the branch's CHANGELOG change is more than added entries, it leaves the branch alone and opens (or updates) one issue here titled `auto-rebase: <branch> needs a human`, listing the conflicted paths and the two SHAs. It does not comment on the upstream PR.

Every run ends with a summary block: `rebased <old>..<new>`, `skipped (mergeable)` or `escalated (<files>)`. A run exits non-zero only on infrastructure failure (auth, network, a git error outside a conflict, a rejected push). An escalated conflict is not a failure.

A manual run has a `dry_run` input, on by default. A dry run does the whole rebase in a temp directory and prints what it would push or escalate, but pushes and writes nothing. Locally: `bash scripts/auto-rebase.sh --dry-run`.

## Why a rebase is safe here

- One branch per PR, and each is ours, so rewriting its history surprises nobody else.
- The push uses `--force-with-lease` against the SHA the job fetched. If someone pushed in the meantime, the push fails and nothing is lost.
- Healthy PRs are never touched, so there is no churn and no needless force-push.
- It never pushes `main` or `dev`, and never touches a branch outside this fork.

## Limits

- Pushes made with the workflow's `GITHUB_TOKEN` do not trigger other workflows, so this fork's own CI does not rerun on a rebased branch. The upstream PR's checks run normally.
- A push is rejected if the rebased commits change a file under `.github/workflows/`, because `GITHUB_TOKEN` cannot write workflows. That surfaces as a failed run.
- Scheduled workflows run from the default branch, so this workflow has to be on `main` to run on its own.

## Switching it off

Delete `.github/workflows/auto-rebase.yml`, or open the Actions tab, pick **Auto-rebase open PRs** and choose **Disable workflow**.
