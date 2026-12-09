#!/usr/bin/env bash
# Opens a new GitHub pull request from each hold branch, then closes the
# earlier replay pull requests for that same hold branch and deletes their
# source branches.
#
# The hold branches keep the changes. This script does not move them.
# It uses the GitHub API only: no local clone, checkout, or push.
# For each hold branch it creates a new branch at the hold branch's head commit
# and opens a pull request into its target branch.
#
# GITHUB_TOKEN must be set in the environment. The script stops without it,
# because pull requests are created and old ones closed through the GitHub API.
# The token is never written to disk or printed.
#
# Branch naming convention:
#   Hold branch:   <repo_name>/hold/<branch>
#   Target branch: <repo_name>/target/<branch>
#   Replay branch: <repo_name>/replay/<branch>-<14-digit timestamp>
#
# Every branch in hold-branches.txt must define a nested target: key.
#
# An old pull request is closed only when its head branch matches
# <repo_name>/replay/<branch>-<14-digit timestamp>. After closing it, the
# script deletes that source branch.
#
# The pull request description comes from pr_details/<repo_name>/<branch>.md
# or pr_details/<branch>.md, next to this script. Without one, the description
# is a single line naming the hold branch.
#
# Requires: curl and jq. No local git clone is used.
#
# Usage, from any directory. Both --repo and --branch are optional:
#   .../open-pr-from-hold-branches.sh
#   .../open-pr-from-hold-branches.sh --repo <repo_name>
#   .../open-pr-from-hold-branches.sh --repo <repo_name> --branch <repo_name>/hold/<branch>
#   .../open-pr-from-hold-branches.sh --branch <repo_name>/hold/<branch>
#
# With no --repo, every repository block in hold-branches.txt is considered.
# With no --branch, every branch under the selected repository block(s) is used.

set -euo pipefail
# Tracing would print expanded arguments, including the token. Keep it off.
set +x

SOURCES=()
REPO_ARG=""
HOLD_LIST=""
TOKEN=""

DEFAULT_REPO_URL="https://github.com/sachinnay/bot-test-data"

# Parsed config across all repo blocks in hold-branches.txt.
ALL_REPOS=()
declare -A REPO_LABELS=()
declare -A REPO_BRANCHES=()   # repo -> newline-separated branch names
declare -A BRANCH_TARGET=()   # "repo|branch" -> target branch

die() {
  echo "error: $*" >&2
  exit 1
}

warn() {
  echo "  warning: $*" >&2
}

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}

# Prints the GitHub API base for a repo URL, for example
# https://api.github.com/repos/owner/repo.
api_base_from_repo_url() {
  local repo_url="$1"
  local url rest host path
  url="${repo_url%/}"
  url="${url%.git}"
  [[ "$url" == https://* ]] || die "repo url must start with https:// : $repo_url"
  rest="${url#https://}"
  host="${rest%%/*}"
  path="${rest#*/}"
  [[ -n "$host" && -n "$path" && "$path" != "$rest" ]] || die "cannot parse $repo_url"
  if [[ "$host" == "github.com" ]]; then
    printf 'https://api.github.com/repos/%s' "$path"
  else
    printf 'https://%s/api/v3/repos/%s' "$host" "$path"
  fi
}

# Calls the GitHub API and prints the response body.
# A non-2xx status prints the body on stderr and returns 1.
api_request() {
  local method="$1" url="$2"
  shift 2
  local raw code payload
  raw="$(curl -sS -X "$method" \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN") \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -w $'\n%{http_code}' \
    "$@" \
    "$url")" || return 1
  code="${raw##*$'\n'}"
  payload="${raw%$'\n'*}"
  if [[ "$code" -lt 200 || "$code" -ge 300 ]]; then
    echo "$payload" >&2
    return 1
  fi
  printf '%s' "$payload"
}

# GET request to the GitHub API. The token is passed through a file descriptor
# so it never appears in the process list.
api_get() {
  curl -sS -f --get \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN") \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "$1"
}

