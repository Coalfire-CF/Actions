# Dependabot Auto-Merge

> **Note**: This is a highly custom workflow that requires a dedicated AWS account
> with OIDC federation, an S3 cache bucket, Bedrock model access, and a GitHub App
> for PR approvals. External consumers would need to replicate this infrastructure
> to use it.

Automated triage and merge for Dependabot PRs across the organization. Non-terraform
dependency updates are evaluated for supply chain risks and breaking changes, then
auto-merged when safe. Terraform module and provider bumps are labeled for manual
review until unit testing infrastructure is in place.

## How It Works

```text
Dependabot PR opened
  -> classify (ecosystem, dep name, versions)
  -> terraform? -> label merge/skipped + blocked/terraform-no-tests -> STOP
  -> non-terraform:
       -> supply-chain-check (OSV.dev + OpenSSF Scorecard)       \  parallel
       -> breaking-change-check (semver + Bedrock changelog       /
            + repo usage analysis for applicability)
       -> decide:
            commit provenance (every commit and push from Dependabot)
            all green  -> merge/approved -> approve + bypass merge when green
            concerns   -> merge/blocked  -> label reasons + comment
```

### Breaking Change Analysis

The breaking change check does more than semver detection. It:

1. **Fetches upstream release notes** from GitHub releases, with expanded tag format
   matching (e.g. Dependabot reports version `9` but the release tag is `v9.0.0`)
1. **Gathers usage context** by checking out the consuming repo's default branch and
   searching for how the dependency is actually used (inline scripts, imports, etc.)
1. **Sends both to Bedrock** so the model can assess whether breaking changes in the
   release notes actually affect this specific repo's usage patterns
1. **Returns an `applies_to_repo` flag** alongside the generic breaking change analysis

## Prerequisites

### 1. GitHub App (required)

Create a dedicated GitHub App for PR approval and auto-merge:

- **Permissions**: Pull Requests (read/write), Contents (read/write),
  Checks (read), Metadata (read)
  - **Contents: write** — required to merge (the merge writes the base branch).
  - **Checks: read** — required so the green-gate can read the head commit's
    check runs (`GET /commits/{sha}/check-runs`). Without it the merge helper
    fails closed on every PR. (`statuses:read` is deliberately NOT required — the
    helper reads check runs only, avoiding the GraphQL `statusCheckRollup` field
    that would demand both permissions.)
- **Installation**: Install on your GitHub organization
- **Ruleset bypass**: On rulesets that require a code-owner review, add this App
  to the ruleset's **bypass actors** (`bypass_mode: always`). This is what lets it
  merge — see "How the merge works" below.
  > **Repo-level rulesets are NOT covered by an org-ruleset bypass.** If a repo
  > defines its own ruleset with a `pull_request` rule, the App must be added to
  > *that* ruleset's bypass actors too, or its merges 405 ("Waiting on code owner
  > review") and the repo's Dependabot PRs wedge. Audit:
  > `gh api repos/<org>/<repo>/rulesets?includes_parents=false`.
- **Secrets**: Store as secrets of a GitHub Environment in each caller repo,
  named by the `automerge_environment` input (default `mt-automerge`):
  - `AUTOMERGE_CLIENT_ID` - The App client ID
  - `AUTOMERGE_APP_PRIVATE_KEY` - The PEM private key

  The `decide` and `remerge` jobs run in that environment. Give it exactly one
  deployment branch rule, for the default branch. GitHub matches the rule
  against the run's ref. For `pull_request_target` that is the PR's base
  branch, and `check_suite` uses the default branch, so Dependabot PRs against
  the default branch still get the key. A run from any other ref, including a
  PR against another base branch, fails at the environment gate. It does not
  fall back to other secrets. This only
  protects the key when reaching the default branch needs review: keep a
  `pull_request` rule with code-owner review, and a CODEOWNERS line that
  covers `.github/`. `scripts/app-environment-provision.sh --apply` creates
  the environment and refuses repos without those rules. `--set-secret`
  stores each value from a file and never prints it. `--check` reports drift.

  The environment protects the key only when it is the only place the secret
  is stored. A same-name organization or repository secret stays readable
  from any branch, and is used when the environment has none. Remove those
  copies once every caller repo has its environment.

  If the environment is missing, GitHub creates it on the first run with no
  rules and no secrets. The job then uses a same-name organization or
  repository secret if one exists. If none exists, the App token step fails
  and the PR is not merged.

