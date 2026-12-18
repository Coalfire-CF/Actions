# ci-ansible-lint: Ansible and YAML lint

Reusable workflow that runs [yamllint](https://yamllint.readthedocs.io/) and
then [ansible-lint](https://docs.ansible.com/projects/lint/) on a directory of
the caller repo. Both run with `--strict`, so warnings fail too. That includes
ansible-lint rules in `warn_list`, such as `jinja[spacing]` and `experimental`.

Any nonzero exit from either tool fails the job. That covers findings, a
broken config file, and a tool crash. There is no warn-only mode.

## Inputs

| Input | Default | Meaning |
| --- | --- | --- |
| `requirements_file` | required | Pip requirements file in the caller repo, relative to the repo root. The job installs it with `pip install -r`. It must pin `ansible-lint` and `yamllint`, and should pin `ansible-core`. The job fails if the file is missing. |
| `working_directory` | `.` | Directory to lint, relative to the repo root. The job fails if the directory is missing or holds no tracked `.yml` or `.yaml` file, so a wrong path cannot pass by linting nothing. |
| `python_version` | `3.13` | Python version for `actions/setup-python`. It must satisfy the `ansible-core` version in `requirements_file`. |
| `slack_channel_id` | empty | Slack channel for failure notifications. Needs the `SLACK_BOT_TOKEN` secret. |

## Tool versions

The caller repo owns the tool versions through `requirements_file`. Use the
same file for local runs and pre-commit, so local and CI results match. Keep
it current with a Dependabot `pip` entry in the caller repo.

`ansible-core` releases set a minimum Python version. When a bump raises it,
the install step fails until `python_version` is raised too. Update both in
the same pull request.

## Config files

Each tool reads its own config. The job passes no config path and no profile.
The behavior below was measured with ansible-lint 26.11.1 and yamllint 1.38.0.

- yamllint looks for `.yamllint` (or `.yamllint.yaml`, `.yamllint.yml`) in
  `working_directory`, then in parent directories.
- ansible-lint looks for `.ansible-lint` (or `.config/ansible-lint.yml`) in
  `working_directory`, then in parent directories. Set the profile there, for
  example `profile: production`.
- ansible-lint also runs its own `yaml` rule. That rule reads `.yamllint` only
  from `working_directory`. If there is none, it uses ansible-lint's built-in
  yamllint settings, not a parent `.yamllint`.

With the default `working_directory` of `.`, both tools use the configs at the
repo root. A subdirectory without its own configs uses the parent
`.ansible-lint` and, for the yamllint step, the parent `.yamllint`. Add a
`.yamllint` to the subdirectory if ansible-lint's `yaml` rule must use the same
settings. Both tools lint only `working_directory`, not the rest of the repo.

If a tool finds no config, it uses its built-in defaults. ansible-lint then
runs without a required profile. Commit an `.ansible-lint` with a profile to
make the gate meaningful.

If the project has a roles or collections `requirements.yml`, ansible-lint can
install those dependencies from Galaxy before it lints. That run needs network
access to Galaxy.

### Linting workflow files

With `working_directory: .`, yamllint also lints `.github/workflows/`. With
`extends: default`, two warnings then fail under `--strict`:

- `truthy` on the `on:` key. Set `check-keys: false` for that rule.
- `document-start` on a file without `---`. Start each workflow with `---`, as
  in the caller example below.

A `.yamllint` that passes both tools on the caller example:

```yaml
---
extends: default
rules:
  braces:
    max-spaces-inside: 1
  comments:
    min-spaces-from-content: 1
  comments-indentation: false
  line-length:
    max: 120
  octal-values:
    forbid-implicit-octal: true
    forbid-explicit-octal: true
  truthy:
    check-keys: false
```

The `braces`, `comments`, `comments-indentation`, and `octal-values` settings
are the ones ansible-lint requires of a custom `.yamllint`. It warns when they
differ.

## Check name

The check is named `<caller job id> / Run ansible-lint and yamllint`. With the
caller below, a ruleset requires `ansible-lint / Run ansible-lint and yamllint`.

## Caller example

Add `.github/workflows/ci-ansible-lint.yml` to the repo:

```yaml
---
name: "CI: Ansible lint"

# No path filter: a required check that skips on unrelated paths passes
# without running.
on:
  pull_request:
    branches: [main]
  push:
    branches: [main]

permissions:
  contents: read

jobs:
  ansible-lint:
    uses: Coalfire-CF/Actions/.github/workflows/ci-ansible-lint.yml@a1a5b5b69b56a3268c1cdc23575fd8e6852e3d08 # v1.9.0
    with:
      requirements_file: requirements.txt
```

Pin the release commit SHA with its `# vX.Y.Z` comment (RFC-0008). The release
workflow refreshes this example after each release. Add `working_directory` when the Ansible content is in a
subdirectory, and `python_version` when the pinned `ansible-core` needs a
different Python.