# PATCH request that closes a pull request.
api_close() {
  printf '{"state":"closed"}' | api_request PATCH "$1" \
    -H "Content-Type: application/json" --data-binary @- >/dev/null
}

# Prints "<number><TAB><head_branch>" for each open pull request into $4
# whose head branch is exactly <repo>/replay/<leaf>-<14-digit timestamp>.
# The match is done on the string, not as a regex, so the prefix is literal.
find_old_replay_prs() {
  local api="$1" repo="$2" leaf="$3" base="$4" page=1 body count
  local prefix="${repo}/replay/${leaf}-" base_enc
  base_enc="$(jq -rn --arg v "$base" '$v | @uri')"
  while :; do
    body="$(api_get "$api/pulls?state=open&base=$base_enc&per_page=100&page=$page")" || return 1
    printf '%s' "$body" | jq -r --arg p "$prefix" '
      .[]
      | select(.head.ref | startswith($p))
      | select(.head.ref[($p | length):] | test("^[0-9]{14}$"))
      | "\(.number)\t\(.head.ref)"'
    count="$(printf '%s' "$body" | jq 'length')"
    [[ "$count" -lt 100 ]] && break
    page=$((page + 1))
  done
}

# Reads all project blocks from hold-branches.txt.
# Every branch must have a nested target: key.
read_all_repos() {
  local list="$1"
  local line trimmed key value current_repo="" in_branches=0
  local current_branch="" branch_indent=0
  [[ -f "$list" ]] || die "$list does not exist"

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    trimmed="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$trimmed" || "$trimmed" == \#* ]] && continue

    if [[ "$line" != [[:space:]]* ]]; then
      in_branches=0
      current_branch=""
      current_repo="${trimmed%:}"
      [[ -n "$current_repo" ]] || die "empty repo name in $list"
      ALL_REPOS+=("$current_repo")
      REPO_BRANCHES["$current_repo"]=""
      continue
    fi

    [[ -n "$current_repo" ]] || die "indented line before any repo header: $trimmed"

    if [[ "$trimmed" == "branches:" ]]; then
      in_branches=1
      continue
    fi

    if [[ "$in_branches" -eq 1 ]]; then
      local indent="${line%%[![:space:]]*}"
      if [[ "$trimmed" == "- "* ]]; then
        local name="${trimmed#- }"
        name="${name%:}"
        [[ -n "$name" ]] || die "empty branch name under $current_repo"
        [[ "$name" != *[[:space:]]* ]] || die "branch name cannot contain spaces: $name"
        current_branch="$name"
        branch_indent=${#indent}
        if [[ -z "${REPO_BRANCHES[$current_repo]}" ]]; then
          REPO_BRANCHES["$current_repo"]="$name"
        else
          REPO_BRANCHES["$current_repo"]+=$'\n'"$name"
        fi
        continue
      fi
      [[ -n "$current_branch" && ${#indent} -gt $branch_indent ]] \
        || die "unexpected line under branches of $current_repo: $trimmed"
      key="${trimmed%%:*}"
      value="${trimmed#*:}"
      value="${value#"${value%%[![:space:]]*}"}"
      case "$key" in
        target)
          [[ -n "$value" ]] || die "empty target for $current_branch under $current_repo"
          BRANCH_TARGET["${current_repo}|${current_branch}"]="$value"
          ;;
        *) die "unknown setting for $current_branch under $current_repo: $key" ;;
      esac
      continue
    fi

    key="${trimmed%%:*}"
    key="${key%"${key##*[![:space:]]}"}"
    value="${trimmed#*:}"
    value="${value#"${value%%[![:space:]]*}"}"
    case "$key" in
      label) REPO_LABELS["$current_repo"]="$value" ;;
      *) die "unknown setting under $current_repo: $key" ;;
    esac
  done < "$list"

  [[ ${#ALL_REPOS[@]} -gt 0 ]] || die "no repos listed in $list"

  local r b
  for r in "${ALL_REPOS[@]}"; do
    [[ -n "${REPO_BRANCHES[$r]:-}" ]] || die "repo $r has no branches"
    while IFS= read -r b; do
      [[ -n "$b" ]] || continue
      [[ -n "${BRANCH_TARGET[${r}|${b}]:-}" ]] \
        || die "branch $b under $r has no target (target is compulsory)"
    done <<< "${REPO_BRANCHES[$r]}"
  done
}

process_branch() {
  local script_dir="$1" repo="$2" name="$3" base="$4" api="$5" label="$6" stamp="$7"
  local leaf="${name##*/}"
  local branch="${repo}/replay/${leaf}-${stamp}"

  echo
  echo "Hold branch $name (repo: $repo)"
  echo "  new branch $branch from $base"

  local from_enc to_enc compare ahead_by head_sha subject
  from_enc="$(jq -rn --arg v "$base" '$v | @uri')"
  to_enc="$(jq -rn --arg v "$name" '$v | @uri')"
  compare="$(api_request GET "$api/compare/${from_enc}...${to_enc}")" \
    || die "cannot compare $base with $name"
  ahead_by="$(printf '%s' "$compare" | jq -r '.ahead_by')"

  if [[ "$ahead_by" -eq 0 ]]; then
    echo "  already contained in $base, skipping"
    return 0
  fi

  head_sha="$(printf '%s' "$compare" | jq -r '.commits[-1].sha')"
  subject="$(printf '%s' "$compare" | jq -r '.commits[0].commit.message | split("\n")[0]')"
  if [[ "$ahead_by" -gt 1 ]]; then
    subject="Replay $name"
  fi

  # Read the old replay pull requests before creating the branch, so the new one is not in the list.
  local old_prs=""
  if old_prs="$(find_old_replay_prs "$api" "$repo" "$leaf" "$base")"; then
    local old_count=0
    [[ -n "$old_prs" ]] && old_count="$(printf '%s\n' "$old_prs" | wc -l)"
    echo "  found $old_count open replay pull request(s) for $repo/$leaf"
  else
    warn "could not list old pull requests, they will be left open"
    old_prs=""
  fi

  echo "  creating $branch at ${head_sha:0:7}"
  local ref_body
  ref_body="$(jq -n --arg r "refs/heads/$branch" --arg s "$head_sha" '{ref: $r, sha: $s}')"
  printf '%s' "$ref_body" | api_request POST "$api/git/refs" \
    -H "Content-Type: application/json" --data-binary @- >/dev/null \
    || die "could not create branch $branch"

  # Prefer pr_details/<repo>/<leaf>.md, then pr_details/<leaf>.md, else a one-line default.
  local description="Replays hold branch $name."
  if [[ -f "$script_dir/pr_details/$repo/$leaf.md" ]]; then
    description="$(tr -d '\r' < "$script_dir/pr_details/$repo/$leaf.md")"
    echo "  description from pr_details/$repo/$leaf.md"
  elif [[ -f "$script_dir/pr_details/$leaf.md" ]]; then
    description="$(tr -d '\r' < "$script_dir/pr_details/$leaf.md")"
    echo "  description from pr_details/$leaf.md"
  fi

  local pr_body created new_num
  pr_body="$(jq -n \
    --arg h "$branch" --arg b "$base" --arg title "$subject" --arg d "$description" \
    '{head: $h, base: $b, title: $title, body: $d}')"
  if ! created="$(printf '%s' "$pr_body" | api_request POST "$api/pulls" \
    -H "Content-Type: application/json" --data-binary @-)"; then
    api_request DELETE "$api/git/refs/heads/$branch" >/dev/null || true
    die "could not create the pull request for $branch. Deleted $branch."
  fi
  new_num="$(printf '%s' "$created" | jq -r '.number')"
  echo "  opened #$new_num: $(printf '%s' "$created" | jq -r '.html_url')"

  if [[ -n "$label" ]]; then
    local label_body
    label_body="$(jq -n --arg l "$label" '{labels: ($l | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)))}')"
    if ! printf '%s' "$label_body" | api_request POST "$api/issues/$new_num/labels" \
      -H "Content-Type: application/json" --data-binary @- >/dev/null; then
      warn "opened #$new_num but could not apply label $label"
    fi
  fi

  if [[ -n "$old_prs" ]]; then
    local num source
    while IFS=$'\t' read -r num source; do
      [[ -n "$num" ]] || continue
      if api_close "$api/pulls/$num"; then
        echo "  closed #$num ($source)"
        if api_request DELETE "$api/git/refs/heads/$source" >/dev/null; then
          echo "  deleted branch $source"
        else
          warn "closed #$num but could not delete branch $source"
        fi
      else
        warn "could not close #$num ($source)"
      fi
    done <<< "$old_prs"
  fi
}

main() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo|-r)
        [[ $# -ge 2 ]] || die "$1 needs a value"
        REPO_ARG="$2"
        shift 2
        ;;
      --branch|--source|-b|-s)
        [[ $# -ge 2 ]] || die "$1 needs a value"
        IFS=',' read -r -a parts <<< "$2"
        for p in "${parts[@]}"; do
          p="${p//[[:space:]]/}"
          [[ -n "$p" ]] && SOURCES+=("$p")
        done
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown argument: $1 (see --help)"
        ;;
    esac
  done

  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  HOLD_LIST="$script_dir/hold-branches.txt"
  read_all_repos "$HOLD_LIST"

  # Determine which repos to run.
  local selected_repos=()
  if [[ -n "$REPO_ARG" ]]; then
    local found=0 r
    for r in "${ALL_REPOS[@]}"; do
      [[ "$r" == "$REPO_ARG" ]] && found=1
    done
    [[ "$found" -eq 1 ]] || die "repo $REPO_ARG is not listed in $HOLD_LIST"
    selected_repos=("$REPO_ARG")
  else
    selected_repos=("${ALL_REPOS[@]}")
  fi

  # Build the list of (repo, branch) pairs to run.
  local run_repos=() run_branches=()
  if [[ ${#SOURCES[@]} -eq 0 ]]; then
    local r b
    for r in "${selected_repos[@]}"; do
      while IFS= read -r b; do
        [[ -n "$b" ]] || continue
        run_repos+=("$r")
        run_branches+=("$b")
      done <<< "${REPO_BRANCHES[$r]}"
    done
  else
    local asked r b matched
    for asked in "${SOURCES[@]}"; do
      matched=0
      for r in "${selected_repos[@]}"; do
        while IFS= read -r b; do
          [[ -n "$b" ]] || continue
          if [[ "$b" == "$asked" ]]; then
            run_repos+=("$r")
            run_branches+=("$b")
            matched=1
          fi
        done <<< "${REPO_BRANCHES[$r]}"
      done
      [[ "$matched" -eq 1 ]] || die "$asked is not listed under ${selected_repos[*]} in $HOLD_LIST"
    done
  fi

  # A token is mandatory: branches and pull requests all go through the API.
  TOKEN="${GITHUB_TOKEN:-}"
  if [[ -z "$TOKEN" ]]; then
    die "GITHUB_TOKEN is not set. Set it first (for example: read -rs GITHUB_TOKEN && export GITHUB_TOKEN), then run again."
  fi

  local repo_url="$DEFAULT_REPO_URL"
  if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
    repo_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY}"
  fi
  local api
  api="$(api_base_from_repo_url "$repo_url")"

  local stamp
  stamp="$(date +%Y%m%d%H%M%S)"

  local i repo name base label
  for ((i = 0; i < ${#run_branches[@]}; i++)); do
    repo="${run_repos[$i]}"
    name="${run_branches[$i]}"
    base="${BRANCH_TARGET[${repo}|${name}]}"
    label="${REPO_LABELS[$repo]:-}"
    process_branch "$script_dir" "$repo" "$name" "$base" "$api" "$label" "$stamp"
  done

  echo
  echo "Done."
}

# Run main only when executed directly, so the helper functions can be sourced for tests.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