The App is required because `GITHUB_TOKEN` cannot approve PRs authored by
`dependabot[bot]`, and because a bot approval can never satisfy a *required
code-owner review* — so the App instead merges by exercising its ruleset bypass.

### How the merge works (bypass direct-merge, not native auto-merge)

On approval, the App **directly merges** via the REST endpoint
(`PUT /repos/{o}/{r}/pulls/{n}/merge`), which honors its ruleset **bypass**
entitlement and merges past an unmet code-owner review. It does **not** arm GitHub
native auto-merge (`gh pr merge --auto`): native auto-merge waits for every ruleset
requirement to be literally met and never consults bypass, so on a
code-owner-required ruleset it would sit `BLOCKED` forever. Plain `gh pr merge`
(GraphQL) likewise refuses a blocked PR. The merge is gated on the head commit's
check runs being green (`scripts/pr-green-merge.sh`, which ignores the auto-merge
workflow's own in-flight jobs so it doesn't self-block); a PR still building is left
for the **reconcile sweeper** (`automation-dependabot-reconcile.yml`) to converge — its
scheduled runs (every 6h) merge for real and are the tail-catcher for PRs whose CI
outlasts the PR-time merge. Manual dispatch of the sweeper stays dry-run by default
(scope a canary with its `repo` input; pass `dry_run=false` to merge). (A
`check_suite` re-merge job also exists, but GitHub suppresses `check_suite` events
for Actions-created suites, so it only helps repos gated by *external* CI apps —
not the GitHub-Actions-only common case.)

### 2. AWS OIDC Role (required)

Create an IAM role for GitHub Actions OIDC with these permissions:

**Trust policy** (scoped to all org repos):

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {
      "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com"
    },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringLike": {
        "token.actions.githubusercontent.com:sub": "repo:<YOUR_ORG>/*:*"
      },
      "StringEquals": {
        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com"
      }
    }
  }]
}
```

**Permissions policy** (least privilege):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "S3CacheReadWrite",
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject"],
      "Resource": "arn:aws:s3:::<YOUR_CACHE_BUCKET>/analyses/*"
    },
    {
      "Sid": "S3CacheList",
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::<YOUR_CACHE_BUCKET>",
      "Condition": {
        "StringLike": { "s3:prefix": "analyses/*" }
      }
    },
    {
      "Sid": "BedrockInvoke",
      "Effect": "Allow",
      "Action": "bedrock-runtime:Converse",
      "Resource": [
        "arn:aws:bedrock:<REGION>:<ACCOUNT_ID>:inference-profile/<MODEL_ID>",
        "arn:aws:bedrock:*::foundation-model/<MODEL_ID>"
      ]
    }
  ]
}
```

The `sub` condition above lets any workflow in the org assume the role. To
limit it to this reusable on the default branch, add these conditions
(placeholders, adjust to your org):

```json
"StringEquals": {
  "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
  "token.actions.githubusercontent.com:repository_owner_id": "<YOUR_ORG_ID>",
  "token.actions.githubusercontent.com:ref": "refs/heads/<DEFAULT_BRANCH>"
},
"StringLike": {
  "token.actions.githubusercontent.com:sub": "repo:<YOUR_ORG>/*:*",
  "token.actions.githubusercontent.com:job_workflow_ref": "<YOUR_ORG>/Actions/.github/workflows/automation-dependabot-auto-merge.yml@*"
}
```

The jobs that assume the role do not run in the environment, so their `sub`
claim keeps its event form. Test a narrowed trust on a separate role first.

Store the role ARN as an org-level secret: `AUTOMERGE_DEPENDABOT_ROLE_ARN`

### 3. S3 Cache Bucket (required)

Create an S3 bucket for cross-repo analysis caching:

