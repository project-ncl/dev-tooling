#!/usr/bin/env bash
#
# sync-dependabot.sh - merge the shared Dependabot configuration from
# project-ncl/shared-github-actions into the dependabot.yml (or .yaml) of every
# repo in a GitHub org, and open one PR per repo that changes.
#
# The shared configuration is read from shared-github-actions/.github/:
#   dependabot.yml           the github-actions entry (added if a repo has none)
#   dependabot-<eco>.yml     one fragment per package ecosystem (maven, gradle, sbt, ...),
#                            merged only into a repo that already has that ecosystem
#
# Merge rules (applied to every updates[] entry of the ecosystem):
#   cooldown.default-days    set to the fragment's value
#   cooldown.exclude         union, existing order kept
#   groups.<name>            added if absent, the repo's own definition wins
#   ignore                   items appended if their dependency-name is missing
#   everything else          untouched; entries are never added (except github-actions),
#                            removed or reordered
#
# A repo opts out with a comment in its dependabot file:
#   # shared-sync: skip maven          whole ecosystem, including its cooldown
#
# DRY-RUN BY DEFAULT: nothing is changed unless --execute is given.
#
# Requires: gh (authenticated, 'repo' scope), jq, yq (mikefarah, v4.54.3 or later), base64.

set -uo pipefail

OWNER="project-ncl"
HOST="github.com"
SOURCE_REPO="shared-github-actions"
SOURCE_DIR=".github"
REF="HEAD"
LOCAL_SOURCE=""
BRANCH="sync-dependabot"
TITLE="Sync dependabot configuration"
MIN_YQ="4.54.3"
REPOS=()
EXECUTE=0
DETECT=0
DEBUG=0
COLOR=auto

usage() {
    cat <<'EOF'
Usage: sync-dependabot.sh [options]

Merges the shared Dependabot configuration from project-ncl/shared-github-actions
into each repo's .github/dependabot.yml (or .yaml) and opens one PR per repo that
changes. DRY-RUN BY DEFAULT: use --execute to create branches and PRs.

Options:
  -o, --owner ORG         GitHub org/user to process (default: project-ncl)
  -H, --host HOST         GitHub host (default: github.com), e.g. github.<mycompany>.com
  -r, --repo NAME         Restrict to this repo name (repeatable; default: all
                          non-archived repos that have a dependabot file)
      --ref REF           Tag, branch or commit of shared-github-actions to read
                          the fragments from (default: HEAD, the default branch)
      --source-dir DIR    Read the fragments from a local .github directory instead
                          of GitHub (to test changes before they are released)
      --detect-ecosystems Also add a missing maven/gradle/sbt entry when the repo
                          root has pom.xml / build.gradle(.kts) / build.sbt
                          (default: off; only github-actions is ever added)
      --branch NAME       Branch to create in each repo (default: sync-dependabot)
      --title TEXT        PR title and commit message
  -x, --execute           Create branches, commit and open PRs (default: dry-run)
  -n, --dry-run           Report only (this is the default; accepted for clarity)
  -d, --debug             Verbose output
      --color             Force coloured output (default: only on a terminal and
                          when NO_COLOR is unset)
      --no-color          Disable coloured output
  -h, --help              Show this help

Per repo, the outcome is one of: UNCHANGED (merge is semantically identical, so no
PR even if formatting would differ), WOULD PR (dry-run), PR (created), SKIPPED
(branch or open PR already exists, or no dependabot file), FAILED.

Exit status: 1 if any repo failed, 2 on usage/setup errors, else 0.
EOF
}

C_RESET="" C_DIM="" C_GREEN="" C_YELLOW="" C_CYAN="" C_BOLD_RED=""

init_colors() {
    if [[ "$COLOR" == "auto" ]]; then
        if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then COLOR=always; else COLOR=never; fi
    fi
    [[ "$COLOR" == "always" ]] || return 0
    C_RESET=$'\033[0m'      C_DIM=$'\033[2m'
    C_GREEN=$'\033[32m'     C_YELLOW=$'\033[33m'
    C_CYAN=$'\033[36m'      C_BOLD_RED=$'\033[1;31m'
}

color_for() {
    case "$1" in
        OK)              printf '%s' "$C_GREEN" ;;
        DRY|WOULD)       printf '%s' "$C_CYAN" ;;
        WARN|SKIP)       printf '%s' "$C_YELLOW" ;;
        ERROR)           printf '%s' "$C_BOLD_RED" ;;
        DEBUG)           printf '%s' "$C_DIM" ;;
    esac
}

