# bot-test-data

This repository hosts dependency-update test scenarios for one or more applications. The script under `scripts/` opens
pull requests from hold branches into their target branches using the GitHub API only, so no local clone, checkout, or
push is involved.

Each scenario lives on a pair of branches in this repository:

- **Hold branch:** `<repo_name>/hold/<branch>` (holds the dependency-update commit)
- **Target branch:** `<repo_name>/target/<branch>` (holds the base state for that scenario)
- **Replay branch:** `<repo_name>/replay/<branch>-<timestamp>` (created by the script on each run)

A hold branch is never merged and never receives a PR itself. Every branch listed in `scripts/hold-branches.txt` must
define a `target:` key.

## Scenarios

| Scenario | Status | Hold branch | Target branch | Expected agent behavior | Reference fix |
| --- | --- | --- | --- | --- | --- |
| Impossible upgrade | Ready | `mistral/hold/oslo-context-6.6.0` | `mistral/target/oslo-context-6.6.0` | Recognizes that `oslo.context` 6.6.0 requires Python >=3.11 while the image builds on Python 3.10 (reproduces [Netcracker/qubership-mistral#234](https://github.com/Netcracker/qubership-mistral/pull/234)) and does not merge the bump. | `e03f4dc1` (Renovate cap in `renovate.json`) |

Add a row to this table when you add a scenario, and set its status to what you have actually checked.

## Run a scenario locally

The script needs `bash`, `curl`, `jq`, and a GitHub token with write access to contents and pull requests. Set the
token in your shell, not in a file:

```bash
read -rs GITHUB_TOKEN && export GITHUB_TOKEN
```

Both `--repo` and `--branch` are optional:

```bash
# Run all branches for all repos listed in scripts/hold-branches.txt
./scripts/open-pr-from-hold-branches.sh

# Run all branches for one repo
./scripts/open-pr-from-hold-branches.sh --repo <repo_name>

# Run one branch (target is looked up from scripts/hold-branches.txt)
./scripts/open-pr-from-hold-branches.sh --repo <repo_name> --branch <repo_name>/hold/<branch>

# Run one branch without specifying --repo
./scripts/open-pr-from-hold-branches.sh --branch <repo_name>/hold/<branch>
```

For each selected hold branch the script:

1. Looks up its compulsory `target:` branch in `scripts/hold-branches.txt`.
2. Compares the hold branch against its target branch.
3. Creates `<repo_name>/replay/<branch>-<timestamp>` at the hold branch's head commit.
4. Opens a PR into the target branch and applies the label from `scripts/hold-branches.txt`.
5. Closes earlier open PRs whose head branch is `<repo_name>/replay/<branch>-<14 digits>`, then deletes each of those source branches.

## Configuration (`scripts/hold-branches.txt`)

`scripts/hold-branches.txt` has one block per repo. The repo name is flush left and ends with a colon. `label` and
`branches` are indented under it, and every branch must specify `target:`:

```text
example-repo:
  label: breaking-change
  branches:
    - example-repo/hold/example-scenario:
        target: example-repo/target/example-scenario
```

## PR descriptions

The script looks for the PR description in:

1. `scripts/pr_details/<repo_name>/<branch>.md`
2. `scripts/pr_details/<branch>.md`

If neither file exists, it uses a one-line description that names the hold branch.

## Run from GitHub Actions

The `Create Test PRs` workflow in `.github/workflows/create-test-prs.yml` runs the script manually from GitHub Actions:

1. Go to **Actions > Create Test PRs > Run workflow**.
2. Optionally set `repo_name` and/or `branch_name`. Leave either empty to run all repos or all branches.
3. Click **Run workflow**.

The workflow uses the built-in `GITHUB_TOKEN`, with `contents: write` and `pull-requests: write`. PRs opened with
`GITHUB_TOKEN` do not trigger other workflows. If PR checks must run on the created PRs, store a personal access token
as a repository secret, such as `TEST_PR_TOKEN`, and use it in place of `secrets.GITHUB_TOKEN` in the workflow.

## Add a scenario

1. Create `<repo_name>/target/<branch>` and `<repo_name>/hold/<branch>` in this repository.
2. Add the branch and its compulsory `target:` under `<repo_name>:` in `scripts/hold-branches.txt`.
3. Optionally add `scripts/pr_details/<repo_name>/<branch>.md` (or `scripts/pr_details/<branch>.md`) with the PR description.
4. Add a row to the table above.
