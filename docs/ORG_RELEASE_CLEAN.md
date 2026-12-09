# Release Artifact Cleaner

## What This Does

> **This workflow REMOVES files from your release artifacts.**
>
> When a GitHub release is created, a **cleaned tarball** is produced that **excludes**
> directories and files you specify (or the defaults listed below). The cleaned tarball
> is uploaded as a release asset alongside the standard GitHub-generated source archives.
>
> **Your repository, branches, and tags are never modified.** Only the tarball asset is affected.

When release-please creates a new release — or when the version it would cut
already has a GitHub Release (a hand-cut tag) — `release-please.yml` triggers
several parallel jobs:

```text
release (release-please, or a loud tag-collision precheck)
  |
  ├── release-clean   -- Builds a cleaned tarball (THIS FEATURE)
  ├── trivy-scan      -- Trivy security scan (full repo)
  ├── gitleaks-scan   -- Secret detection across full repo history
  ├── notify-release  -- Slack release notification (if configured; skipped on collision)
  └── notify-failure  -- Slack failure notification (if any job fails)
```

A pre-existing tag is not allowed to skip the tarball, checksum, cosign
bundles, or scans **when it points at the same commit this run would have
tagged**. The Release job still fails so the collision is visible. If the
existing tag points at a **different** commit, those jobs stay skipped so
cosign cannot sign one tree while Trivy/Gitleaks scan another.

The `release-clean` job:

1. Checks out the code at the release tag on an **isolated, ephemeral runner**
1. Validates all inputs against an allowlist (rejects special characters and path traversal)
1. Removes `.git/` (always), plus any configured directories and files
1. Packages the remaining files into `<repo>-<tag>-clean.tar.gz`
1. Generates a SHA256 checksum file (`<repo>-<tag>-clean.tar.gz.sha256`)
1. Uploads both to the GitHub release as downloadable assets
1. Also uploads both as workflow artifacts (retained for 30 days)
1. Writes a step summary with archive details for the Actions run log

**Scan jobs are not affected.** They run on their own runners with a full, unmodified checkout — `.github/`, `docs/`,
and everything else are still scanned.

## What Gets Removed by Default

**This is on by default.** If you call `release-please.yml` without any `with:` overrides, the following are stripped
from the clean tarball:

### Directories

| Directory | Why |
|-----------|-----|
| `.github/` | CI/CD workflows, issue templates, PR templates — not needed by consumers |
| `docs/` | Repository documentation — not needed at runtime |
| `.claude/` | Claude Code project configuration — development tooling only |

### Files

| File | Why |
|------|-----|
| `CHANGELOG.md` | Release history — available on the GitHub release page |
| `release-please-config.json` | Release-please configuration — release tooling only |
| `.release-please-manifest.json` | Release-please state — release tooling only |
| `.gitignore` | Git configuration — not relevant to published artifacts |
| `.gitattributes` | Git configuration — not relevant to published artifacts |
| `CLAUDE.md` | Claude Code instructions — development tooling only |
| `.claudeignore` | Claude Code ignore rules — development tooling only |

### Always Removed

| Path | Why |
|------|-----|
| `.git/` | Git metadata — always removed, not configurable, never belongs in a release artifact |

**If a listed file or directory does not exist in your repo, it is skipped gracefully — no error, no failure.**

## How to Use

### Default Behavior (No Changes Needed)

If you already call `release-please.yml`, you automatically get clean tarballs on your next release:

```yaml
# .github/workflows/release-please.yml
name: Release

on:
  push:
    branches:
      - main

permissions:
  contents: write
  pull-requests: write
  issues: write

jobs:
  create-release:
    uses: Coalfire-CF/Actions/.github/workflows/release-please.yml@72d0360b99f80252dda40f6dfefc252f5a66edb3 # v0.10.0
    secrets: inherit
```

After a release is created, the release page will have:

- `<repo>-<tag>-clean.tar.gz` — the cleaned tarball
- `<repo>-<tag>-clean.tar.gz.sha256` — SHA256 checksum

The tarball extracts into a `<repo>-<tag>/` directory, matching the GitHub auto-generated archive convention.

### Custom Exclusions

Add or change which directories and files are removed:

```yaml
jobs:
  create-release:
    uses: Coalfire-CF/Actions/.github/workflows/release-please.yml@72d0360b99f80252dda40f6dfefc252f5a66edb3 # v0.10.0
    secrets: inherit
    with:
      clean_exclude_dirs: '.github,docs,.claude,.ci,tests'
      clean_exclude_files: 'CHANGELOG.md,Makefile,release-please-config.json,.release-please-manifest.json,.gitignore,.gitattributes,CLAUDE.md,.claudeignore'
```

Values are **comma-separated, no spaces around commas**. Each entry must match `[a-zA-Z0-9._/-]` — special characters
and `..` (path traversal) are rejected.

### Disable Clean Release Entirely

If you do not want a cleaned tarball attached to your releases:

```yaml
jobs:
  create-release:
    uses: Coalfire-CF/Actions/.github/workflows/release-please.yml@72d0360b99f80252dda40f6dfefc252f5a66edb3 # v0.10.0
    secrets: inherit
    with:
      clean_release: false
```

## Inputs Reference