- **Name**: Customize via `s3_cache_bucket` input
- **Encryption**: SSE-S3
- **Access**: Private (no public access)
- **Lifecycle**: Expire objects after 90 days
- **Write scoping (required)**: `s3:PutObject` on `analyses/*` MUST be restricted to
  the single CI OIDC role (`AUTOMERGE_DEPENDABOT_ROLE_ARN`). The cache key
  `analyses/shared/{dep}/{version}.json` is a shared namespace: any other principal
  with write access could poison it to suppress an OSV / scorecard / breaking-change
  block for the whole TTL window. Attach a bucket policy such as:

  ```json
  {
    "Version": "2012-10-17",
    "Statement": [
      {
        "Sid": "AutomergeCacheWriteOnlyFromCIRole",
        "Effect": "Deny",
        "Principal": "*",
        "Action": "s3:PutObject",
        "Resource": "arn:aws:s3:::<your-cache-bucket>/analyses/*",
        "Condition": {
          "StringNotEquals": {
            "aws:PrincipalArn": "<AUTOMERGE_DEPENDABOT_ROLE_ARN>"
          }
        }
      }
    ]
  }
  ```

  Defence-in-depth pairs with the read-side `schema_version`/`producer` validation
  (grade-A #9): an object of an unrecognized shape or origin is re-analyzed rather
  than trusted, and missing gate fields fail closed (block/manual-review), never
  approve.

  > **Status: PENDING — owner: ops.** This bucket policy is the required control
  > but is applied out-of-band (CI has no bucket-side access). Tracked in
  > [Coalfire-CF/Actions#174](https://github.com/Coalfire-CF/Actions/issues/174);
  > apply before any `strict`/live-critical reliance on the cache.

The cache uses a two-tier layout to share universal data across repos while keeping
repo-specific analysis scoped:

```text
s3://<your-cache-bucket>/
├── analyses/shared/{dep-name}/{version}.json       # OSV, scorecard, semver, changelog
└── analyses/repos/{owner--repo}/{dep-name}/{version}.json  # applies_to_repo, repo-specific summary
```

**Shared tier**: Supply chain checks (OSV vulns, Scorecard) and generic changelog
analysis are the same regardless of which repo bumps the dependency. These are written
once and reused across all repos.

**Repo tier**: Whether a breaking change actually affects a given repo depends on how
that repo uses the dependency. This is stored per-repo. On a shared cache hit with a
repo cache miss, a lightweight Bedrock call assesses applicability using the repo's
usage context without re-analyzing the full changelog.

### 4. Bedrock Model Access (required)

Ensure the AWS account has Bedrock model access enabled for the configured model.
The OIDC role must have `bedrock-runtime:Converse` permissions.

### 5. Labels (required)

Run the label sync workflow on each repo before enabling auto-merge:

```yaml
jobs:
  sync-labels:
    uses: <YOUR_ORG>/Actions/.github/workflows/automation-label-sync.yml@ed2f18b2b505b44086972d3a782a2820cc1c0fe4 # v1.7.4
    secrets: inherit
```

See [ORG_LABEL_TAXONOMY.md](ORG_LABEL_TAXONOMY.md) for the full label reference.

## Usage

Add this workflow to each downstream repo as `.github/workflows/automation-dependabot-auto-merge.yml`:

```yaml
name: Dependabot Auto-Merge
on:
  pull_request_target:
    types: [opened, synchronize, reopened]
  # Event-driven re-merge: when a PR's checks finish, merge an already-approved
  # PR that was still building at decide-time (instead of waiting for the sweep).
  check_suite:
    types: [completed]

jobs:
  auto-merge:
    # pull_request_target: only Dependabot PRs. check_suite: only suites on
    # Dependabot branches (the reusable workflow applies the same filter).
    if: >-
      (github.event_name == 'check_suite' &&
       startsWith(github.event.check_suite.head_branch, 'dependabot/')) ||
      github.event.pull_request.user.login == 'dependabot[bot]'
    uses: <YOUR_ORG>/Actions/.github/workflows/automation-dependabot-auto-merge.yml@ed2f18b2b505b44086972d3a782a2820cc1c0fe4 # v1.7.4
    secrets: inherit
```

> **Important**: Use `pull_request_target` (not `pull_request`) so the workflow has
> write permissions on Dependabot PRs. The workflow only checks out the default branch
> for usage analysis — it never executes code from the PR branch. The `check_suite`
> trigger only re-drives the bypass merge for an already-`merge/approved` Dependabot
> PR; it never runs the evaluation pipeline or checks out PR-branch code.

Requires the org-level setting **"Send secrets to workflows from pull requests
created by Dependabot"** to be enabled under Org Settings > Actions > General.

### Pinning the decision logic

The supply-chain, breaking-change, and decision steps run committed scripts
(`scripts/supply-chain-check.sh`, `breaking-change-check.sh`,
`auto-merge-decide.sh`, `pr-green-merge.sh`) rather than inline heredocs.
Because this is a reusable workflow that runs in **your** repo's checkout, each
of those jobs self-checks-out `Coalfire-CF/Actions` and invokes the script from
there.

The checkout uses the workflow's own commit (`job.workflow_sha`), so pinning
the `uses:` line by SHA also pins the decision scripts. Dependabot bumps both
together. Do not pass `actions_ref`. It is deprecated: a value that differs
from the workflow's own commit is ignored with a warning, and it is only used
as a fallback if `job.workflow_sha` is empty.

## Inputs

| Input | Required | Default | Description |
|-------|----------|---------|-------------|
| `aws_region` | No | `us-east-1` | AWS region for OIDC, S3, and Bedrock |
| `s3_cache_bucket` | No | `my-dependabot-cache` | S3 bucket for analysis cache |
| `scorecard_threshold` | No | `5` | Minimum OpenSSF Scorecard score (0-10) |
| `first_party_prefix` | No | `Coalfire-CF/` | Dependency-name prefix treated as first-party; Scorecard gate waived for matches (all other gates still apply) |
| `auto_merge_method` | No | `squash` | Merge method: merge, squash, or rebase |
| `bedrock_model_id` | No | `us.anthropic.claude-haiku-4-5-20251001-v1:0` | Bedrock model ID for changelog analysis |
| `cache_ttl_days` | No | `30` | Days before cached analysis expires |
| `actions_ref` | No | - | Deprecated. Ignored with a warning; scripts load from the workflow's own commit. Fallback only if `job.workflow_sha` is empty. |
| `slack_channel_id` | No | - | Slack channel for failure alerts |
| `automerge_environment` | No | `mt-automerge` | GitHub Environment that holds the App secrets; `decide` and `remerge` run in it |

## Secrets

| Secret | Required | Description |
|--------|----------|-------------|
| `AUTOMERGE_DEPENDABOT_ROLE_ARN` | **Yes** | IAM role ARN for OIDC (S3 + Bedrock) |
| `AUTOMERGE_CLIENT_ID` | **Yes** | GitHub App client ID (environment secret) |
| `AUTOMERGE_APP_PRIVATE_KEY` | **Yes** | GitHub App PEM private key (environment secret) |
| `SLACK_BOT_TOKEN` | No | Slack bot token for failure notifications |

## Decision Matrix

| Condition | Decision | Labels Applied |
|-----------|----------|---------------|
| Terraform module/provider | Skip | `merge/skipped`, `blocked/terraform-no-tests` |
| All checks green — **patch** (no vulns, good scorecard, no breaking changes) | Approve + auto-merge | `merge/approved`, `risk/low` |
| All checks green — **minor** (no vulns, good scorecard, no breaking changes) | Approve + auto-merge | `merge/approved`, `risk/medium` |
| Known vulnerability | Block | `merge/blocked`, `risk/high`, `blocked/known-vuln` |
| Low scorecard | Block | `merge/blocked`, `risk/high`, `blocked/low-scorecard` |
| Major version bump | Block | `merge/blocked`, `risk/high`, `blocked/major-bump` |
| Breaking change in changelog | Block | `merge/blocked`, `risk/high`, `blocked/breaking-change` |
| First-party `uses:` path missing at the new ref (renamed or removed upstream) | Block | `merge/blocked`, `risk/high`, `blocked/missing-uses-path` |
| Commit or push not from Dependabot | Manual review | `merge/manual-review`, `risk/high`, `blocked/untrusted-commit` |
| Commit provenance not verifiable (API error, missing history) | Manual review | `merge/manual-review`, `risk/high` |
| PR head moved during the run | No change | none (the run for the newer head decides) |

## Commit provenance gate

The PR author stays `dependabot[bot]` even when someone else pushes to the
branch. The author alone does not show who produced the code. Before it
approves, the decide job runs `scripts/pr-commit-provenance.sh` at the PR head
SHA that it approves. Both rules must pass:

- **Commit identity.** Every commit in `base...head` is authored by
  `dependabot[bot]`, committed by `web-flow`, has a verified signature, and has
  one parent (no merge commits). The check fails closed past 250 commits.
- **Pusher.** The repository activity log for the branch shows only Dependabot
  pushes, from the head back to Dependabot's last branch creation or
  force-push. GitHub records who pushed, so this rule holds even if commit
  metadata is forged.

`scripts/pr-green-merge.sh` runs the same check at the head it merges, before
the approval check. That covers the inline merge, the `check_suite` re-merge,
and the reconcile sweep. The sweep reports a refusal as a warning and a
step-summary row. For PRs authored by `ci-automerge-app[bot]` (repo-bootstrap
proposals), only the pusher rule applies, with the App as the trusted pusher.

Outcomes:

- `untrusted`: evidence of a change not made by Dependabot (for example
  `pushed-by:<login>` or `commit-author:<sha>`). The PR gets
  `merge/manual-review` and `blocked/untrusted-commit`, and a comment names the
  reason.
- `indeterminate`: the check could not be completed (for example an API error,
  a push not yet in the activity log after about two minutes, or no branch
  creation in the visible history). The PR gets `merge/manual-review` with no
  comment. To recover, re-run the workflow or comment `@dependabot rebase`.

Pressing "Update branch" or pushing to a Dependabot branch takes the PR out of
auto-merge. Use `@dependabot rebase` instead. After a manual change, use
`@dependabot recreate` to restore auto-merge, or review and merge the PR
yourself.

A head that moves during a run (a newer push) is left alone: the run logs a
notice and the run for the newer head decides. A push made with a workflow's
`GITHUB_TOKEN` does not start a new `pull_request_target` run, so the PR keeps
the labels from its last evaluation. It still does not merge: the App's
approval is bound to the old head, and the merge path re-checks provenance at
the current head and refuses.

If a repo has not synced labels yet and `blocked/untrusted-commit` cannot be
added, the workflow logs a warning and applies the other labels.

## Example: Blocked PR Comment

When a PR is blocked, the workflow posts a comment with the blocking reasons and
the Bedrock analysis. This example is from a `actions/github-script` 8 -> 9 major
bump:

> ### Auto-Merge Blocked
>
> **actions/github-script@9** did not pass automated checks.
>
> #### Blocking Reasons
>
> - `blocked/major-bump`
>
> #### Analysis
>
> While the current scripts only use the standard injected `github` object
> (which should continue to work), the upgrade to ESM-only @actions/github v9
> could introduce compatibility issues and requires verification that the
> `github` object remains properly injected.
>
> Please review and merge manually if appropriate.

The analysis references the repo's actual usage because the workflow checks out the
default branch and searches for how the dependency is used before calling Bedrock.

## Cost Estimate

With ~2,700 Dependabot PRs/month and ~80% cache hit rate at steady state:

- **Bedrock (Haiku 4.5)**: ~$0.50-2.00/month
- **S3**: Negligible (tiny JSON files)
- **GitHub Actions**: Minimal (API calls only, no builds)

## Security Controls

| NIST 800-53 | Implementation |
|-------------|---------------|
| AC-6 (Least Privilege) | Per-job permissions, scoped OIDC role, dedicated Bedrock-only policy |
| AU-3 (Audit) | All decisions recorded as PR labels and step summaries |
| IA-2 (Identification) | OIDC for AWS, GitHub App for approvals |
| SC-28 (Data at Rest) | S3 SSE encryption for cache bucket |
| SI-7 (Software Integrity) | All actions SHA-pinned, OSV + Scorecard checks |
| SI-10 (Input Validation) | All expressions via env blocks, jq for JSON construction |
| CM-3 (Change Control) | Major bumps blocked, breaking changes detected, terraform gated, auto-merge limited to Dependabot-made commits and pushes |
| SA-11 (Supply Chain) | Multi-layer: OSV vulns, Scorecard posture, Bedrock changelog analysis |

## Rollout

1. Run `automation-label-sync.yml` on target repos
1. Enable on a few repos in dry-run (observe labels, no auto-merge)
1. Enable auto-merge on those repos, monitor for 1 week
1. Expand to remaining repos

## Grouped-PR support (v0.9.0)

Dependabot [grouped version
updates](https://docs.github.com/en/code-security/dependabot/dependabot-version-updates/optimizing-pr-creation-version-updates)
are fully supported: every dependency in the PR is evaluated **individually** (per-dep OSV, Scorecard, release-notes/AI
breaking analysis, per-dep S3 cache keys) and folded into aggregates:

| Aggregate | Semantics |
|---|---|
| `osv_clear` / `scorecard_pass` | AND across all dependencies |
| `semver_type` | max across all dependencies (backed by fetch-metadata's `update-type`, whose literal format is `version-update:semver-major` — the decide gate suffix-matches it) |
| `has_breaking_changes` | OR across all dependencies |
| first-party waiver | only when **every** dependency matches `first_party_prefix` |

**Fail-closed**: any per-dependency query ERROR (OSV/Bedrock failure, metadata parse ambiguity) routes the PR to
`merge/manual-review` — never approved on a partial evaluation. New job outputs: `check_errors` (both check jobs),
`dependency_group`, `deps_b64`, `parse_error` (classify). New decision value: `manual`.

The recommended repo config groups **minor+patch only** (majors arrive as individually-reviewable singleton PRs; the
group-major gate is defense-in-depth):

```yaml
groups:
  org-actions:
    applies-to: version-updates
    patterns: ["Coalfire-CF/*"]
    update-types: ["minor", "patch"]
  third-party:
    applies-to: version-updates
    patterns: ["*"]
    exclude-patterns: ["Coalfire-CF/*"]
    update-types: ["minor", "patch"]
```

`automation-dependabot-refresh.yml`'s generator emits this block automatically for the github-actions ecosystem.

## Generated config shape (automation-dependabot-refresh.yml)

The generator writes each consumer's `dependabot.yml` to keep PR count and CI
runs down:

| Rule | Effect |
|---|---|
| Example dirs (`example/` or `examples/` path segment) are dropped | No PRs for example code. Set `include_examples: "true"` to keep them. |
| Non-terraform test dirs (`test/` or `tests/`) get their own entry | All minor and patch test deps (for example the terratest `go.mod`) land in one PR, so one live test run per wave. Majors stay single PRs. |
| Terraform `coalfire-modules` group (`*::github::Coalfire-CF/*`, all update types) | Dependabot names git modules per module call, so this puts every first-party module bump in a directory into one PR. The catch-all `terraform` group excludes the same pattern, or its group-by subgroups take the modules and no PR opens. |
| `open-pull-requests-limit: 2` on terraform and test entries | Caps PRs that need a human. Security updates are not counted. |
| `version_interval` (default `weekly`) for every ecosystem except github-actions | github-actions stays on `default_interval` (daily) because org-actions pin bumps carry generator fixes. |

Terraform test fixtures stay in the main terraform entry so a provider bump
still moves root and fixtures in one PR.

Old PRs are not closed when the config changes. To close PRs that a newer PR
already covers (same dependency, same files), dispatch
`automation-dependabot-reconcile.yml` with `close_duplicates: true`. It is
dry-run unless `dry_run: false` is passed; scope a canary with `repo`.
