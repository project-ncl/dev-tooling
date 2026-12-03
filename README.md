# dev-tooling

Useful utilities for developing PNC.

## Tools

| Tool | Description |
|------|-------------|
| [`merge-prs.sh`](merge-prs.sh) | Bulk-merge open PRs across a GitHub organisation (or selected repos) whose title matches a pattern, once CI has passed. |
| [`pr-stats.sh`](pr-stats.sh) | Count the PRs a user authored over a date range (default: year to date), with a per-repository breakdown. |
| [`sync-dependabot.sh`](sync-dependabot.sh) | Merge the shared Dependabot configuration from `shared-github-actions` into every repo's `dependabot.yml`, as one PR per repo. |

## merge-prs.sh

Many repositories receive near-identical PRs at the same time, for example
Dependabot bumping `shared-github-actions` in every repo. `merge-prs.sh` finds
them all, checks that each is safe to merge, merges it, and deletes its branch.

**It is a dry run by default.** Nothing is changed unless you pass `--execute`.

### Requirements

- [`gh`](https://cli.github.com/), authenticated (`gh auth login`) with the `repo` scope
- [`jq`](https://jqlang.github.io/jq/)
- Bash 4+ (uses associative arrays and `mapfile`)

To merge PRs that change `.github/workflows/*`, the token also needs the
`workflow` scope:

```sh
gh auth refresh -h github.com -s workflow
```

### Usage

```sh
# See what would be merged (dry run)
./merge-prs.sh -p 'shared-github-actions'

# Actually merge
./merge-prs.sh -p 'shared-github-actions' --execute

# Restrict to some repos
./merge-prs.sh -p 'shared-github-actions' -r bacon -r pnc --execute

# Include PRs from any author, not just Dependabot
./merge-prs.sh -p 'shared-github-actions' -a any

# Approve PRs that are waiting for a review, then merge them
./merge-prs.sh -p 'shared-github-actions' --approve --execute
```

### Options

| Option | Description |
|--------|-------------|
| `-p, --pattern REGEX` | PR title regex (ERE, case-insensitive). **Required.** |
| `-o, --owner ORG` | GitHub org or user to search (default: `project-ncl`). |
| `-H, --host HOST` | GitHub host (default: `github.com`), e.g. `github.<mycompany>.com`. Only this host's authentication is checked. |
| `-r, --repo NAME` | Restrict to this repo name. Repeatable. Default: all repos. |
| `-a, --author LOGIN` | PR author. Repeatable. Default: `app/dependabot`. Use `any` to disable the filter. |
| `-m, --method METHOD` | `rebase`, `merge`, `squash` or `auto` (default). `auto` picks per repo: rebase if allowed, else merge, else squash. |
| `-x, --execute` | Actually merge and delete branches. |
| `-n, --dry-run` | Report only. This is the default. |
| `--keep-branch` | Do not delete the head branch after merging. |
| `-d, --debug` | Verbose per-PR output (head SHA, mergeable state, review, CI, method, workflow files touched). |
| `--color` / `--no-color` | Force or disable coloured output. Default: colour only on a terminal and when `NO_COLOR` is unset. |
| `--allow-no-checks` | Treat PRs with no checks at all as passing. |
| `--approve` | Approve PRs that are waiting for a review (`REVIEW_REQUIRED`) once every other check has passed, then merge them. Off by default. |
| `--approve-body TEXT` | Comment submitted with the approval. Default: none. |
| `-l, --limit N` | Maximum PRs fetched from search (default: 300). |
| `-h, --help` | Show help. |

### When a PR is merged

A PR is merged only if it is:

- open and not a draft
- free of merge conflicts
- not blocked by branch protection or required reviews (unless `--approve`
  satisfies them)
- passing on every check

Otherwise it is skipped and the reason is logged. Notes:

- PRs whose CI is still **pending** are skipped. Re-run the script later.
- With `--approve`, a PR that needs a review is approved only after it passes
  every other check. The approval is pinned to the checked head commit. PRs with
  requested changes are never approved. Your own PRs are skipped, because GitHub
  does not allow self-approval. A PR that is still blocked after approval (for
  example, because two reviewers are required) is skipped.
  Combining `--approve` with `-a any` prints a warning.
- PRs that are merely **behind** the base branch are still merged. They only
  need a rebase if GitHub reports conflicts.
- Each merge is pinned to the head commit that was checked
  (`--match-head-commit`), so a PR that changes after the check is not merged.

A summary of every PR and its outcome is printed at the end.

### Exit status

| Code | Meaning |
|------|---------|
| `0` | Success (including a dry run, and runs where PRs were skipped). |
| `1` | At least one merge or approval attempt failed. |
| `2` | Usage or setup error (bad option, missing `gh`/`jq`, not authenticated). |

## pr-stats.sh

Counts the PRs a user authored and shows which repositories they were raised
in. By default it covers the current year to date for the authenticated user.

Requires `gh` (authenticated for the chosen host), `jq` and GNU `date`.

```sh
# Year to date for the authenticated user
./pr-stats.sh

# Another host, sorted alphabetically by repo
./pr-stats.sh -H github.<mycompany>.com -s repo

# Custom range for a specific user, keeping the raw data
./pr-stats.sh -u octocat -f 2026-01-01 -t 2026-06-30 -k octocat-prs.json
```

Run `./pr-stats.sh --help` for all options.

## sync-dependabot.sh

Applies the shared Dependabot configuration kept in
[`shared-github-actions/.github/`](https://github.com/project-ncl/shared-github-actions/tree/main/.github)
to every repo that already has a `.github/dependabot.yml` (or `.yaml`), and opens
one PR per repo that changes. Give the PRs an explicit title with `--title`, then
use the same text as the `merge-prs.sh` pattern to merge them once CI has passed:

```sh
T='NCL-10136: Sync shared Dependabot config'
./sync-dependabot.sh --title "$T"                  # dry run, prints every diff
./sync-dependabot.sh --title "$T" -r pnc -r rex -x # pilot on two repos
./sync-dependabot.sh --title "$T" -x               # all repos
./merge-prs.sh -p "$T"                             # dry run of the merge
./merge-prs.sh -p "$T" -x                          # merge once CI has passed
```

**It is a dry run by default.** Nothing is changed unless you pass `--execute`.

### Requirements

- [`gh`](https://cli.github.com/), authenticated with the `repo` scope
- [`jq`](https://jqlang.github.io/jq/)
- [`yq`](https://github.com/mikefarah/yq) (mikefarah, **v4.54.3 or later**). The Python `yq` is not compatible.
- Bash 4+

### What is merged

The script reads `dependabot.yml` (the `github-actions` entry) and every
`dependabot-<ecosystem>.yml` fragment from `shared-github-actions`. The set of
fragments is discovered, so a new fragment needs no script change. Into every
`updates` entry of the matching ecosystem it merges:

| Key | Rule |
|-----|------|
| `cooldown.default-days` | Set to the fragment's value (a different existing value is overwritten). |
| `cooldown.exclude` | Union with the repo's list. Existing order is kept. |
| `groups.<name>` | Added if absent. The repo's own definition wins. |
| `ignore` | Items appended if their `dependency-name` is missing. Existing items are never edited. |

Everything else is left alone. Entries are never removed or reordered. A missing
`github-actions` entry is added. Any other ecosystem is merged only if the repo
already has it, unless `--detect-ecosystems` is given. The PR targets the default
branch only.

The file is rewritten by `yq`, which normalises formatting. A repo whose merge is
semantically identical is reported as `UNCHANGED` and gets no PR. The PR body
says that formatting was normalised and suggests the "Hide whitespace" view.

### Opting out

Add a comment to the repo's dependabot file:

```yaml
# shared-sync: skip maven
```

This skips the whole ecosystem, including its cooldown, so the repo then
maintains those itself. Skipping a single key (for example `maven.ignore`) is not
supported: such a comment is ignored and the script prints a warning.

### Options

| Option | Description |
|--------|-------------|
| `-o, --owner ORG` | GitHub org or user to process (default: `project-ncl`). |
| `-H, --host HOST` | GitHub host (default: `github.com`). Only this host's authentication is checked. |
| `-r, --repo NAME` | Restrict to this repo name. Repeatable. Default: all non-archived repos that have a dependabot file. |
| `--ref REF` | Tag, branch or commit of `shared-github-actions` to read the fragments from (default: `HEAD`). The resolved commit SHA is printed. |
| `--source-dir DIR` | Read the fragments from a local `.github` directory instead of GitHub, to test changes before they are released. |
| `--detect-ecosystems` | Also add a missing `maven`, `gradle` or `sbt` entry when the repo root has `pom.xml`, `build.gradle(.kts)` or `build.sbt`. Off by default. |
| `--branch NAME` | Branch created in each repo (default: `sync-dependabot`). |
| `--title TEXT` | PR title and commit message (default: `Sync dependabot configuration`). |
| `-x, --execute` | Create branches, commit and open PRs. |
| `-n, --dry-run` | Report only. This is the default. |
| `-d, --debug` | Verbose output. |
| `--color` / `--no-color` | Force or disable coloured output. |
| `-h, --help` | Show help. |

A re-run is safe: a repo whose branch already exists is skipped.

### Exit status

| Code | Meaning |
|------|---------|
| `0` | Success (including a dry run, and runs where repos were skipped or unchanged). |
| `1` | At least one repo failed. |
| `2` | Usage or setup error (bad option, missing tool, not authenticated). |

## License

[Apache License 2.0](LICENSE)
