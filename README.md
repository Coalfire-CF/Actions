# Coalfire Advisory GitHub Actions

Centralized reusable GitHub Actions workflows for Coalfire Advisory repositories.

## Security Posture

All workflows follow security-hardened patterns:

- **SHA-pinned actions** — All third-party actions pinned to immutable commit SHAs, not mutable tags
- **Script injection prevention** — All `${{ }}` expressions passed via `env:` blocks, never interpolated directly in
  `run:` scripts
- **Least-privilege permissions** — Each workflow declares minimum required `permissions:`
- **Explicit secrets** — Secrets forwarded explicitly where possible instead of blanket `secrets: inherit`
- **Dependency pinning** — Tools like markdownlint-cli2 and yq pinned to specific versions with integrity checks

## Workflows

File, workflow and job names follow the cs-delta naming contract. See
[docs/PIPELINE_NAMING.md](docs/PIPELINE_NAMING.md), which also has the
v1.0.0 old-to-new rename table for callers.

### PR Workflows

Called by downstream repos on pull requests.

| Workflow | File | Description |
|----------|------|-------------|
| Trivy PR | `ci-security-trivy.yml` | Security scanning of changed Terraform files |
| Gitleaks | `ci-security-gitleaks.yml` | Secret detection on PR commits |
| Govulncheck | `ci-security-govulncheck.yml` | Known-vulnerability scan for Go modules (reachable code only). Takes `working_directory` (default `.`) ([docs](docs/ORG_GOVULNCHECK.md)) |
| Terraform Validate | `ci-terraform-validate.yml` | `terraform init` + `terraform validate` with a sticky PR comment per directory. Takes `working_directory` (default `.`) — **repos with no root module must set or matrix it**, or the gate validates an empty directory — and `pr_comment` (`always` default, `failure`, `never`) |
| Terraform fmt | `ci-terraform-format.yml` | Format check and auto-fix for Terraform files |
| Terraform Docs | `ci-terraform-docs.yml` | Verifies `README.md` matches the module; never pushes. Authors regenerate locally with the pinned pre-commit hook. Drift fails human PRs with the diff and warns on Dependabot PRs ([docs](docs/ORG_TERRAFORM_DOCS.md)) |
| Terraform Plan | `deploy-terraform-plan.yml` | Terraform plan with PR comment |
| Terraform Apply | `deploy-terraform-apply.yml` | Terraform apply (manual trigger or post-merge) |
| Ansible Lint | `ci-ansible-lint.yml` | yamllint `--strict` and ansible-lint. Takes the caller's `requirements_file` (required) and `working_directory` (default `.`). Any finding or tool error fails ([docs](docs/ORG_ANSIBLE_LINT.md)) |
| Markdown Lint | `ci-markdown.yml` | Lint changed markdown files with the org markdownlint policy. Lines are limited to 120 characters (tables and code exempt). Takes `ignore_globs` for generated Markdown |
| Dependabot Refresh | `automation-dependabot-refresh.yml` | Auto-detect ecosystems and regenerate dependabot.yml |
| Dependabot Auto-Merge | `automation-dependabot-auto-merge.yml` | Evaluate and auto-merge non-terraform Dependabot PRs ([docs](docs/ORG_DEPENDABOT_AUTO_MERGE.md)) |
| Label Sync | `automation-label-sync.yml` | Sync Dependabot auto-merge label taxonomy to downstream repos ([taxonomy](docs/ORG_LABEL_TAXONOMY.md)) |
| Trivy Exception Review | `automation-trivy-exception-review.yml` | Weekly review of Trivy `.trivyignore` exceptions |
| Terraform Source Pin | `ci-terraform-source-pin.yml` | SHA-preferred pin gate for Coalfire-CF module sources **and** workflow `uses:` refs — advisory (`strict: false`) ([docs](docs/ORG_SOURCE_PIN.md)) |
| Terraform Version Band | `ci-terraform-version-band.yml` | Enforces the org Terraform version band `>= 1.15.7, < 2.0.0` — advisory ([docs](docs/ORG_VERSION_BAND.md)) |
| OPA Policy Check | `ci-policy-opa.yml` | Tier-1 advisory OPA/Rego policy-as-code runner ([docs](docs/ORG_OPA.md)) |
| Terratest | `ci-terratest.yml` | Reusable Terratest / behavioral-test harness with multi-cloud OIDC ([docs](docs/ORG_TERRATEST.md)) |

### Release Workflows

Called on merge to main.

| Workflow | File | Description |
|----------|------|-------------|
| Release | `release-please.yml` | Release-please + security scans + clean tarball + Slack notification |
| Release Clean | `release-clean-archive.yml` | Produces stripped release tarball (no .github/, docs/, etc.) |
| Trivy Release | `release-security-trivy.yml` | Full-repo Trivy scan on release |
| Gitleaks Release | `release-security-gitleaks.yml` | Full-history secret scan on release |

### Utility Workflows

| Workflow | File | Description |
|----------|------|-------------|
| Slack Notify | `automation-slack-notify.yml` | Sends release, failure, or health-check notifications to Slack |
| Jira Sync | `automation-jira-sync.yml` | Syncs GitHub issues to Jira (Cloud or Data Center) |
| Terraform Version Check | `automation-terraform-version-check.yml` | Scheduled check for new Terraform versions, auto-creates PRs |
| Repo Bootstrap | `automation-repo-bootstrap.yml` | Daily sweeper that opens baseline-adoption PRs (pinned caller bundle from `templates/bootstrap/`) on org repos that never adopted the standard workflows ([docs](docs/ORG_REPO_BOOTSTRAP.md)) |

### Legacy / Internal