| Input | Type | Default | Description |
|-------|------|---------|-------------|
| `clean_release` | boolean | `true` | Set to `false` to skip clean tarball creation entirely |
| `clean_exclude_dirs` | string | `.github,docs,.claude` | Comma-separated directories to remove |
| `clean_exclude_files` | string | `CHANGELOG.md,release-please-config.json,.release-please-manifest.json,.gitignore,.gitattributes,CLAUDE.md,.claudeignore` | Comma-separated files to remove |
| `publish_draft` | boolean | `false` | Publish the draft release after assets upload. See [Immutable releases](#immutable-releases). |

## Immutable releases

Immutable releases are on for the org. A published immutable release rejects
asset uploads with `HTTP 422: Cannot upload assets to an immutable release`, so
without the steps below the clean tarball, checksum, cosign bundles and scan
results never attach. The workflow run still passes.

1. In `release-please-config.json`, add both keys to the package:

   ```json
   "draft": true,
   "force-tag-creation": true
   ```

   `force-tag-creation` creates the tag when the draft is created. Without it
   the tag only appears on publish and release-please cannot find the last
   release.

2. In the caller, pass `publish_draft: true`:

   ```yaml
   uses: Coalfire-CF/Actions/.github/workflows/release-please.yml@<sha> # vX.Y.Z
   with:
     publish_draft: true
   ```

3. Verify on the next release: the release shows the `-clean.tar.gz`, `.sha256`
   and `.bundle` assets and is marked immutable.

The `publish-release` job publishes only when release-clean succeeded (or is
off) and the `-clean.tar.gz` asset is attached. Otherwise it leaves the draft
and exits non-zero. Re-run the failed jobs, then `publish-release`.

If the run fails after release-please created the draft (for example a label
error in the `Release` job), re-run the whole workflow run. The precheck finds
the draft at the release commit (verdict `RESUME`), skips release-please, and
runs the asset and publish jobs against it. Needs Actions v1.1.2 or later.

Repos that publish the draft from their own workflow (mtcs-ksi, cs-anthracite,
driftctlGov) keep `publish_draft` off.

## Secrets Reference (Optional)

| Secret | Required | Description |
|--------|----------|-------------|
| `RELEASE_APP_ID` | No | GitHub App ID for the release automation app |
| `RELEASE_APP_PRIVATE_KEY` | No | GitHub App private key (PEM format) |
| `COSIGN_PRIVATE_KEY` | With `cosign_sign` | cosign signing key |
| `COSIGN_PASSWORD` | With `cosign_sign` | cosign key password |

The job runs in the GitHub Environment named by the `release_environment` input (default `mt-release`). Store these
secrets there. Trigger the caller with `push` to the default branch: a `pull_request` run, even a merged `closed` run,
has ref `refs/pull/<n>/merge` and is rejected at the environment gate. The environment has one deployment branch rule,
for the default branch, so a branch run cannot read them. `scripts/app-environment-provision.sh` creates and checks
the environment. With the App secrets set, the workflow generates short-lived app tokens (1 hour expiry) for
consistent permissions across public and private repos. Without them it falls back to `github.token` and shows a
warning. Downstream repos pass these via `secrets: inherit`.

The environment protects these secrets only when it is the only place they are stored. A same-name organization or
repository secret stays readable from any branch, and is used when the environment has none.

## Security Controls

| Control | NIST 800-53 | Description |
|---------|-------------|-------------|
| Input validation | SI-10 | All inputs validated against allowlist regex; path traversal (`..`) rejected |
| No shell interpolation | SC-28 | Inputs passed via `env:` blocks, never direct `${{ }}` in shell scripts |
| GitHub App authentication | IA-2 | Optional app token for consistent permissions across public/private repos; falls back to `github.token` |
| SHA256 checksum | SI-7 | Integrity verification for the released artifact |
| Step summary | AU-3 | Audit trail of what was built, excluded, and uploaded |
| Least privilege | AC-6 | Only requires `contents: write` (+ `pull-requests`/`issues` write for release-please) |

## Verifying a Download

After downloading the tarball from a release:

```bash
# Verify checksum
sha256sum -c <repo>-<tag>-clean.tar.gz.sha256

# Extract
tar -xzf <repo>-<tag>-clean.tar.gz

# Confirm excluded files are absent
ls <repo>-<tag>/
```

## Complementary: .gitattributes

GitHub's auto-generated source archives (the default `.tar.gz` and `.zip` on every release) respect `.gitattributes`
`export-ignore` directives. If you want those auto-generated archives cleaned as well, add a `.gitattributes` to your
repo:

```gitattributes
.github/ export-ignore
docs/ export-ignore
.claude/ export-ignore
CHANGELOG.md export-ignore
CLAUDE.md export-ignore
.claudeignore export-ignore
release-please-config.json export-ignore
.release-please-manifest.json export-ignore
```

This is **complementary** — the workflow handles the explicit `-clean.tar.gz` asset, `.gitattributes` handles the
auto-generated archives. Both approaches leave the repository untouched.

## FAQ

**Q: Will this break my CI scans (Trivy)?**
No. Each scan job runs on its own isolated runner with a fresh, full checkout. They never see the cleaned copy.

**Q: Does this modify my repository, branches, or tags?**
No. The job checks out code into an ephemeral runner workspace, deletes files from that workspace only, packages the
result, and the runner is destroyed when the job finishes.

**Q: What if I list a file/directory that doesn't exist in my repo?**
It is skipped with a log message. The workflow continues without error.

**Q: Does this need any additional secrets?**
Optionally. If `RELEASE_APP_ID` and `RELEASE_APP_PRIVATE_KEY` are stored in the release environment (see Secrets
Reference), the workflow uses a GitHub App for authentication with short-lived tokens (1 hour). If not, it falls back
to `github.token` and shows a warning. Signing also needs `COSIGN_PRIVATE_KEY` and `COSIGN_PASSWORD` there. Downstream
repos should use `secrets: inherit` to pass these through.

**Q: Can someone inject malicious input through the exclusion lists?**
Inputs are validated against a strict allowlist regex (`^[a-zA-Z0-9._/,-]+$`) and checked for path traversal (`..`).
Invalid inputs fail the workflow immediately.