log() {
    [[ "$1" == "DEBUG" && $DEBUG -eq 0 ]] && return 0
    local c; c=$(color_for "$1")
    printf '%s%s [%s] %s%s\n' "$c" "$(date +%H:%M:%S)" "$1" "${*:2}" "${c:+$C_RESET}"
}
die() { log ERROR "$*" >&2; exit 2; }

# ---------------------------------------------------------------- arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|--owner)          OWNER="${2:?missing value for $1}"; shift 2 ;;
        -H|--host)           HOST="${2:?missing value for $1}"; shift 2 ;;
        -r|--repo)           REPOS+=("${2:?missing value for $1}"); shift 2 ;;
        --ref)               REF="${2:?missing value for $1}"; shift 2 ;;
        --source-dir)        LOCAL_SOURCE="${2:?missing value for $1}"; shift 2 ;;
        --detect-ecosystems) DETECT=1; shift ;;
        --branch)            BRANCH="${2:?missing value for $1}"; shift 2 ;;
        --title)             TITLE="${2:?missing value for $1}"; shift 2 ;;
        -x|--execute)        EXECUTE=1; shift ;;
        -n|--dry-run)        EXECUTE=0; shift ;;
        -d|--debug)          DEBUG=1; shift ;;
        --color)             COLOR=always; shift ;;
        --no-color)          COLOR=never; shift ;;
        -h|--help)           usage; exit 0 ;;
        *) usage >&2; die "Unknown option: $1" ;;
    esac
done

init_colors

# ---------------------------------------------------------------- preflight
for tool in gh jq yq base64 diff; do
    command -v "$tool" >/dev/null || die "$tool not found"
done
# Point every gh call at one host, and check auth for that host only. Plain
# 'gh auth status' checks all configured hosts, so an unreachable one (e.g. an
# enterprise host while off VPN) would fail the check for an unrelated host.
export GH_HOST="$HOST"
gh auth status --hostname "$HOST" >/dev/null 2>&1 \
    || die "gh is not authenticated for $HOST (run: gh auth login --hostname $HOST)"