| Workflow | File | Description |
|----------|------|-------------|
| Local Release | `internal-release.yml` | Release workflow for the Actions repo itself |
| Sync Auto-Merge Labels | `internal-label-sync.yml` | Self-caller: syncs the auto-merge label taxonomy on this repo (weekly + manual) |
| Dependabot Auto-Merge (self) | `internal-dependabot-auto-merge.yml` | Self-caller: runs auto-merge evaluation on this repo's own Dependabot PRs |

## Usage

> **Pin by release SHA (RFC-0008).** Always reference these workflows as
> `@<40-hex-release-sha> # vX.Y.Z` — never `@main` or a bare tag (a moving ref is a
> supply-chain hole; the SHA makes the reference immutable and auditable). Resolve the
> SHA from the latest release tag at adoption time
> (`gh api repos/Coalfire-CF/Actions/git/refs/tags/<tag>`), and bump it deliberately when
> adopting a new release. All examples below follow this form.

### Basic Setup

Downstream repos call these workflows via `workflow_call`. Example `.github/workflows/` setup:

```yaml
# .github/workflows/release-please.yml
name: Org Release
on:
  push:
    branches: [main]

permissions:
  contents: write
  pull-requests: write
  issues: write

jobs:
  create-release:
    uses: Coalfire-CF/Actions/.github/workflows/release-please.yml@d3da485e6dd22b8485447732bd4ca0fc865df5fd # v1.8.0
    secrets: inherit
    with:
      slack_channel_id: 'C0123456789'
```

### Terraform Validate — Private Repository Access

Access to private Terraform module repositories is controlled using a GitHub App. The App ID and private key are stored
as org-level secrets with visibility set to private repositories only.

```yaml
# Private repo — pass app credentials for module access
jobs:
  validate:
    uses: Coalfire-CF/Actions/.github/workflows/ci-terraform-validate.yml@d3da485e6dd22b8485447732bd4ca0fc865df5fd # v1.8.0
    with:
      terraform_version: '1.15.7' # or omit to use .terraform-version
    secrets:
      TF_VALIDATE_APP_CLIENT_ID: ${{ secrets.TF_VALIDATE_APP_CLIENT_ID }}
      TF_VALIDATE_APP_PRIVATE_KEY: ${{ secrets.TF_VALIDATE_APP_PRIVATE_KEY }}

# Public repo — no app credentials needed
jobs:
  validate:
    uses: Coalfire-CF/Actions/.github/workflows/ci-terraform-validate.yml@d3da485e6dd22b8485447732bd4ca0fc865df5fd # v1.8.0
    with:
      terraform_version: '1.15.7' # or omit to use .terraform-version
```

### Terraform Validate — PR comments

The validate output is posted as one PR comment per `working_directory`, edited in place on every re-run (marker
`<!-- org-terraform-validate:<dir> -->`), and always written to the job summary. `pr_comment` controls when the
comment is posted:

| `pr_comment` | Behaviour |
|---|---|
| `always` (default) | Comment on every run, pass or fail |
| `failure` | Comment only when init or validate fails; an earlier failure comment is updated to "passed" once fixed |
| `never` | No PR comment; the job summary still has the output |

On fork and Dependabot PRs the token is read-only, so the comment write is skipped with a warning instead of
failing the job. If two runs for one directory race and both comment, the next run keeps the oldest and deletes
the rest. The marker key drops a leading `./` and a trailing `/`, so `./network` and `network` share one comment.

Comments written by an older release have no marker. The first run after upgrading adds one sticky comment per
directory next to them. Delete the old comments by hand; the workflow does not remove them.

A repo that matrixes over many directories should use `failure`, so a clean PR gets no validate comments:

```yaml
jobs:
  validate:
    strategy:
      matrix:
        dir: [network, compute, modules/config]
    uses: Coalfire-CF/Actions/.github/workflows/ci-terraform-validate.yml@<sha> # vX.Y.Z
    with:
      working_directory: ${{ matrix.dir }}
      pr_comment: failure
    secrets: inherit
```

### Terraform Docs

Wrapper around [terraform-docs GitHub Actions](https://github.com/terraform-docs/gh-actions).

| Input | Description | Default | Required |
|-------|-------------|---------|----------|
| `find-dir` | Root directory to extract list of directories | `disabled` | no |
| `recursive` | Update submodules recursively | `false` | no |
| `recursive-path` | Submodules path to recursively update | `modules` | no |
| `working-dir` | Comma-separated directories to generate docs for | `.` | no |

```yaml
# Root module and submodules
jobs:
  terraform-docs:
    uses: Coalfire-CF/Actions/.github/workflows/ci-terraform-docs.yml@d3da485e6dd22b8485447732bd4ca0fc865df5fd # v1.8.0
    with:
      recursive: true
```

### Slack Notifications

All workflows accept an optional `slack_channel_id` input. When provided, failure notifications are sent automatically.
The release workflow also sends release notifications.

See [docs/ORG_SLACK_NOTIFY.md](docs/ORG_SLACK_NOTIFY.md) for full setup instructions.

### Jira Integration

Syncs GitHub issues to Jira on issue creation. Supports both Jira Cloud (API token) and Jira Data Center (PAT).

See [docs/ORG_JIRA_SYNC_SETUP.md](docs/ORG_JIRA_SYNC_SETUP.md) for setup instructions.

### Release Artifact Cleaning

Releases automatically include a cleaned tarball that strips non-essential files (.github/, docs/, etc.). Enabled by
default.

See [docs/ORG_RELEASE_CLEAN.md](docs/ORG_RELEASE_CLEAN.md) for details and customization.

## Issues

Bug fixes and enhancements are managed through GitHub issues on this repository.

Issue labels:

- Bug
- Enhancement
- Documentation
- Code