yq_version_line=$(yq --version 2>&1)
[[ "$yq_version_line" == *mikefarah* ]] || die "yq must be mikefarah/yq v4 (found: $yq_version_line)"
YQ_VERSION=$(sed -E 's/.*version v?([0-9.]+).*/\1/' <<<"$yq_version_line")
[[ "$YQ_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "cannot parse the yq version from: $yq_version_line"
# Older yq versions format the output differently, which would add needless changes to the PRs.
if [[ "$(printf '%s\n%s\n' "$MIN_YQ" "$YQ_VERSION" | sort -V | head -n1)" != "$MIN_YQ" ]]; then
    die "yq $YQ_VERSION is too old: version $MIN_YQ or later is required"
fi
log INFO "yq $YQ_VERSION"

TMP=$(mktemp -d) || die "cannot create temp dir"
trap 'rm -rf "$TMP"' EXIT

if [[ $EXECUTE -eq 1 ]]; then
    log INFO "MODE: EXECUTE (branches and PRs will be created)"
else
    log INFO "MODE: DRY-RUN (no changes; use --execute to create PRs)"
fi

# ---------------------------------------------------------------- fragments
SRC="$OWNER/$SOURCE_REPO"
if [[ -n "$LOCAL_SOURCE" ]]; then
    [[ -d "$LOCAL_SOURCE" ]] || die "--source-dir $LOCAL_SOURCE is not a directory"
    SRC_SHA="local"
    log INFO "Reading fragments from local directory $LOCAL_SOURCE"
else
    SRC_SHA=$(gh api "repos/$SRC/commits/$REF" --jq .sha 2>/dev/null) \
        || die "cannot resolve ref '$REF' in $SRC"
    log INFO "Reading fragments from $SRC at $REF ($SRC_SHA)"
fi

fetch_source() { # name destination
    if [[ -n "$LOCAL_SOURCE" ]]; then
        cp "$LOCAL_SOURCE/$1" "$2"
    else
        gh api -H "Accept: application/vnd.github.raw+json" \
            "repos/$SRC/contents/$SOURCE_DIR/$1?ref=$SRC_SHA" >"$2"
    fi
}

mkdir -p "$TMP/frag"
BASELINE="$TMP/frag/dependabot.yml"
fetch_source dependabot.yml "$BASELINE" || die "cannot read $SOURCE_DIR/dependabot.yml from $SRC"

# Ecosystem fragments are discovered, not hard-coded.
FRAGMENTS=()
if [[ -n "$LOCAL_SOURCE" ]]; then
    mapfile -t frag_names < <(find "$LOCAL_SOURCE" -maxdepth 1 -type f -printf '%f\n' \
        | grep -E '^dependabot-[A-Za-z0-9_-]+\.yml$' | sort)
else
    mapfile -t frag_names < <(gh api "repos/$SRC/contents/$SOURCE_DIR?ref=$SRC_SHA" --jq '.[].name' \
        | grep -E '^dependabot-[A-Za-z0-9_-]+\.yml$' | sort)
fi
for name in "${frag_names[@]}"; do
    fetch_source "$name" "$TMP/frag/$name" || die "cannot read $SOURCE_DIR/$name from $SRC"
    FRAGMENTS+=("$TMP/frag/$name")
    log DEBUG "fragment $name ($(yq '.updates[0]."package-ecosystem"' "$TMP/frag/$name"))"
done
log INFO "Found ${#FRAGMENTS[@]} ecosystem fragment(s): ${frag_names[*]:-none}"

# ---------------------------------------------------------------- merge
# Ecosystems the tool can merge: github-actions plus one per fragment.
KNOWN_ECOSYSTEMS=(github-actions)
for frag in "${FRAGMENTS[@]+"${FRAGMENTS[@]}"}"; do
    KNOWN_ECOSYSTEMS+=("$(yq '.updates[0]."package-ecosystem"' "$frag")")
done

# Prints 1 if the target has the opt-out comment "# shared-sync: skip <ecosystem>", else 0.
is_skipped() { # target ecosystem
    if grep -qE "shared-sync: skip $2([[:space:]]|\$)" "$1"; then echo 1; else echo 0; fi
}

# Warns about "# shared-sync: skip X" comments where X is not an ecosystem the tool
# knows (for example the unsupported "skip maven.ignore"), so a repo does not believe
# it has opted out when it has not.
warn_unknown_skips() { # target repo
    local token known k
    while read -r token; do
        known=0
        for k in "${KNOWN_ECOSYSTEMS[@]}"; do [[ "$token" == "$k" ]] && known=1; done
        [[ $known -eq 1 ]] || log WARN "$2 - ignoring 'shared-sync: skip $token': only a whole ecosystem can be skipped (${KNOWN_ECOSYSTEMS[*]})"
    done < <(grep -oE 'shared-sync: skip [A-Za-z0-9._-]+' "$1" | awk '{print $3}')
}

# Fails (non-zero) if a repo already has a catch-all group in a github-actions entry,
# because it could swallow the shared-github-actions group (first match wins).
check_catch_all() { # target
    local n
    n=$(yq '[.updates[] | select(."package-ecosystem" == "github-actions") | (.groups // {})
            | to_entries[] | select(.key != "shared-github-actions")
            | select((.value.patterns // []) | contains(["*"]))] | length' "$1") || return 1
    [[ "$n" == "0" ]]
}

# merge_fragment FRAGMENT TARGET ALLOW_ADD
merge_fragment() {
    local frag="$1" target="$2" add="$3" eco n
    eco=$(yq '.updates[0]."package-ecosystem"' "$frag") || return 1
    [[ "$(is_skipped "$target" "$eco")" == 1 ]] && { log DEBUG "  $eco: skipped by comment"; return 0; }

    n=$(ECO=$eco yq '[.updates[] | select(."package-ecosystem" == strenv(ECO))] | length' "$target") || return 1
    if [[ "$n" == 0 ]]; then
        [[ "$add" == 1 ]] || return 0
        # Append the entry without the comments yq attaches to it in the source file.
        ECO=$eco yq '[.updates[] | select(."package-ecosystem" == strenv(ECO))] | .[0] | ... comments=""' \
            "$frag" >"$TMP/entry.yml" || return 1
        ENTRY="$TMP/entry.yml" yq -i '.updates += [load(strenv(ENTRY))]' "$target" || return 1
        log INFO "  $eco: entry added"
        return 0
    fi

    # shellcheck disable=SC2016  # the yq expression is not a shell string
    ECO=$eco FRAG="$frag" yq -i '
      load(strenv(FRAG)).updates[0] as $f |
      (.updates[] | select(."package-ecosystem" == strenv(ECO))) |= (
        . as $e |
        (if $f.cooldown then
           .cooldown = $f.cooldown |
           .cooldown.exclude = (((($e.cooldown.exclude // []) + ($f.cooldown.exclude // [])) | unique) | (.[] |= . line_comment = ""))
         else . end) |
        (if $f.groups then .groups = (($f.groups * (.groups // {}))) else . end) |
        (if $f.ignore then
           .ignore = ((.ignore // []) + ($f.ignore | map(select(."dependency-name" as $n |
                      ($e.ignore // []) | map(."dependency-name") | contains([$n]) | not))))
         else . end))' "$target"
}

semantic() { yq -o=json '.' "$1" | jq -S .; }

changed_lines() { # file-a file-b [diff options]
    local a="$1" b="$2"; shift 2
    diff -U0 "$@" --label a --label b "$a" "$b" | grep -E '^[-+]' | grep -cvE '^(\+\+\+|---) (a|b)$'
}

# Ecosystems with a build file in the repo root (only used with --detect-ecosystems).
detect_ecosystems() { # repo
    local names
    names=$(gh api "repos/$1/contents/" --jq '.[].name' 2>/dev/null) || return 0
    grep -qxF pom.xml <<<"$names" && echo maven
    grep -qE '^(build|settings)\.gradle(\.kts)?$' <<<"$names" && echo gradle
    grep -qxF build.sbt <<<"$names" && echo sbt
    return 0
}

# ---------------------------------------------------------------- discovery
mapfile -t ALL_REPOS < <(gh repo list "$OWNER" --no-archived --limit 1000 \
    --json name,defaultBranchRef --jq '.[] | [.name, .defaultBranchRef.name] | @tsv' | sort) \
    || die "gh repo list failed for $OWNER"

declare -a TARGETS
for row in "${ALL_REPOS[@]}"; do
    name="${row%%$'\t'*}"
    [[ "$name" != "$SOURCE_REPO" ]] || continue
    if [[ ${#REPOS[@]} -gt 0 ]]; then
        match=0
        for r in "${REPOS[@]}"; do [[ "$r" == "$name" ]] && match=1; done
        [[ $match -eq 1 ]] || continue
    fi
    TARGETS+=("$row")
done
for r in "${REPOS[@]+"${REPOS[@]}"}"; do
    found=0
    for row in "${TARGETS[@]+"${TARGETS[@]}"}"; do [[ "${row%%$'\t'*}" == "$r" ]] && found=1; done
    [[ $found -eq 1 ]] || log WARN "repo '$r' not found among non-archived repos of $OWNER"
done
log INFO "Processing ${#TARGETS[@]} repo(s)"

# ---------------------------------------------------------------- per repo
PR_COUNT=0 WOULD=0 UNCHANGED=0 SKIPPED=0 FAILED=0
declare -a SUMMARY

record() { SUMMARY+=("$(printf '%-9s %-40s %s' "$1" "$2" "${3:-}")"); }
fail() { FAILED=$((FAILED + 1)); log ERROR "$1 - $2"; record FAILED "$1" "$2"; }
skip() { SKIPPED=$((SKIPPED + 1)); log SKIP "$1 - $2"; record SKIPPED "$1" "$2"; }

pr_body() { # real-lines total-lines paths
    cat <<EOF
Merge the shared Dependabot configuration from \`$SRC\` (\`$REF\`, commit \`$SRC_SHA\`) into \`$3\`.

- one PR per release of \`$SOURCE_REPO\`: all \`project-ncl/shared-github-actions/*\` bumps are grouped (\`shared-github-actions\` group)
- a cooldown is present on every managed ecosystem entry
- Quarkus 4.x (major) updates of the Quarkus platform BOM and Maven plugin are ignored until we migrate; minor, patch and security updates still flow

Only the managed keys were changed. Existing entries, \`ignore\` items and comments are kept.

The file was rewritten with \`yq\` $YQ_VERSION, which normalises formatting (indentation, comment padding, blank lines between entries). $2 changed lines in total, $1 ignoring whitespace. Use [Hide whitespace](?w=1) when reviewing the files tab.

To opt out, add a comment to the file, for example \`# shared-sync: skip maven\` (this skips that whole ecosystem, including its cooldown).

Created by \`dev-tooling/sync-dependabot.sh\`.
EOF
}

process_repo() { # row
    local name default repo path out sha work orig new total real dep
    IFS=$'\t' read -r name default <<<"$1"
    repo="$OWNER/$name"
    log INFO "Checking $repo"

    # Find the dependabot file; both spellings are in use.
    path="" out=""
    for p in .github/dependabot.yml .github/dependabot.yaml; do
        if out=$(gh api "repos/$repo/contents/$p" 2>&1); then path="$p"; break; fi
        [[ "$out" == *"404"* || "$out" == *"Not Found"* ]] || { fail "$repo" "cannot read $p: ${out//$'\n'/ }"; return; }
    done
    [[ -n "$path" ]] || { skip "$repo" "no .github/dependabot.yml or .yaml"; return; }
    sha=$(jq -r .sha <<<"$out")

    work="$TMP/work/$name"; mkdir -p "$work"
    orig="$work/original.yml"; new="$work/new.yml"
    jq -r .content <<<"$out" | base64 -d >"$orig" || { fail "$repo" "cannot decode $path"; return; }
    yq '.' "$orig" >/dev/null 2>&1 || { fail "$repo" "$path is not valid YAML"; return; }
    cp "$orig" "$new"

    warn_unknown_skips "$orig" "$repo"
    check_catch_all "$new" || { fail "$repo" "a github-actions group matches '*' and could swallow shared-github-actions"; return; }

    # github-actions baseline: added when missing. Other ecosystems only where present
    # (or detected from the repo root with --detect-ecosystems).
    merge_fragment "$BASELINE" "$new" 1 || { fail "$repo" "merge of dependabot.yml failed"; return; }
    local detected=""
    [[ $DETECT -eq 0 ]] || detected=$(detect_ecosystems "$repo")
    local frag eco add
    for frag in "${FRAGMENTS[@]+"${FRAGMENTS[@]}"}"; do
        eco=$(yq '.updates[0]."package-ecosystem"' "$frag")
        add=0; grep -qxF "$eco" <<<"$detected" && add=1
        merge_fragment "$frag" "$new" "$add" || { fail "$repo" "merge of $(basename "$frag") failed"; return; }
    done

    if [[ "$(semantic "$orig")" == "$(semantic "$new")" ]]; then
        UNCHANGED=$((UNCHANGED + 1)); log INFO "$repo - UNCHANGED"; record UNCHANGED "$repo"; return
    fi

    total=$(changed_lines "$orig" "$new")
    real=$(changed_lines "$orig" "$new" -w -B)
    log INFO "$repo - $path: $total changed lines ($real ignoring whitespace)"
    diff -u --label "a/$path" --label "b/$path" "$orig" "$new" | sed 's/^/    /'

    if [[ $EXECUTE -eq 0 ]]; then
        WOULD=$((WOULD + 1)); log DRY "WOULD open PR in $repo from branch $BRANCH"
        record "WOULD PR" "$repo" "$real real / $total total lines"; return
    fi

    # Safe re-run: do nothing if our branch or an open PR already exists.
    if gh api "repos/$repo/git/ref/heads/$BRANCH" >/dev/null 2>&1; then
        skip "$repo" "branch $BRANCH already exists"; return
    fi
    local base_sha
    base_sha=$(gh api "repos/$repo/git/ref/heads/$default" --jq .object.sha 2>&1) \
        || { fail "$repo" "cannot read $default: ${base_sha//$'\n'/ }"; return; }
    out=$(gh api -X POST "repos/$repo/git/refs" -f "ref=refs/heads/$BRANCH" -f "sha=$base_sha" 2>&1) \
        || { fail "$repo" "cannot create branch: ${out//$'\n'/ }"; return; }
    out=$(gh api -X PUT "repos/$repo/contents/$path" -f "message=$TITLE" \
            -f "content=$(base64 -w0 <"$new")" -f "sha=$sha" -f "branch=$BRANCH" 2>&1) \
        || { fail "$repo" "cannot commit $path: ${out//$'\n'/ }"; return; }
    dep=$(gh api -X POST "repos/$repo/pulls" -f "title=$TITLE" -f "head=$BRANCH" -f "base=$default" \
            -f "body=$(pr_body "$real" "$total" "$path")" --jq .html_url 2>&1) \
        || { fail "$repo" "branch pushed but cannot open PR: ${dep//$'\n'/ }"; return; }
    PR_COUNT=$((PR_COUNT + 1)); log OK "PR $dep"; record PR "$repo" "$dep"
}

for row in "${TARGETS[@]+"${TARGETS[@]}"}"; do
    process_repo "$row"
done

# ---------------------------------------------------------------- summary
echo
log INFO "Summary"
printf '%s\n' "${SUMMARY[@]+"${SUMMARY[@]}"}"
echo
if [[ $EXECUTE -eq 1 ]]; then
    log INFO "prs=$PR_COUNT unchanged=$UNCHANGED skipped=$SKIPPED failed=$FAILED"
else
    log INFO "DRY-RUN: would_pr=$WOULD unchanged=$UNCHANGED skipped=$SKIPPED failed=$FAILED (re-run with --execute to create PRs)"
fi

[[ $FAILED -eq 0 ]] || exit 1
exit 0
