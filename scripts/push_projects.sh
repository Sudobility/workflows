#!/bin/bash

PUSH_PROJECTS_VERSION="1.10.0"

# push_projects.sh - Reusable script to update, validate, version bump, and push projects
#
# This script is meant to be sourced by a project-specific script that defines:
#   PROJECTS - Array of "path:wait_after_seconds" entries
#
# Usage in your project's push_all.sh:
#   #!/bin/bash
#   PROJECTS=(
#       "../types:0"
#       "../design_system:0"
#       "../mail_box:0"
#   )
#   source /path/to/workflows/scripts/push_projects.sh
#
# Or call directly with --projects-file:
#   ./push_projects.sh --projects-file ./projects.txt
#
# Command line options:
#   --force, -f              Force version bump on all projects even without changes
#   --subpackages, -s        Also process sub-packages in /packages directories
#   --projects-file          Read projects from a file (one per line, format: path:delay)
#   --help, -h               Show help message
#   --starting-project       Skip projects until reaching the specified project name
#   --continue-on-error, -c  Log failures and continue to the next project
#   --only <sub>             In combined repos, process only this sub-project
#                            folder (api, web, rn, ...)
#
# Combined repos: a project path may be a repo that holds several projects in
# fixed sub-folders (api, indexer, web, site, rn, extension, bot, cli) and has
# no package.json / pyproject.toml of its own. Each sub-folder is updated,
# validated and version-bumped on its own; the repo then gets ONE commit and
# ONE push. A project with a manifest at its root is handled as it always was.
#
# Environment:
#   NPM_PUBLISH_POLL_MAX       Seconds to wait for a publish to appear on the
#                              registry (default 600). A ceiling, not a duration.
#                              (The env var keeps its NPM_ name for compatibility;
#                              the registry is whatever the project's .npmrc maps
#                              a scope to — GitHub Packages for @sudobility.)
#   NPM_PUBLISH_POLL_INTERVAL  Seconds between registry checks (default 5).
#   BUN_ADD_RETRIES            Retries of a failed `bun add` (default 4).
#   BUN_ADD_RETRY_DELAY        Seconds before each retry (default 15).
#
# Note on "wait_after_seconds": since v1.2.0 this is no longer how long the
# script sleeps. After a project publishes, the script polls the registry for the
# exact version it just pushed and continues the moment it is served — usually within
# seconds. The configured number now only raises the poll's cap when it exceeds
# NPM_PUBLISH_POLL_MAX, and is still used as a plain sleep for projects that
# publish nothing to npm (private or non-npm).

set -e  # Exit on error
set -u  # Exit on undefined variable

# Disable interactive pager for git commands
export GIT_PAGER=cat
# Never wait for a username/password prompt in an unattended release run.
# Authentication failures should be reported so the project is not mistaken
# for successfully published.
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=30"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
ORANGE='\033[38;5;208m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Global flags
FORCE_MODE=false
SUBPACKAGES_MODE=false
CONTINUE_ON_ERROR=false
PROJECTS_FILE=""
STARTING_PROJECT=""
ONLY_SUBPROJECT=""
AI_COMMIT=true
AI_COMMIT_PROVIDER="claude"
AI_COMMIT_TIMEOUT=30
GIT_OPERATION_TIMEOUT=120

# Failure tracking (used with --continue-on-error)
declare -a FAILED_PROJECTS=()
declare -a FAILED_REASONS=()

# A failed `bun add` (usually a just-published version the registry does not
# serve to bun yet) is retried this many times, this many seconds apart.
BUN_ADD_RETRIES="${BUN_ADD_RETRIES:-4}"
BUN_ADD_RETRY_DELAY="${BUN_ADD_RETRY_DELAY:-15}"

# Package manager for current project (detected per-project)
PKG_MANAGER=""
PKG_LOCKFILE=""

# Whether the current project's version was bumped (set per-project).
# React Native apps are never bumped; commit messages follow this flag.
VERSION_BUMPED=true

# Whether node_modules already existed when we started this project, captured
# before the script installs anything. A node_modules this run created is
# throwaway and deleted after the build; one the developer already had is kept.
NODE_MODULES_EXISTED=true

# --- Combined repos -------------------------------------------------------
# Sub-project folder names of a combined repo, in processing order (backends
# first, so an API problem stops the run before the apps are touched).
SUBPROJECT_DIRS="api indexer web site rn extension bot cli"

# True while a sub-project of a combined repo is being processed: the
# sub-project is updated, validated and bumped, but the commit and push are
# left to the repo as a whole.
DEFER_COMMIT=false

# When set, commit_and_push uses this as the version text of the commit
# message instead of reading ./package.json (a combined repo has none).
COMMIT_VERSION_OVERRIDE=""

# "path|name@version" of every sub-project of the combined repo just processed
# that publishes a package, for the registry wait in run_push_projects.
COMBINED_PUBLISHED_IDS=()

# Print the sub-project folders of a combined repo, in processing order.
# Prints nothing for an ordinary project: one with its own package.json or
# pyproject.toml, or one with no recognised sub-folder that holds a manifest.
detect_subprojects() {
    local repo_dir="$1"
    local found="" sub

    if [ -f "$repo_dir/package.json" ] || [ -f "$repo_dir/pyproject.toml" ]; then
        return 0
    fi
    [ -e "$repo_dir/.git" ] || return 0

    for sub in $SUBPROJECT_DIRS; do
        if [ -f "$repo_dir/$sub/package.json" ] || [ -f "$repo_dir/$sub/pyproject.toml" ]; then
            found="$found $sub"
        fi
    done
    echo "${found# }"
}

# Version of the project in a directory, from pyproject.toml or package.json.
read_project_version() {
    local project_dir="$1"
    local version=""
    if [ -f "$project_dir/package.json" ]; then
        version=$(bun -e "console.log(require('$(js_path "$project_dir/package.json")').version)" 2>/dev/null) || version=""
    elif [ -f "$project_dir/pyproject.toml" ]; then
        version=$(grep -m1 '^version = "' "$project_dir/pyproject.toml" 2>/dev/null | sed -E 's/^version = "([^"]+)".*/\1/')
    fi
    echo "$version"
}

# Detect package manager based on lockfile
detect_package_manager() {
    local project_dir="$1"

    if [ -f "$project_dir/pyproject.toml" ] && [ ! -f "$project_dir/package.json" ]; then
        PKG_MANAGER="python"
        PKG_LOCKFILE=""
        log_info "Detected package manager: python (pyproject.toml)"
        return
    fi

    if [ -f "$project_dir/bun.lock" ] || [ -f "$project_dir/bun.lockb" ]; then
        PKG_MANAGER="bun"
        PKG_LOCKFILE="bun.lock"
    elif [ -f "$project_dir/pnpm-lock.yaml" ]; then
        PKG_MANAGER="pnpm"
        PKG_LOCKFILE="pnpm-lock.yaml"
    elif [ -f "$project_dir/yarn.lock" ]; then
        PKG_MANAGER="yarn"
        PKG_LOCKFILE="yarn.lock"
    elif [ -f "$project_dir/package-lock.json" ]; then
        PKG_MANAGER="npm"
        PKG_LOCKFILE="package-lock.json"
    else
        # Default to npm if no lockfile found
        PKG_MANAGER="npm"
        PKG_LOCKFILE="package-lock.json"
    fi

    log_info "Detected package manager: $PKG_MANAGER (lockfile: $PKG_LOCKFILE)"
}

# Terminate a process and any descendants it spawned. This matters for AI
# CLIs and git hooks: killing only the parent can leave a child holding the
# command-substitution pipe open forever.
kill_process_tree() {
    local pid="$1"
    local child

    for child in $(pgrep -P "$pid" 2>/dev/null || true); do
        kill_process_tree "$child"
    done

    kill "$pid" 2>/dev/null || true
}

# Run a command with a timeout (in seconds). Returns 143 on timeout.
run_with_timeout() {
    local seconds=$1; shift
    "$@" &
    local pid=$!
    (
        # The watchdog runs inside command substitutions for git push and AI
        # messages. Kill its timer too, or the orphaned sleep keeps the output
        # pipe open until the full timeout expires.
        local timer_pid
        trap 'kill "$timer_pid" 2>/dev/null || true' EXIT
        sleep "$seconds" &
        timer_pid=$!
        wait "$timer_pid" || exit 0
        if kill -0 "$pid" 2>/dev/null; then
            kill_process_tree "$pid"
        fi
    ) &
    local watchdog=$!
    local exit_code=0
    wait "$pid" || exit_code=$?
    kill "$watchdog" 2>/dev/null; wait "$watchdog" 2>/dev/null || true
    return $exit_code
}

# True when the current branch has commits the remote does not.
#
# Working-tree cleanliness alone is NOT a safe "nothing to do" signal: a repo
# whose work is committed but never pushed looks identical to an untouched one,
# which silently strands commits and lets a published package drift ahead of
# its git history.
has_unpushed_commits() {
    git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1 || return 1
    [ "$(git rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)" -gt 0 ]
}

# Some older repositories accidentally track node_modules. Installs change
# those files locally, but dependency snapshots must never trigger or enter a
# release commit. Keep the exclusion in status checks and staging alike.
has_project_changes() {
    ! git diff --quiet -- . ':(exclude)node_modules' ||
        ! git diff --cached --quiet -- . ':(exclude)node_modules' ||
        [ -n "$(git ls-files --others --exclude-standard -- . ':(exclude)node_modules')" ]
}

# Run package manager install command
pm_install() {
    local packages=("$@")

    case "$PKG_MANAGER" in
        bun)
            if [ ${#packages[@]} -eq 0 ]; then
                bun install
            else
                # "No version matching "^X.Y.Z" found ... (but package exists)"
                # has two causes in a publish cascade, and each attempt below
                # handles both: bun's packument cache is stale (cleared before
                # every retry), or the registry's abbreviated metadata, which
                # bun reads, lags the full document that `npm view` reads by a
                # few seconds right after a publish (only waiting fixes that).
                # Never mix package managers.
                local attempt=1
                until bun add "${packages[@]}"; do
                    if [ "$attempt" -gt "$BUN_ADD_RETRIES" ]; then
                        log_error "bun add failed after $BUN_ADD_RETRIES retries; stopping without invoking npm"
                        return 1
                    fi
                    log_warning "bun add failed; clearing bun manifest cache and retrying in ${BUN_ADD_RETRY_DELAY}s (retry $attempt/$BUN_ADD_RETRIES)"
                    bun pm cache rm >/dev/null 2>&1 || true
                    sleep "$BUN_ADD_RETRY_DELAY"
                    attempt=$((attempt + 1))
                done
            fi
            ;;
        pnpm)
            if [ ${#packages[@]} -eq 0 ]; then
                pnpm install
            else
                pnpm add "${packages[@]}"
            fi
            ;;
        yarn)
            if [ ${#packages[@]} -eq 0 ]; then
                yarn install
            else
                yarn add "${packages[@]}"
            fi
            ;;
        npm|*)
            if [ ${#packages[@]} -eq 0 ]; then
                npm install --legacy-peer-deps
            else
                npm install "${packages[@]}" --save-exact=false --legacy-peer-deps
            fi
            ;;
    esac
}

# Run package manager script
pm_run() {
    local script="$1"
    shift

    case "$PKG_MANAGER" in
        bun)
            if [ $# -gt 0 ]; then
                bun run "$script" "$@"
            else
                bun run "$script"
            fi
            ;;
        pnpm)
            if [ $# -gt 0 ]; then
                pnpm run "$script" "$@"
            else
                pnpm run "$script"
            fi
            ;;
        yarn)
            if [ $# -gt 0 ]; then
                yarn run "$script" "$@"
            else
                yarn run "$script"
            fi
            ;;
        npm|*)
            if [ $# -gt 0 ]; then
                npm run "$script" -- "$@"
            else
                npm run "$script"
            fi
            ;;
    esac
}

# Run package manager exec (npx equivalent)
pm_exec() {
    local cmd="$1"
    shift

    case "$PKG_MANAGER" in
        bun)
            if [ $# -gt 0 ]; then
                bunx "$cmd" "$@"
            else
                bunx "$cmd"
            fi
            ;;
        pnpm)
            if [ $# -gt 0 ]; then
                pnpm exec "$cmd" "$@"
            else
                pnpm exec "$cmd"
            fi
            ;;
        yarn)
            if [ $# -gt 0 ]; then
                yarn exec "$cmd" "$@"
            else
                yarn exec "$cmd"
            fi
            ;;
        npm|*)
            if [ $# -gt 0 ]; then
                npx "$cmd" "$@"
            else
                npx "$cmd"
            fi
            ;;
    esac
}

# A shell path as the JavaScript runtime can open it.
#
# Under Git Bash on Windows a path reads /c/Users/..., which bun and node — native
# Windows programs — resolve as C:\c\Users\..., so require() and writeFileSync()
# on it fail. cygpath -m gives C:/Users/..., which both resolve, and which needs
# no escaping inside a quoted JavaScript string. Elsewhere it is the path as is.
js_path() {
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$1"
    else
        printf '%s' "$1"
    fi
}

# In-place sed with either sed: BSD (macOS) takes the backup suffix as a
# separate argument, GNU (Linux, Git Bash) reads `-i ''` as the script.
sed_inplace() {
    if sed --version >/dev/null 2>&1; then
        sed -i "$@"
    else
        sed -i '' "$@"
    fi
}

# Bump version using package manager
pm_version_bump() {
    case "$PKG_MANAGER" in
        bun)
            # Bun's version command creates a git tag, while this workflow
            # creates the commit and tag policy itself. Update package.json
            # directly through Bun instead.
            local current_version major minor patch next_version
            current_version=$(bun pm pkg get version | tr -d '"') || return 1
            IFS='.' read -r major minor patch <<< "$current_version"
            if [ -z "$major" ] || [ -z "$minor" ] || [ -z "$patch" ]; then
                log_error "Cannot parse package version: $current_version"
                return 1
            fi
            next_version="${major}.${minor}.$((patch + 1))"
            bun pm pkg set "version=$next_version"
            ;;
        pnpm)
            # pnpm uses npm version under the hood
            npm version patch --no-git-tag-version
            ;;
        yarn)
            yarn version --patch --no-git-tag-version
            ;;
        npm|*)
            npm version patch --no-git-tag-version
            ;;
    esac
}

# Ensure NPM_TOKEN is set for private package access.
# Always prefer the token from ~/.npmrc over an existing env var, because
# project-level .npmrc files reference ${NPM_TOKEN} and the env var may
# hold a stale or different token.
if [ -f "$HOME/.npmrc" ]; then
    EXTRACTED_TOKEN=$(grep '_authToken=' "$HOME/.npmrc" 2>/dev/null | grep -v '${NPM_TOKEN}' | sed 's/.*_authToken=//' | head -1)
    if [ -n "$EXTRACTED_TOKEN" ]; then
        export NPM_TOKEN="$EXTRACTED_TOKEN"
    fi
fi

# Log functions (using printf for portability)
log_info() {
    printf '%b[INFO]%b %s\n' "${BLUE}" "${NC}" "$1"
}

log_success() {
    printf '%b[SUCCESS] %s%b\n' "${GREEN}" "$1" "${NC}"
}

log_warning() {
    printf '%b[WARNING] %s%b\n' "${ORANGE}" "$1" "${NC}"
}

log_error() {
    printf '%b[ERROR] %s%b\n' "${RED}" "$1" "${NC}"
}

log_section() {
    printf '\n%b========================================%b\n' "${BLUE}" "${NC}"
    printf '%b%s%b\n' "${BLUE}" "$1" "${NC}"
    printf '%b========================================%b\n\n' "${BLUE}" "${NC}"
}

# Show help message
show_help() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS]

Update, validate, version bump, and push all projects defined in PROJECTS array.

This script should be sourced by a project-specific script that defines:
  PROJECTS - Array of "path:wait_after_seconds" entries

LOGIC:
    1. Detect package manager (bun, pnpm, yarn, npm) based on lockfile
    2. Always update @sudobility dependencies to latest
    3. Clean untracked build artifacts, then validate from source
    4. Check if there are any changed files (including package.json)
    5. If changes exist (or --force): bump version, commit, push
       React Native apps (react-native dependency + ios/ or android/)
       are committed and pushed without a version bump, even with --force
       A brand-new npm library (package not yet on the registry) is first
       published by CI on push -- GITHUB_TOKEN creates the package on GitHub
       Packages non-interactively, so no local npm login/bootstrap is needed.
    6. If no changes: skip to next package

COMBINED REPOS:
    A project path may be a repo with no package.json / pyproject.toml at its
    root that holds projects in sub-folders: api, indexer, web, site, rn,
    extension, bot, cli. Steps 1-4 and the version bump run in each sub-folder
    in that order; the version is bumped only in the sub-folders that changed.
    If every sub-folder passes, the repo gets one commit and one push. A change
    outside the sub-folders (app_store/, scripts/, .github/) is committed too,
    without a version bump. If any sub-folder fails, nothing is committed.

SUPPORTED PACKAGE MANAGERS:
    - bun   (detected via bun.lock or bun.lockb)
    - pnpm  (detected via pnpm-lock.yaml)
    - yarn  (detected via yarn.lock)
    - npm   (detected via package-lock.json, or as default)

OPTIONS:
    --force, -f              Force version bump on all projects even without changes
    --subpackages, -s        Also process sub-packages in /packages directories
    --projects-file          Read projects from a file (one per line, format: path:delay)
    --starting-project       Skip projects until reaching the specified project name
    --only <sub>             In combined repos, process only this sub-project folder
                             (api, indexer, web, site, rn, extension, bot, cli).
                             Ordinary projects are not affected.
    --continue-on-error, -c  Log failures and continue to the next project.
                             Collects all failures and prints a summary at the end.
    --codex                  Use Codex CLI to generate commit messages
    --no-ai                  Disable AI-generated commit messages (use heuristic only)
    --help, -h               Show this help message

EXAMPLES:
    # In your push_all.sh:
    PROJECTS=("../types:0" "../lib:0" "../app:0")
    source /path/to/push_projects.sh

    # Or with a projects file:
    ./push_projects.sh --projects-file ./projects.txt

    # Skip projects until reaching a specific one:
    ./push_projects.sh --projects-file ./projects.txt --starting-project lib
    # If projects are [types, lib, app], this skips types and starts from lib

    # Continue processing even if some projects fail:
    ./push_projects.sh --projects-file ./projects.txt --continue-on-error

EOF
    exit 0
}

# Get all @sudobility packages from package.json (dependencies and devDependencies)
get_sudobility_packages() {
    local pkg_json="$1"
    if [ ! -f "$pkg_json" ]; then
        echo ""
        return
    fi

    bun -e "
        const pkg = require('$(js_path "$pkg_json")');
        const deps = { ...pkg.dependencies, ...pkg.devDependencies };
        const sudobility = Object.keys(deps).filter(k => k.startsWith('@sudobility/'));
        console.log(sudobility.join(' '));
    " 2>/dev/null || echo ""
}

# Get all @sudobility packages from peerDependencies
get_sudobility_peer_packages() {
    local pkg_json="$1"
    if [ ! -f "$pkg_json" ]; then
        echo ""
        return
    fi

    bun -e "
        const pkg = require('$(js_path "$pkg_json")');
        const peers = pkg.peerDependencies || {};
        const sudobility = Object.keys(peers).filter(k => k.startsWith('@sudobility/'));
        console.log(sudobility.join(' '));
    " 2>/dev/null || echo ""
}

# The range to write for an @sudobility package's latest version: ">=" on
# 0.0.x, where a caret matches that one version only (^0.0.400 is 0.0.400 and
# nothing newer), else "^".
sudobility_range() {
    case "$1" in
        0.0.*) echo ">=$1" ;;
        *)     echo "^$1" ;;
    esac
}

# Set a dependency's range in package.json wherever it is listed
# (dependencies or devDependencies). Prints "updated" when it changed one.
set_dependency_range() {
    local pkg_json="$1"
    local package_name="$2"
    local range="$3"

    bun -e "
        const fs = require('fs');
        const file = '$(js_path "$pkg_json")';
        const pkg = JSON.parse(fs.readFileSync(file, 'utf8'));
        let changed = false;
        for (const section of ['dependencies', 'devDependencies']) {
            const deps = pkg[section];
            if (deps && deps['$package_name'] && deps['$package_name'] !== '$range') {
                deps['$package_name'] = '$range';
                changed = true;
            }
        }
        if (changed) {
            fs.writeFileSync(file, JSON.stringify(pkg, null, 2) + '\n');
            console.log('updated');
        }
    " 2>/dev/null
}

# Update peerDependencies in package.json directly
update_peer_dependency() {
    local pkg_json="$1"
    local package_name="$2"
    local new_version="$3"

    bun -e "
        const fs = require('fs');
        const pkg = require('$(js_path "$pkg_json")');
        if (pkg.peerDependencies && pkg.peerDependencies['$package_name']) {
            pkg.peerDependencies['$package_name'] = '$new_version';
            fs.writeFileSync('$(js_path "$pkg_json")', JSON.stringify(pkg, null, 2) + '\n');
            console.log('updated');
        }
    " 2>/dev/null
}

# Get latest version of a package from npm (bypass cache)
get_latest_version() {
    local package_name="$1"
    bun info "${package_name}@latest" version 2>/dev/null || echo ""
}

# Fetch latest npm versions for multiple packages in parallel
fetch_latest_versions_parallel() {
    local packages=("$@")
    local pids=()
    local tmpdir
    tmpdir=$(mktemp -d)

    for package in "${packages[@]}"; do
        local safe_name="${package//\//_}"
        ( bun info "${package}@latest" version 2>/dev/null > "$tmpdir/$safe_name" ) &
        pids+=($!)
    done

    for pid in "${pids[@]}"; do
        wait "$pid" 2>/dev/null
    done

    for package in "${packages[@]}"; do
        local safe_name="${package//\//_}"
        local version
        version=$(cat "$tmpdir/$safe_name" 2>/dev/null)
        echo "$package=$version"
    done

    rm -rf "$tmpdir"
}

# ---------------------------------------------------------------------------
# Waiting for a publish to actually land
#
# Publishing happens in CI on push, not in this script, so a project that has
# just been pushed is not yet installable. Every downstream project then
# resolves its dependencies from npm, and if the publish has not landed, npm
# answers with the *previous* version and this script cheerfully reports
# "already at latest version".
#
# That failure is silent whenever the downstream project does not reference a
# newly added export: everything typechecks, tests pass, and a release ships
# built against the library it was supposed to replace. (When it *does*
# reference one, it fails typecheck instead, which is the lucky case.)
#
# This used to be a fixed `sleep`, which cannot be right: too short and it
# ships staleness, too long and every run pays for the worst case. 60s lost the
# race, and so did 150s. So the wait is now a poll — ask npm for the exact
# version we just pushed until it answers, which returns in seconds when CI is
# quick and holds on when it is slow.
# ---------------------------------------------------------------------------

# How long a poll may run before giving up, in seconds. A ceiling, not a
# duration: a fast publish returns almost immediately.
NPM_PUBLISH_POLL_MAX="${NPM_PUBLISH_POLL_MAX:-600}"
NPM_PUBLISH_POLL_INTERVAL="${NPM_PUBLISH_POLL_INTERVAL:-5}"

# "name@version" for what a project just published, or empty if it publishes
# nothing to npm — a private package (music_api), a python project, or
# anything without a package.json. Those keep the old fixed sleep, since there
# is no registry answer to wait for.
published_package_id() {
    local project_dir="$1"
    local pkg_json="$project_dir/package.json"

    [ -f "$pkg_json" ] || return 0

    bun -e "
        try {
            const pkg = require('$(js_path "$pkg_json")');
            if (pkg.private) process.exit(0);
            if (!pkg.name || !pkg.version) process.exit(0);
            console.log(pkg.name + '@' + pkg.version);
        } catch (e) {
            process.exit(0);
        }
    " 2>/dev/null
}

# Blocks until npm serves exactly "$1" (a "name@version"), or the cap expires.
# Returns 0 when the version is live, 1 on timeout.
wait_for_npm_publish() {
    local package_id="$1"
    local max_wait="$2"
    local project_dir="$3"

    # Scoped names start with '@', so strip from the *last* '@' only:
    # "@sudobility/music_lib@1.7.49" -> name "@sudobility/music_lib", ver "1.7.49"
    local name="${package_id%@*}"
    local version="${package_id##*@}"

    local waited=0

    while [ "$waited" -lt "$max_wait" ]; do
        # Read the publishing project's .npmrc. A downstream project's registry
        # mapping may point at npmjs while this package ships to GitHub Packages.
        if [ "$(cd "$project_dir" && bun info "${name}@${version}" version 2>/dev/null)" = "$version" ]; then
            [ "$waited" -gt 0 ] && log_info "registry served $package_id after ${waited}s"
            return 0
        fi

        # The package itself may not exist yet on its first release. Keep
        # polling the exact version until it appears or the cap expires.
        sleep "$NPM_PUBLISH_POLL_INTERVAL"
        waited=$((waited + NPM_PUBLISH_POLL_INTERVAL))
    done

    return 1
}

# Poll a batch concurrently. Waiting serially makes three packages each take
# up to the full cap, even though they were all pushed before the next project
# needs them. One batch now costs at most one polling cap.
wait_for_pending_npm_publishes() {
    local max_wait="$1"
    shift
    local package_id
    local -a pids=()
    local all_ok=true

    for package_id in "$@"; do
        local project_dir="${package_id%%|*}"
        package_id="${package_id#*|}"
        log_info "Waiting for the registry to serve $package_id (cap ${max_wait}s)..."
        wait_for_npm_publish "$package_id" "$max_wait" "$project_dir" &
        pids+=("$!")
    done

    local pid
    for pid in "${pids[@]}"; do
        if wait "$pid"; then
            log_success "registry is serving the associated package"
        else
            all_ok=false
            log_error "registry did not serve one of the pending packages within ${max_wait}s"
            log_error "Downstream projects may resolve the PREVIOUS version — check CI for the publish job"
        fi
    done

    [ "$all_ok" = true ]
}

# npm serving a version is necessary but not sufficient: bun caches the
# packument, so `bun add pkg@^new` can still fail to resolve a version that
# `npm view` and curl both show. Dropping the cache is what makes the freshly
# published version resolvable to the next project in the list.
invalidate_packument_cache() {
    case "$PKG_MANAGER" in
        bun) bun pm cache rm >/dev/null 2>&1 || true ;;
        pnpm) pnpm store prune >/dev/null 2>&1 || true ;;
        npm|yarn) npm cache clean --force >/dev/null 2>&1 || true ;;
    esac
}

# True when version $1 is lower than version $2 (both plain x.y.z).
version_lt() {
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]
}

# The registry's "latest" for $1 must never be lower than the version a
# project already depends on ($2): that is bun answering from a stale
# packument, and writing it would DOWNGRADE the range (music_drawing went
# from printing ^0.2.0 to ^0.1.2 this way and stopped compiling). Drop the
# cache and ask once more; prints the version to use, or fails.
latest_not_below() {
    local pkg_name="$1" current="$2" latest="$3"
    if [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && version_lt "$latest" "$current"; then
        invalidate_packument_cache >/dev/null 2>&1
        latest=$(get_latest_version "$pkg_name")
        if [ -z "$latest" ] || version_lt "$latest" "$current"; then
            return 1
        fi
    fi
    echo "$latest"
}

# Update @sudobility dependencies to latest versions
# The update above moves only the packages this project lists. An
# @sudobility package that arrives as another package's peer (components
# through ui, building_blocks through ui, ...) stays at the version the
# lockfile recorded, even when the new direct packages need a newer one, and
# the project then compiles against two generations of the same library.
# Ask bun to move those to the newest version their ranges allow.
refresh_transitive_sudobility_deps() {
    local pkg_json="$1"
    [ "$PKG_MANAGER" = "bun" ] || return 0
    [ -f bun.lock ] || return 0

    local names
    names=$(PKG_JSON="$pkg_json" node -e '
        const fs = require("fs");
        const pkg = JSON.parse(fs.readFileSync(process.env.PKG_JSON, "utf8"));
        const direct = new Set([
            ...Object.keys(pkg.dependencies || {}),
            ...Object.keys(pkg.devDependencies || {}),
            ...Object.keys(pkg.optionalDependencies || {}),
        ]);
        const lock = fs.readFileSync("bun.lock", "utf8");
        const found = new Set();
        for (const m of lock.matchAll(/^\s*"(@sudobility\/[^"\/]+)": \["@sudobility\//gm)) {
            if (!direct.has(m[1])) found.add(m[1]);
        }
        process.stdout.write([...found].join(" "));
    ' 2>/dev/null) || return 0
    [ -n "$names" ] || return 0

    log_info "Refreshing transitive @sudobility packages: $names"
    # shellcheck disable=SC2086
    if ! run_with_timeout 180 bun update $names >/dev/null 2>&1; then
        log_warning "Could not refresh transitive @sudobility packages; continuing with the lockfile as it is"
    fi
    return 0
}

update_sudobility_deps() {
    local project_dir="$1"
    local pkg_json="$project_dir/package.json"

    if [ ! -f "$pkg_json" ]; then
        log_warning "No package.json found in $project_dir"
        return 0
    fi

    local has_updates=false

    # Clean up overrides/resolutions containing file: references
    # These are sometimes added during local development and should not be committed
    local cleaned_file_refs
    cleaned_file_refs=$(bun -e "
        const fs = require('fs');
        const pkg = require('$(js_path "$pkg_json")');
        let changed = false;
        for (const field of ['overrides', 'resolutions']) {
            if (!pkg[field]) continue;
            for (const [k, v] of Object.entries(pkg[field])) {
                if (typeof v === 'string' && (v.startsWith('file:') || v.startsWith('link:'))) {
                    delete pkg[field][k];
                    changed = true;
                }
            }
            if (Object.keys(pkg[field]).length === 0) {
                delete pkg[field];
            }
        }
        if (changed) {
            fs.writeFileSync('$(js_path "$pkg_json")', JSON.stringify(pkg, null, 2) + '\n');
            console.log('cleaned');
        }
    " 2>/dev/null)
    if [ "$cleaned_file_refs" = "cleaned" ]; then
        log_warning "Removed file:/link: references from overrides/resolutions in package.json"
        has_updates=true
    fi

    # Read all @sudobility package names and current versions in one node call
    local deps_info
    deps_info=$(bun -e "
        const pkg = require('$(js_path "$pkg_json")');
        const deps = { ...pkg.dependencies, ...pkg.devDependencies };
        const peers = pkg.peerDependencies || {};
        const lines = [];
        for (const [k, v] of Object.entries(deps)) {
            if (k.startsWith('@sudobility/')) lines.push('dep ' + k + ' ' + v);
        }
        for (const [k, v] of Object.entries(peers)) {
            if (k.startsWith('@sudobility/')) lines.push('peer ' + k + ' ' + v);
        }
        console.log(lines.join('\n'));
    " 2>/dev/null)

    if [ -z "$deps_info" ]; then
        log_info "No @sudobility dependencies found"
        return 0
    fi

    # Collect all unique package names for parallel version fetch
    local all_package_names=()
    while IFS=' ' read -r _type pkg_name _ver; do
        [ -z "$pkg_name" ] && continue
        all_package_names+=("$pkg_name")
    done <<< "$deps_info"

    if [ ${#all_package_names[@]} -eq 0 ]; then
        log_info "No @sudobility dependencies found"
        return 0
    fi

    # Deduplicate (deps and peers may overlap)
    local unique_packages
    unique_packages=($(printf '%s\n' "${all_package_names[@]}" | sort -u))

    log_info "Fetching latest versions for ${#unique_packages[@]} @sudobility packages in parallel..."

    # Fetch all latest versions in parallel (stored as "pkg=ver" lines, no associative array)
    local latest_versions_data
    latest_versions_data=$(fetch_latest_versions_parallel "${unique_packages[@]}")

    # Helper: look up a version from the parallel-fetch results
    _lookup_latest() {
        local pkg="$1"
        echo "$latest_versions_data" | grep "^${pkg}=" | head -1 | cut -d'=' -f2-
    }

    # === Update dependencies and devDependencies ===
    local dep_packages=()
    while IFS=' ' read -r type pkg_name current_version; do
        [ "$type" = "dep" ] || continue
        [ -z "$pkg_name" ] && continue
        dep_packages+=("$pkg_name")
    done <<< "$deps_info"

    if [ ${#dep_packages[@]} -gt 0 ]; then
        log_info "Found @sudobility packages in deps: ${dep_packages[*]}"

        local packages_to_update=()

        while IFS=' ' read -r type pkg_name current_version; do
            [ "$type" = "dep" ] || continue
            [ -z "$pkg_name" ] && continue

            local latest_version
            latest_version=$(_lookup_latest "$pkg_name")

            if [ -z "$latest_version" ]; then
                log_error "Failed to fetch latest version for $pkg_name from the registry"
                return 2
            fi

            local current_clean="${current_version#[\^~]}"
            current_clean="${current_clean#>=}"

            if ! latest_version=$(latest_not_below "$pkg_name" "$current_clean" "$latest_version"); then
                log_error "Registry reports a latest for $pkg_name below the current $current_version -- refusing to downgrade"
                return 2
            fi

            # As for peers: ">=" on 0.0.x (a caret there pins one version),
            # "^" from 0.1.0 up.
            local wanted_range
            wanted_range=$(sudobility_range "$latest_version")

            if [ "$current_version" != "$wanted_range" ]; then
                if [ "$current_clean" != "$latest_version" ]; then
                    log_info "Will update $pkg_name: $current_version -> $wanted_range"
                else
                    log_info "Will rewrite $pkg_name range: $current_version -> $wanted_range"
                fi
                packages_to_update+=("$pkg_name@$wanted_range")
                has_updates=true
            else
                log_info "$pkg_name is already at latest version ($latest_version)"
            fi
        done <<< "$deps_info"

        if [ ${#packages_to_update[@]} -gt 0 ]; then
            log_info "Installing all updates together using $PKG_MANAGER..."
            run_with_timeout 120 pm_install "${packages_to_update[@]}" 2>&1
            local install_exit_code=$?
            if [ $install_exit_code -eq 143 ]; then
                log_error "Install timed out after 120 seconds"
                return 1
            elif [ $install_exit_code -ne 0 ]; then
                log_error "Failed to update dependencies (exit code: $install_exit_code)"
                return 1
            fi
            # npm (and maybe pnpm/yarn) save "^<resolved>" whatever range they
            # were given; bun keeps it. Put each range back as asked, then let
            # the package manager resync its lockfile.
            local spec fixed=false
            for spec in "${packages_to_update[@]}"; do
                if [ "$(set_dependency_range "$pkg_json" "${spec%@*}" "${spec##*@}")" = "updated" ]; then
                    fixed=true
                fi
            done
            if [ "$fixed" = true ]; then
                log_info "Restored the requested ranges in package.json; resyncing the lockfile..."
                if ! run_with_timeout 120 pm_install 2>&1; then
                    log_error "Failed to resync the lockfile after restoring ranges"
                    return 1
                fi
            fi
            log_success "Updated @sudobility dependencies"
            refresh_transitive_sudobility_deps "$pkg_json"
        fi
    else
        log_info "No @sudobility dependencies found"
    fi

    # === Update peerDependencies (directly in package.json) ===
    local peer_list
    peer_list=$(echo "$deps_info" | grep '^peer ' | awk '{print $2}' | tr '\n' ' ')

    if [ -n "$peer_list" ]; then
        log_info "Found @sudobility packages in peerDeps: $peer_list"

        while IFS=' ' read -r type pkg_name current_version; do
            [ "$type" = "peer" ] || continue
            [ -z "$pkg_name" ] && continue

            local latest_version
            latest_version=$(_lookup_latest "$pkg_name")

            if [ -z "$latest_version" ]; then
                log_error "Failed to fetch latest version for $pkg_name (peer) from the registry"
                return 2
            fi

            local current_clean="${current_version#[\^~]}"
            current_clean="${current_clean#>=}"

            if ! latest_version=$(latest_not_below "$pkg_name" "$current_clean" "$latest_version"); then
                log_error "Registry reports a latest for $pkg_name below the current $current_version -- refusing to downgrade"
                return 2
            fi

            # A caret on 0.0.x matches that one version only (^0.0.400 is
            # 0.0.400 and nothing newer), so a 0.0.x peer gets ">=": a newer
            # patch of the peer still satisfies it. From 0.1.0 up, "^".
            local wanted_range
            wanted_range=$(sudobility_range "$latest_version")

            if [ "$current_version" != "$wanted_range" ]; then
                if [ "$current_clean" != "$latest_version" ]; then
                    log_info "Will update peerDep $pkg_name: $current_version -> $wanted_range"
                else
                    log_info "Will rewrite peerDep $pkg_name range: $current_version -> $wanted_range"
                fi
                update_peer_dependency "$pkg_json" "$pkg_name" "$wanted_range"
                has_updates=true
                log_success "Updated peerDep $pkg_name to $wanted_range"
            else
                log_info "peerDep $pkg_name is already at latest version ($latest_version)"
            fi
        done <<< "$deps_info"
    fi

    # NOTE: no lockfile regeneration here on purpose. The `bun add` above
    # already updates package.json AND bun.lock for the @sudobility packages it
    # bumps (and re-resolves their subtrees), so plain installs stay stable and
    # third-party pins never drift. There used to be a `rm -f bun.lock && bun
    # install` regen to flush transitive @sudobility pins to versions that
    # GitHub Packages had pruned (last-3 retention) -- but that re-resolved the
    # whole tree and churned unrelated third-party deps on every run. The prune
    # step was removed from unified-cicd.yml (all versions are kept, like
    # npmjs), so no stale transitive pin can 404 and the regen is unnecessary.

    if [ "$has_updates" != true ]; then
        log_info "No updates needed"
    fi
    return 0
}

# Cached package.json script flags (set by read_package_scripts)
_PKG_HAS_BUILD="no"
_PKG_HAS_CLEAN="no"
_PKG_HAS_TEST="no"
_PKG_HAS_UNIT_TEST="no"
_PKG_HAS_TEST_RUN="no"
_PKG_HAS_LINT="no"
_PKG_HAS_TYPECHECK="no"

# Read all script flags from package.json in a single node call (replaces 5 separate invocations)
read_package_scripts() {
    local pkg_json="$1"
    if [ ! -f "$pkg_json" ]; then
        _PKG_HAS_BUILD="no"; _PKG_HAS_CLEAN="no"; _PKG_HAS_TEST="no"; _PKG_HAS_UNIT_TEST="no"
        _PKG_HAS_TEST_RUN="no"; _PKG_HAS_LINT="no"; _PKG_HAS_TYPECHECK="no"
        return
    fi
    local result
    result=$(bun -e "
        const s = require('$(js_path "$pkg_json")').scripts || {};
        const f = [
            s.build ? 'yes' : 'no',
            s.clean ? 'yes' : 'no',
            s['test:unit'] ? 'yes' : 'no',
            s['test:unit'] ? 'yes' : 'no',
            s['test:run'] ? 'yes' : 'no',
            s.lint ? 'yes' : 'no',
            s.typecheck ? 'yes' : 'no'
        ];
        console.log(f.join(' '));
    " 2>/dev/null) || result="no no no no no no no"
    read -r _PKG_HAS_BUILD _PKG_HAS_CLEAN _PKG_HAS_TEST _PKG_HAS_UNIT_TEST _PKG_HAS_TEST_RUN _PKG_HAS_LINT _PKG_HAS_TYPECHECK <<< "$result"
}

# Validate source against a clean checkout rather than whatever build artifacts
# happen to be left in the developer's workspace. A package self-import such as
# `@sudobility/music_player/core` can resolve through its local dist/ directory
# after a build, while failing in CI because CI typechecks before building.
# Cleaning only when dist/ is untracked keeps this safe for projects that
# intentionally commit generated artifacts.
clean_generated_artifacts_for_validation() {
    local project_dir="$1"

    [ "$_PKG_HAS_CLEAN" = "yes" ] || return 0
    if git -C "$project_dir" ls-files --error-unmatch dist >/dev/null 2>&1 || \
       git -C "$project_dir" ls-files -- 'dist/**' | grep -q .; then
        log_warning "Skipping clean: dist/ contains tracked files"
        return 0
    fi

    log_info "Cleaning generated artifacts before validation..."
    run_check "Clean" pm_run_in_project "$project_dir" clean || return 1
}

# How many lines of a failed check's output to replay.
CHECK_FAIL_LINES="${CHECK_FAIL_LINES:-80}"

# Run one validation command with its output captured.  On success the output is
# dropped so the log stays readable; on failure it is replayed.
#
# Every check used to run under `>/dev/null 2>&1`, so a failure printed nothing
# but "Tests failed" and the only way to learn why was to re-run the command by
# hand.  That friction is why red builds reached GitHub Actions instead of being
# fixed here -- and CI minutes on a private repo are billed, a local run is not.
run_check() {
    local label="$1"
    shift

    local out status
    out=$(mktemp)
    status=0

    "$@" >"$out" 2>&1 || status=$?

    if [ "$status" -eq 0 ]; then
        rm -f "$out"
        log_success "$label passed"
        return 0
    fi

    log_error "$label failed (exit $status)"
    echo "--- last ${CHECK_FAIL_LINES} lines of $label output ---" >&2
    tail -n "$CHECK_FAIL_LINES" "$out" >&2
    echo "--- end of $label output ---" >&2
    rm -f "$out"
    return "$status"
}

# pm_run with CI=true set, so vitest/jest run once instead of entering watch mode.
# Needs to be a function because run_check invokes "$@" directly and an
# environment prefix cannot be passed through positional arguments.
pm_run_ci() {
    CI=true pm_run "$@"
}

# Run a package script from the package's own directory. This is intentionally
# a function rather than `bash -c`: pm_run contains the package-manager choice
# detected for the current project and is not exported to child shells.
pm_run_in_project() {
    local project_dir="$1"
    shift
    (cd "$project_dir" && pm_run "$@")
}

# Run validation checks
validate_python_project() {
    local project_dir="$1"
    local python_tools="$project_dir/.venv/bin"
    local ruff_cmd="ruff"
    local mypy_cmd="mypy"
    local pytest_cmd="pytest"
    [ -x "$python_tools/ruff" ] && ruff_cmd="$python_tools/ruff"
    [ -x "$python_tools/mypy" ] && mypy_cmd="$python_tools/mypy"
    [ -x "$python_tools/pytest" ] && pytest_cmd="$python_tools/pytest"

    # Which directories actually hold Python. `src` was hardcoded, so a project
    # laying its package out as `app/` (FastAPI's convention) failed with
    # "E902 No such file or directory --> src" before a single rule ran — a
    # lint failure that was really a missing path.
    local py_paths=""
    local py_src=""
    for d in src app; do
        [ -d "$project_dir/$d" ] && py_paths="$py_paths $d" && py_src="$py_src $d"
    done
    [ -d "$project_dir/tests" ] && py_paths="$py_paths tests"
    py_paths="${py_paths# }"
    py_src="${py_src# }"

    # Lint
    #
    # ruff ran under `2>/dev/null`, which discarded exactly the diagnostics
    # needed to fix the failure it was reporting.
    if [ -f "$project_dir/pyproject.toml" ] && grep -q "ruff" "$project_dir/pyproject.toml" 2>/dev/null && [ -n "$py_paths" ]; then
        log_info "Running ruff check..."
        if ! command -v "$ruff_cmd" >/dev/null 2>&1 && [ ! -x "$ruff_cmd" ]; then
            log_error "Ruff is configured but not installed (checked $ruff_cmd and PATH)"
            return 1
        fi
        run_check "Ruff lint" bash -c "cd '$project_dir' && '$ruff_cmd' check $py_paths" || return 1
        log_info "Running ruff format check..."
        run_check "Ruff format" bash -c "cd '$project_dir' && '$ruff_cmd' format --check $py_paths" || return 1
    fi

    # Typecheck
    if command -v "$mypy_cmd" &> /dev/null || [ -x "$mypy_cmd" ]; then
        log_info "Running mypy..."
        run_check "Mypy" bash -c "cd '$project_dir' && '$mypy_cmd' $py_src" || return 1
    fi

    # Tests
    if command -v "$pytest_cmd" &> /dev/null || [ -x "$pytest_cmd" ]; then
        log_info "Running pytest..."
        run_check "Tests" bash -c "cd '$project_dir' && '$pytest_cmd' -m 'not integration' -q" || return 1
    fi

    return 0
}

# ---------------------------------------------------------------------------
# Local sibling file links -> package manager (deployment invariant)
#
# A tsconfig `paths` entry whose target starts with "../" points outside the
# project, at a co-developed sibling checkout, e.g.
#     "@sudobility/writing_formats": ["../writing_formats/src/index.ts"]
#     "yjs":                         ["../writing_core/node_modules/yjs"]
# That is only a *temporary* local-development convenience: it makes tsc (and
# any bundler that reads tsconfig paths) resolve the package from a sibling
# source tree instead of the version installed from the registry. Deployment
# must ALWAYS resolve those from the package manager -- the exact version
# push_projects just installed -- so before change detection we strip every
# "../" target permanently. There is no restore: package-manager resolution is
# the committed, deployed state, and the strip flows into the normal version
# bump + commit + push. A developer re-adds "../" links by hand while working;
# the next push normalizes them away again.
#
# tsconfig.local.json is exempt: it exists to point at sibling working trees
# for local checks, and no build or deploy reads it.
#
# Only targets that escape the project are touched. In-project aliases
# ("./src/*", "src/*", absolute in-project paths, "@/*" -> ["src/*"], ...) are
# kept verbatim. If stripping the "../" targets empties an entry, the whole key
# is dropped so the import falls through to normal node_modules resolution.
#
# Only files that actually contained a "../" target are rewritten. A rewrite
# reserializes the file as JSON (any comments are dropped); the format step that
# runs afterwards re-applies the project's style.
normalize_sibling_links_to_package_manager() {
    local project_dir="$1"

    # Node/TS only: Python projects have no tsconfig.
    [ "$PKG_MANAGER" = "python" ] && return 0

    local runner=""
    if command -v bun >/dev/null 2>&1; then
        runner="bun"
    elif command -v node >/dev/null 2>&1; then
        runner="node"
    else
        return 0  # No JS runtime (shouldn't happen for a Node project); skip quietly.
    fi

    local script
    script=$(mktemp "${TMPDIR:-/tmp}/tsconfig_norm.XXXXXX.mjs")
    cat > "$script" <<'NODE'
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

const file = process.argv[2];
const text = fs.readFileSync(file, 'utf8');
const dir = path.dirname(path.resolve(file));

// Minimal JSONC -> JSON (strip // and /* */ comments outside strings, and
// trailing commas). Fallback only; TypeScript's own parser is preferred.
function parseJsonc(src) {
  let out = '', inStr = false, quote = '', i = 0;
  while (i < src.length) {
    const c = src[i], n = src[i + 1];
    if (inStr) {
      out += c;
      if (c === '\\') { out += (n ?? ''); i += 2; continue; }
      if (c === quote) inStr = false;
      i++; continue;
    }
    if (c === '"' || c === "'") { inStr = true; quote = c; out += c; i++; continue; }
    if (c === '/' && n === '/') { i += 2; while (i < src.length && src[i] !== '\n') i++; continue; }
    if (c === '/' && n === '*') { i += 2; while (i < src.length && !(src[i] === '*' && src[i + 1] === '/')) i++; i += 2; continue; }
    out += c; i++;
  }
  return JSON.parse(out.replace(/,(\s*[}\]])/g, '$1'));
}

function parseConfig() {
  // Prefer the project's own TypeScript: it reads JSONC and does NOT resolve
  // `extends`, so we only ever edit this file's own `paths`.
  try {
    const require = createRequire(file);
    const ts = require(require.resolve('typescript', { paths: [dir] }));
    const r = ts.readConfigFile(file, (p) => fs.readFileSync(p, 'utf8'));
    if (!r.error && r.config) return r.config;
  } catch {}
  return parseJsonc(text);
}

let config;
try { config = parseConfig(); }
catch (e) { console.error(String((e && e.message) || e)); process.exit(3); }

const paths = config && config.compilerOptions && config.compilerOptions.paths;
if (!paths || typeof paths !== 'object') { process.stdout.write('UNCHANGED'); process.exit(0); }

let changed = false;
for (const key of Object.keys(paths)) {
  const targets = paths[key];
  if (!Array.isArray(targets)) continue;
  const kept = targets.filter((t) => !String(t).startsWith('../'));
  if (kept.length === targets.length) continue;
  changed = true;
  if (kept.length === 0) delete paths[key];
  else paths[key] = kept;
}

if (!changed) { process.stdout.write('UNCHANGED'); process.exit(0); }

fs.writeFileSync(file, JSON.stringify(config, null, 2) + '\n');
process.stdout.write('CHANGED');
NODE

    local tsconfig result status
    # Top-level tsconfig*.json only -- never recurse into node_modules.
    for tsconfig in "$project_dir"/tsconfig*.json; do
        [ -f "$tsconfig" ] || continue
        # tsconfig.local.json is for checks against sibling working trees
        # (e.g. ui's `typecheck:local`): "../" targets are its purpose, and no
        # build or deploy reads it.
        [ "$(basename "$tsconfig")" = "tsconfig.local.json" ] && continue
        status=0
        result=$("$runner" "$script" "$tsconfig" 2>/dev/null) || status=$?
        if [ "$status" -ne 0 ]; then
            log_warning "Could not normalize sibling links in $(basename "$tsconfig") (parse failed); leaving it unchanged"
            continue
        fi
        if [ "$result" = "CHANGED" ]; then
            log_info "Resolved sibling file links to the package manager in $(basename "$tsconfig")"
        fi
    done

    rm -f "$script"
    return 0
}

validate_project() {
    local project_dir="$1"

    # Keep validation self-contained. The normal pipeline already cd's into
    # the project, but direct callers and subpackage validation should not
    # depend on that ambient state when invoking package-manager scripts.
    cd "$project_dir" || {
        log_error "Failed to enter project for validation: $project_dir"
        return 1
    }

    # Handle Python projects
    if [ "$PKG_MANAGER" = "python" ]; then
        validate_python_project "$project_dir"
        return $?
    fi

    local pkg_json="$project_dir/package.json"

    if [ ! -f "$pkg_json" ]; then
        log_info "No package.json found, skipping validation"
        return 0
    fi

    # Read all script flags in one node call
    read_package_scripts "$pkg_json"

    # Make local validation match CI's clean-checkout ordering. This catches
    # package self-references and stale generated declarations before anything
    # is committed or pushed.
    clean_generated_artifacts_for_validation "$project_dir" || return 1

    # Typecheck
    #
    # These used to run as a bare command followed by `if [ $? -ne 0 ]`.  Under
    # `set -e` that is a trap: a non-zero exit aborts the whole script before the
    # test is ever evaluated, so the "return 1" path was unreachable in any
    # context where errexit was still armed.  run_check keeps the failure local.
    if [ "$_PKG_HAS_TYPECHECK" = "yes" ]; then
        log_info "Running typecheck..."
        run_check "Typecheck" pm_run typecheck || return 1
    else
        if [ -f "$project_dir/tsconfig.json" ]; then
            log_info "Running tsc --noEmit..."
            run_check "TypeScript check" pm_exec tsc --noEmit || return 1
        fi
    fi

    # Lint
    if [ "$_PKG_HAS_LINT" = "yes" ]; then
        log_info "Running lint..."
        run_check "Lint" pm_run lint || return 1
    fi

    # Tests
    #
    # Which script to run is decided from package.json rather than by trying
    # `test:run` and treating its failure as "not present".  That old fallback
    # could not tell a missing script from a genuinely failing one, so a real
    # test failure was silently retried as `test` and could report the wrong
    # result -- and it ran the suite twice when test:run was absent.
    if [ "$_PKG_HAS_UNIT_TEST" = "yes" ]; then
        log_info "Running unit tests (test:unit)..."
        run_check "Unit tests" pm_run test:unit || return 1
    fi

    # Build
    #
    # The failure path used to re-run the entire build just to show its output,
    # doubling the cost of the slowest check in the script.
    if [ "$_PKG_HAS_BUILD" = "yes" ]; then
        log_info "Running build..."
        run_check "Build" pm_run build || return 1
    fi

    return 0
}

# Run validation for sub-packages (tests only, no lint)
validate_subpackage() {
    local package_dir="$1"
    local package_name=$(basename "$package_dir")
    local pkg_json="$package_dir/package.json"

    if [ ! -f "$pkg_json" ]; then
        log_warning "No package.json found in $package_name"
        return 0
    fi

    log_info "  Validating sub-package: $package_name"

    read_package_scripts "$pkg_json"
    clean_generated_artifacts_for_validation "$package_dir" || return 1

    if [ "$_PKG_HAS_UNIT_TEST" = "yes" ]; then
        log_info "    Running unit tests (test:unit)..."
        run_check "Unit tests ($package_name)" pm_run test:unit || return 1
    else
        log_info "    No test script found, skipping tests"
    fi

    if [ "$_PKG_HAS_BUILD" = "yes" ]; then
        log_info "    Running build..."
        run_check "Build ($package_name)" pm_run build || return 1
    fi

    return 0
}

# Process all sub-packages in /packages directory
process_subpackages() {
    local project_dir="$1"
    local packages_dir="$project_dir/packages"

    if [ ! -d "$packages_dir" ]; then
        return 0
    fi

    log_info "Found /packages directory, processing sub-packages..."

    local subpackages=()
    for dir in "$packages_dir"/*/; do
        if [ -d "$dir" ] && [ -f "$dir/package.json" ]; then
            subpackages+=("$dir")
        fi
    done

    if [ ${#subpackages[@]} -eq 0 ]; then
        log_info "No sub-packages found in /packages"
        return 0
    fi

    log_info "Found ${#subpackages[@]} sub-packages"

    for subpackage_dir in "${subpackages[@]}"; do
        local subpackage_name=$(basename "$subpackage_dir")
        log_info "Processing sub-package: $subpackage_name"

        cd "$subpackage_dir" || {
            log_error "Failed to navigate to $subpackage_dir"
            return 1
        }

        log_info "  Updating @sudobility dependencies..."
        local subpkg_update_result=0
        update_sudobility_deps "$subpackage_dir" || subpkg_update_result=$?
        if [ "$subpkg_update_result" -ne 0 ]; then
            if [ "$subpkg_update_result" -eq 2 ]; then
                log_error "Failed to fetch @sudobility package from the registry for sub-package $subpackage_name, stopping"
            else
                log_error "Failed to update @sudobility dependencies for sub-package $subpackage_name, stopping"
            fi
            return 1
        fi

        if ! validate_subpackage "$subpackage_dir"; then
            log_error "Validation failed for sub-package: $subpackage_name"
            return 1
        fi

        log_success "Sub-package $subpackage_name processed"
    done

    cd "$project_dir" || return 1

    return 0
}

# A React Native app (as opposed to an RN library published to npm) has
# react-native as a direct dependency and a native ios/ or android/ project.
# Its version is the store release version, managed by hand, so it is never
# bumped here. RN libraries list react-native as a peer/dev dependency and
# still need the bump for CI to publish them.
is_react_native_app() {
    local project_dir="$1"
    local pkg_json="$project_dir/package.json"

    if [ ! -f "$pkg_json" ]; then
        return 1
    fi

    if [ ! -d "$project_dir/ios" ] && [ ! -d "$project_dir/android" ]; then
        return 1
    fi

    local has_rn_dep
    has_rn_dep=$(bun -e "const d=require('$(js_path "$pkg_json")').dependencies||{};console.log(d['react-native']?'yes':'no')" 2>/dev/null) || has_rn_dep="no"
    [ "$has_rn_dep" = "yes" ]
}

# Sync version to React Native native platform files (iOS, Android, macOS, Windows)
sync_rn_native_versions() {
    local project_dir="$1"
    local version="$2"

    # Detect if this is a React Native project
    if [ ! -d "$project_dir/ios" ] && [ ! -d "$project_dir/android" ]; then
        return 0
    fi

    log_info "Syncing version $version to native platforms..."

    # iOS: update MARKETING_VERSION in pbxproj
    local ios_pbxproj
    ios_pbxproj=$(find "$project_dir/ios" -name "project.pbxproj" -not -path "*/Pods/*" -maxdepth 3 2>/dev/null | head -1)
    if [ -n "$ios_pbxproj" ] && [ -f "$ios_pbxproj" ]; then
        sed_inplace "s/MARKETING_VERSION = [^;]*;/MARKETING_VERSION = $version;/g" "$ios_pbxproj"
        log_info "  Updated iOS MARKETING_VERSION"
    fi

    # Android: update versionName in build.gradle
    local android_gradle="$project_dir/android/app/build.gradle"
    if [ -f "$android_gradle" ]; then
        sed_inplace "s/versionName \"[^\"]*\"/versionName \"$version\"/" "$android_gradle"
        log_info "  Updated Android versionName"
    fi

    # macOS: update MARKETING_VERSION in pbxproj
    local macos_pbxproj
    macos_pbxproj=$(find "$project_dir/macos" -name "project.pbxproj" -not -path "*/Pods/*" -maxdepth 3 2>/dev/null | head -1)
    if [ -n "$macos_pbxproj" ] && [ -f "$macos_pbxproj" ]; then
        sed_inplace "s/MARKETING_VERSION = [^;]*;/MARKETING_VERSION = $version;/g" "$macos_pbxproj"
        log_info "  Updated macOS MARKETING_VERSION"
    fi

    # macOS: update CFBundleShortVersionString in Info.plist
    local macos_plist
    macos_plist=$(find "$project_dir/macos" -name "Info.plist" -path "*-macOS/*" -maxdepth 3 2>/dev/null | head -1)
    if [ -n "$macos_plist" ] && [ -f "$macos_plist" ]; then
        /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$macos_plist" 2>/dev/null && \
            log_info "  Updated macOS CFBundleShortVersionString"
    fi

    # Windows: update version in Package.appxmanifest (if exists)
    local windows_manifest
    windows_manifest=$(find "$project_dir/windows" -name "Package.appxmanifest" -maxdepth 3 2>/dev/null | head -1)
    if [ -n "$windows_manifest" ] && [ -f "$windows_manifest" ]; then
        # Match only the package's own `Version` attribute. An unanchored
        # `Version="..."` also matches the tail of `MinVersion="..."` on the
        # TargetDeviceFamily lines, which overwrote the minimum Windows version
        # with the app version on every release.
        sed_inplace "s/\([[:space:]]\)Version=\"[0-9]*\.[0-9]*\.[0-9]*\.[0-9]*\"/\1Version=\"$version.0\"/" "$windows_manifest"
        log_info "  Updated Windows Package.appxmanifest"
    fi
}

# Rewrite git+ssh pinned Python deps in a downstream pyproject.toml
# Usage: update_python_git_deps <pyproject-path> <dep-name> <new-version>
update_python_git_deps() {
    local pyproject="$1"
    local dep="$2"
    local new_version="$3"

    if [ ! -f "$pyproject" ]; then
        return 0
    fi

    if ! grep -q "${dep} @ git+ssh://" "$pyproject"; then
        return 0
    fi

    log_info "Updating ${dep} pin to v${new_version} in $pyproject"
    sed -i.bak -E "s|(${dep} @ git\+ssh://[^@]*@github\.com/[^@]*)@v[0-9]+\.[0-9]+\.[0-9]+|\1@v${new_version}|" "$pyproject"
    rm -f "$pyproject.bak"
    log_success "Pin updated to v${new_version}"
}

# Bump version in package.json
bump_version() {
    local project_dir="$1"

    # Handle Python projects
    if [ "$PKG_MANAGER" = "python" ]; then
        local pyproject="$project_dir/pyproject.toml"
        if [ ! -f "$pyproject" ]; then
            log_info "No pyproject.toml found, skipping version bump"
            return 0
        fi

        log_info "Bumping patch version (Python)..."
        # Plain grep/sed on the `version = "X.Y.Z"` line, not `python3 -c
        # "import tomllib; ..."`: tomllib is 3.11+ only, and a machine whose
        # default `python3` predates that (macOS's system one is 3.9.6) fails
        # this silently — `current_version` came back empty, the sed below
        # matched nothing, and `pyproject.toml` was never actually touched.
        # midi_transcriber_api shipped nine commits' worth of real fixes,
        # including its own port bug, that Docker Hub never received: CI's
        # publish step compares against the *pinned* release version, which
        # never moved past the one already published, so every push after
        # the first was silently treated as "nothing new to publish."
        local current_version=$(grep -m1 '^version = "' "$pyproject" | sed -E 's/^version = "([^"]+)".*/\1/')
        if [ -z "$current_version" ]; then
            log_error "Could not read a version from $pyproject"
            return 1
        fi
        local major minor patch
        IFS='.' read -r major minor patch <<< "$current_version"
        if [ -z "$major" ] || [ -z "$minor" ] || [ -z "$patch" ]; then
            log_error "Version '$current_version' in $pyproject is not major.minor.patch"
            return 1
        fi
        patch=$((patch + 1))
        local new_version="$major.$minor.$patch"
        # Update version in pyproject.toml
        sed -i.bak "s/^version = \"$current_version\"/version = \"$new_version\"/" "$pyproject" && rm -f "$pyproject.bak"
        log_success "Version bumped to $new_version"

        # Propagate this version into downstream git+ssh pins. push_all.sh walks
        # repos in dependency order, so consumers are processed after this one.
        if [ "$(basename "$project_dir")" = "tapayoka_pi_core" ]; then
            update_python_git_deps "$(dirname "$project_dir")/tapayoka_pi/pyproject.toml" \
                "tapayoka-pi-core" "$new_version"
        fi
        return 0
    fi

    local pkg_json="$project_dir/package.json"

    if [ ! -f "$pkg_json" ]; then
        log_info "No package.json found, skipping version bump"
        return 0
    fi

    log_info "Bumping patch version..."

    if pm_version_bump >/dev/null 2>&1; then
        # Assigned apart from `local`, whose own status would hide a failed
        # read — and an empty version would be written to every native file.
        local new_version
        new_version=$(bun -e "console.log(require('$(js_path "$pkg_json")').version)") || new_version=""
        if [ -z "$new_version" ]; then
            log_error "Version bumped, but it could not be read back from $pkg_json"
            return 1
        fi
        log_success "Version bumped to $new_version"
        sync_rn_native_versions "$project_dir" "$new_version"
        return 0
    else
        log_error "Failed to bump version"
        return 1
    fi
}

# Analyze changed files and generate meaningful commit message
analyze_changes() {
    local version="$1"
    local force_mode="$2"

    # Get all changed files (staged and unstaged)
    local all_changes=$(git diff --name-only HEAD 2>/dev/null; git diff --name-only --cached 2>/dev/null)
    all_changes=$(echo "$all_changes" | sort -u)

    # Filter out package.json and lock files to find "real" changes
    local code_changes=$(echo "$all_changes" | grep -v -E '^(package\.json|package-lock\.json|bun\.lock|bun\.lockb|yarn\.lock|pnpm-lock\.yaml|pyproject\.toml|uv\.lock)$' || true)

    # Categorize changes
    local src_changes=$(echo "$code_changes" | grep -E '^src/' || true)
    local test_changes=$(echo "$code_changes" | grep -E '(\.test\.|\.spec\.|__tests__|/test/)' || true)
    local config_changes=$(echo "$code_changes" | grep -E '^(\.eslint|\.prettier|tsconfig|vite\.config|vitest\.config|jest\.config|tailwind\.config|postcss\.config)' || true)
    local doc_changes=$(echo "$code_changes" | grep -E '\.(md|txt|rst)$' || true)
    local ci_changes=$(echo "$code_changes" | grep -E '^(\.github/|\.gitlab-ci|Dockerfile|docker-compose)' || true)

    # Count changes by category (grep -c always outputs a number, use fallback for empty)
    local src_count=$(echo "$src_changes" | grep -c . 2>/dev/null); src_count=${src_count:-0}
    local test_count=$(echo "$test_changes" | grep -c . 2>/dev/null); test_count=${test_count:-0}
    local config_count=$(echo "$config_changes" | grep -c . 2>/dev/null); config_count=${config_count:-0}
    local doc_count=$(echo "$doc_changes" | grep -c . 2>/dev/null); doc_count=${doc_count:-0}
    local ci_count=$(echo "$ci_changes" | grep -c . 2>/dev/null); ci_count=${ci_count:-0}
    local total_code_changes=$(echo "$code_changes" | grep -c . 2>/dev/null); total_code_changes=${total_code_changes:-0}

    # Build commit message
    local commit_type="chore"
    local commit_title=""
    local commit_body=""
    local bump_suffix=" and bump version to $version"
    if [ "$VERSION_BUMPED" = false ]; then
        bump_suffix=""
    fi

    if [ "$force_mode" = "true" ] && [ "$VERSION_BUMPED" = true ]; then
        commit_title="chore: force bump version to $version"
        commit_body="- Force version bump to re-trigger CI/CD publish"
    elif [ "$total_code_changes" -eq 0 ]; then
        # Only dependency/version updates
        commit_title="chore: update @sudobility dependencies$bump_suffix"
        commit_body="- Update @sudobility dependencies to latest versions from npm"
    else
        # Determine the primary type of change for the commit title
        if [ "$src_count" -gt 0 ]; then
            # Check if it's a fix, feature, or refactor based on file patterns
            local has_new_files=$(git diff --cached --name-status | grep -E '^A.*src/' || true)
            if [ -n "$has_new_files" ]; then
                commit_type="feat"
                commit_title="feat: add new functionality$bump_suffix"
            else
                commit_type="refactor"
                commit_title="refactor: update source code$bump_suffix"
            fi
        elif [ "$test_count" -gt 0 ] && [ "$src_count" -eq 0 ]; then
            commit_type="test"
            commit_title="test: update tests$bump_suffix"
        elif [ "$config_count" -gt 0 ]; then
            commit_title="chore: update configuration$bump_suffix"
        elif [ "$doc_count" -gt 0 ]; then
            commit_type="docs"
            commit_title="docs: update documentation$bump_suffix"
        elif [ "$ci_count" -gt 0 ]; then
            commit_type="ci"
            commit_title="ci: update CI/CD configuration$bump_suffix"
        else
            commit_title="chore: update files$bump_suffix"
        fi

        # Build detailed body with changed file summaries
        commit_body="- Update @sudobility dependencies to latest versions from npm"

        if [ "$src_count" -gt 0 ]; then
            # List specific source files changed (up to 5)
            local src_file_list=$(echo "$src_changes" | head -5 | sed 's/^/    - /')
            if [ "$src_count" -gt 5 ]; then
                src_file_list="$src_file_list
    - ... and $((src_count - 5)) more"
            fi
            commit_body="$commit_body
- Source code changes ($src_count files):
$src_file_list"
        fi

        if [ "$test_count" -gt 0 ]; then
            commit_body="$commit_body
- Test updates ($test_count files)"
        fi

        if [ "$config_count" -gt 0 ]; then
            local config_list=$(echo "$config_changes" | head -3 | tr '\n' ', ' | sed 's/,$//')
            commit_body="$commit_body
- Configuration changes: $config_list"
        fi

        if [ "$doc_count" -gt 0 ]; then
            commit_body="$commit_body
- Documentation updates ($doc_count files)"
        fi

        if [ "$ci_count" -gt 0 ]; then
            commit_body="$commit_body
- CI/CD updates ($ci_count files)"
        fi
    fi

    # Append common footer
    commit_body="$commit_body
- All validation checks passed (lint, typecheck, tests, build)"
    if [ "$VERSION_BUMPED" = true ]; then
        commit_body="$commit_body
- Version bumped to $version"
    fi
    commit_body="$commit_body

Generated with push_projects.sh"

    echo "$commit_title

$commit_body"
}

# Build the prompt shared by the AI commit-message providers.
build_ai_commit_prompt() {
    local version="$1"
    local project_name="$2"

    local diff_stat diff_content
    diff_stat=$(git diff --cached --stat 2>/dev/null)
    # Truncate diff to ~300 lines to keep the prompt small and fast
    diff_content=$(git diff --cached 2>/dev/null | head -300)

    if [ -z "$diff_stat" ]; then
        return 1
    fi

    local version_rule="- Include \"and bump version to $version\" at the end of the first line"
    if [ "$VERSION_BUMPED" = false ]; then
        version_rule="- The version was NOT bumped; do not mention a version or a version bump"
    fi

    cat <<EOF
Generate a git commit message for project "$project_name" version $version.

Rules:
- First line: conventional commit format (feat/fix/refactor/chore/docs/test/ci: description) under 72 chars
$version_rule
- Add a blank line then a brief body (2-5 bullet points) summarizing the changes
- End with a blank line and: Generated with push_projects.sh
- Be specific about WHAT changed, not generic
- Do NOT wrap in markdown code blocks
- Output ONLY the commit message text. You are not being asked to commit,
  push or run anything: write no remark to the reader, no explanation, no
  note about committing or about project rules, and no attribution trailer

Changed files:
$diff_stat

Diff:
$diff_content
EOF
}

# Generate commit message using Claude CLI.
generate_claude_commit_message() {
    local version="$1"
    local project_name="$2"

    if ! command -v claude &>/dev/null; then
        return 1
    fi

    local prompt
    prompt=$(build_ai_commit_prompt "$version" "$project_name") || return 1

    local ai_msg
    # Claude can wait indefinitely for authentication, network access, or a
    # provider response. A commit must never block the subsequent push, so
    # fall back to the deterministic message when it exceeds the limit.
    ai_msg=$(printf '%s\n' "$prompt" | run_with_timeout "$AI_COMMIT_TIMEOUT" claude -p --model haiku 2>/dev/null)
    local exit_code=$?

    if [ $exit_code -ne 0 ] || [ -z "$ai_msg" ]; then
        return 1
    fi

    # Strip markdown code fences if present
    ai_msg=$(echo "$ai_msg" | sed '/^```/d')
    ai_msg=$(trim_ai_commit_message "$ai_msg")

    echo "$ai_msg"
    return 0
}

# A generator sometimes adds a remark to the reader after the message ("I
# haven't committed anything…"). The message ends at its required last
# line, so whatever follows that line is dropped.
trim_ai_commit_message() {
    printf '%s\n' "$1" | awk '
        { print }
        /^Generated with push_projects\.sh[[:space:]]*$/ { exit }
    '
}

# Generate commit message using Codex CLI.
generate_codex_commit_message() {
    local version="$1"
    local project_name="$2"

    if ! command -v codex &>/dev/null; then
        return 1
    fi

    local prompt
    prompt=$(build_ai_commit_prompt "$version" "$project_name") || return 1

    local ai_msg
    ai_msg=$(printf '%s\n' "$prompt" | run_with_timeout "$AI_COMMIT_TIMEOUT" codex exec --sandbox read-only - 2>/dev/null)
    local exit_code=$?

    if [ $exit_code -ne 0 ] || [ -z "$ai_msg" ]; then
        return 1
    fi

    ai_msg=$(echo "$ai_msg" | sed '/^```/d')
    ai_msg=$(trim_ai_commit_message "$ai_msg")
    echo "$ai_msg"
    return 0
}

# Reclaim disk space by deleting build output before committing.
#
# Validation runs `build`, which leaves a dist/ (and friends) on disk for every
# project in the release. Across the whole family that is a lot of regenerable
# bytes we never need after the checks pass. Delete them before staging.
#
# Only paths git does NOT track are removed: a project that intentionally
# commits its dist/ keeps it, and no deletion is ever staged into the release
# commit. (Same guard as clean_generated_artifacts_for_validation.)
remove_build_artifacts() {
    local project_dir="$1"
    local candidates=(dist build out lib .next .nuxt .svelte-kit .turbo .vite coverage)
    local removed=()

    local target path
    for target in "${candidates[@]}"; do
        path="$project_dir/$target"
        [ -e "$path" ] || continue

        # Skip anything git tracks -- deleting it would stage a deletion into
        # the release commit and rewrite committed build output.
        if git -C "$project_dir" ls-files --error-unmatch "$target" >/dev/null 2>&1 || \
           git -C "$project_dir" ls-files -- "$target/**" 2>/dev/null | grep -q .; then
            log_info "Keeping tracked build path: $target"
            continue
        fi

        rm -rf "$path"
        removed+=("$target")
    done

    # tsc incremental build-info files are always disposable.
    find "$project_dir" -maxdepth 2 -name '*.tsbuildinfo' -not -path '*/node_modules/*' -delete 2>/dev/null || true

    if [ ${#removed[@]} -gt 0 ]; then
        log_success "Removed build artifacts to save disk space: ${removed[*]}"
    else
        log_info "No untracked build artifacts to remove"
    fi
}

# Delete node_modules the build created, but only if it did not exist before
# this run (NODE_MODULES_EXISTED, captured at the top of process_project).
# node_modules is the largest disposable directory; one the developer already
# had is left in place so their working copy is not disturbed.
remove_created_node_modules() {
    local project_dir="$1"
    local nm="$project_dir/node_modules"

    [ -d "$nm" ] || return 0

    if [ "$NODE_MODULES_EXISTED" = true ]; then
        log_info "Keeping node_modules (present before this run)"
        return 0
    fi

    log_info "Deleting node_modules created by this run to save disk space..."
    rm -rf "$nm"
    log_success "Removed node_modules (did not exist before the build)"
}

# Commit and push changes
commit_and_push() {
    local project_dir="$1"
    local project_name="$2"

    # Free disk by dropping regenerable build output before staging. Runs here
    # so it covers every path that reaches a commit/push. Tracked dist/ is kept.
    remove_build_artifacts "$project_dir"

    # Drop node_modules too, but only when this run created it (see the helper).
    remove_created_node_modules "$project_dir"

    local needs_commit=true
    if ! has_project_changes; then
        needs_commit=false
        if ! has_unpushed_commits; then
            log_info "No changes to commit and nothing unpushed"
            return 0
        fi
        log_info "No changes to commit, but commits are ahead of upstream -- pushing them"
    fi

    if [ "$needs_commit" = true ]; then
        log_info "Committing changes..."

        log_info "Staging changes..."
        # Scoped to the current directory: the repo root for a project, or one
        # sub-project folder when a combined repo runs with --only, so the
        # other sub-projects' unvalidated changes stay out of the commit.
        if ! run_with_timeout "$GIT_OPERATION_TIMEOUT" git add -A -- .; then
            log_error "Failed to stage changes (timed out or exited unsuccessfully)"
            return 1
        fi
        # Git's pathspec exclusions still error when an ignored node_modules
        # directory exists. Stage normally, then remove tracked install files
        # from the index before creating the commit.
        git restore --staged -- node_modules 2>/dev/null || true
        log_success "Changes staged"

        local version
        if [ -n "$COMMIT_VERSION_OVERRIDE" ]; then
            # Combined repo: no manifest at the root; the caller lists what moved.
            version="$COMMIT_VERSION_OVERRIDE"
        elif [ "$PKG_MANAGER" = "python" ]; then
            # No package.json; read the version from pyproject.toml with the same
            # grep/sed bump_version uses (tomllib is 3.11+ only). Without this the
            # commit message read below falls back to the literal "unknown".
            version=$(grep -m1 '^version = "' pyproject.toml 2>/dev/null | sed -E 's/^version = "([^"]+)".*/\1/')
            [ -n "$version" ] || version="unknown"
        else
            version=$(bun -e "console.log(require('./package.json').version)" 2>/dev/null || echo "unknown")
        fi
        log_info "Preparing commit for version $version..."

        local commit_msg

        # Try AI-generated commit message first, fall back to heuristic
        if [ "$AI_COMMIT" = true ]; then
            log_info "Generating commit message with $AI_COMMIT_PROVIDER..."
            if [ "$AI_COMMIT_PROVIDER" = "codex" ]; then
                commit_msg=$(generate_codex_commit_message "$version" "$project_name" 2>/dev/null) || true
            else
                commit_msg=$(generate_claude_commit_message "$version" "$project_name" 2>/dev/null) || true
            fi
        fi

        if [ -n "$commit_msg" ]; then
            local first_line="${commit_msg%%$'\n'*}"
            if [ "${#first_line}" -gt 72 ] || ! printf '%s\n' "$first_line" | grep -Eq '^(feat|fix|refactor|chore|docs|test|ci|perf|build|revert)(\([[:alnum:]_-]+\))?!?: .+'; then
                log_warning "AI commit message did not match the required conventional format; using heuristic"
                commit_msg=""
            fi
        fi

        if [ -z "$commit_msg" ]; then
            log_info "Using heuristic commit message"
            commit_msg=$(analyze_changes "$version" "$FORCE_MODE")
        fi

        log_info "Generated commit message (provider: $AI_COMMIT_PROVIDER):"
        printf '%s\n' "----- BEGIN COMMIT MESSAGE -----"
        printf '%s\n' "$commit_msg"
        printf '%s\n' "----- END COMMIT MESSAGE -----"
        # This is an unattended release commit. Skip repository hooks and
        # signing prompts; validation already ran immediately beforehand.
        log_info "Creating git commit (no hooks, no signing)..."
        local commit_started_at
        commit_started_at=$(date +%s)
        if run_with_timeout "$GIT_OPERATION_TIMEOUT" git commit --no-verify --no-gpg-sign -m "$commit_msg"; then
            local commit_duration
            commit_duration=$(( $(date +%s) - commit_started_at ))
            log_info "git commit completed in ${commit_duration}s"
            log_success "Changes committed"
        else
            log_error "Failed to commit changes (timed out or exited unsuccessfully)"
            return 1
        fi
    fi

    log_info "Pushing to remote..."
    local push_output
    push_output=$(run_with_timeout "$GIT_OPERATION_TIMEOUT" git push 2>&1)
    local push_exit_code=$?

    # If push fails due to no upstream, retry with --set-upstream
    if [ "$push_exit_code" -ne 0 ]; then
        local current_branch
        current_branch=$(git branch --show-current 2>/dev/null)
        if echo "$push_output" | grep -q "no upstream branch\|push.autoSetupRemote\|has no upstream"; then
            log_info "No upstream branch, pushing with --set-upstream origin $current_branch"
            push_output=$(run_with_timeout "$GIT_OPERATION_TIMEOUT" git push --set-upstream origin "$current_branch" 2>&1)
            push_exit_code=$?
        fi
    fi

    # Show output (filter out "Everything up-to-date" noise)
    echo "$push_output" | grep -v "Everything up-to-date" || true

    if [ "$push_exit_code" -ne 0 ]; then
        log_error "Failed to push changes (exit code: $push_exit_code)"
        return 1
    fi

    log_success "Changes pushed to remote"
    return 0
}

# Detect and remove @sudobility symlinks created by bun link / npm link
# These cause duplicate type resolution issues and must be replaced with
# real npm-installed packages before validation.
remove_sudobility_symlinks() {
    local project_dir="$1"
    local scope_dir="$project_dir/node_modules/@sudobility"

    if [ ! -d "$scope_dir" ]; then
        return 0
    fi

    local found_symlinks=()
    for entry in "$scope_dir"/*/; do
        [ -d "$entry" ] || continue
        if [ -L "${entry%/}" ]; then
            found_symlinks+=("$(basename "${entry%/}")")
        fi
    done

    if [ ${#found_symlinks[@]} -eq 0 ]; then
        return 0
    fi

    log_warning "Found ${#found_symlinks[@]} symlinked @sudobility package(s) (from bun/npm link):"
    for pkg in "${found_symlinks[@]}"; do
        local link_target
        link_target=$(readlink "$scope_dir/$pkg" 2>/dev/null || echo "unknown")
        log_warning "  @sudobility/$pkg -> $link_target"
        rm "$scope_dir/$pkg"
    done

    log_info "Reinstalling to fetch packages from the registry..."
    if ! run_with_timeout "$GIT_OPERATION_TIMEOUT" pm_install >/dev/null 2>&1; then
        log_error "Reinstall timed out or failed while replacing symlinks"
        return 1
    fi
    log_success "Replaced symlinks with registry packages"
}

# Process a single project
process_project() {
    local project_path="$1"
    local project_name=$(basename "$project_path")
    if [ "$DEFER_COMMIT" = true ]; then
        # A sub-project of a combined repo: name it "repo/sub" in the log.
        project_name="$(basename "$(dirname "$project_path")")/$project_name"
    fi

    log_section "Processing: $project_name"

    if [ ! -d "$project_path" ]; then
        log_error "Directory not found: $project_path"
        return 1
    fi

    cd "$project_path" || {
        log_error "Failed to navigate to $project_path"
        return 1
    }

    log_info "Working directory: $(pwd)"

    if ! git rev-parse --git-dir >/dev/null 2>&1; then
        log_warning "Not a git repository, skipping"
        return 0
    fi

    # A combined repo (projects in sub-folders, no manifest at the root) is
    # processed sub-folder by sub-folder, then committed and pushed once.
    if [ "$DEFER_COMMIT" = false ] && [ -n "$(detect_subprojects "$project_path")" ]; then
        process_combined_project "$project_path"
        return $?
    fi

    # Record whether node_modules exists *before* the script installs anything
    # (symlink reinstall, dep updates, lockfile install all come later). This
    # is the "did it exist before the build" check: if it was absent now, the
    # build's node_modules is something this run created and is deleted after.
    if [ -d "$project_path/node_modules" ]; then
        NODE_MODULES_EXISTED=true
    else
        NODE_MODULES_EXISTED=false
        log_info "node_modules absent at start -- will delete it after the build"
    fi

    # Detect package manager for this project
    detect_package_manager "$project_path"

    # Detect and remove symlinks (e.g. from bun link) in node_modules/@sudobility
    remove_sudobility_symlinks "$project_path"

    log_info "Updating @sudobility dependencies to latest..."
    local update_result=0
    update_sudobility_deps "$project_path" || update_result=$?
    if [ "$update_result" -ne 0 ]; then
        if [ "$update_result" -eq 2 ]; then
            log_error "Failed to fetch @sudobility package from the registry, stopping"
        else
            log_error "Failed to update @sudobility dependencies, stopping"
        fi
        return 1
    fi

    # Deployment invariant: resolve sibling file links ("../" tsconfig paths)
    # from the package manager, not from sibling checkouts. Done here -- after
    # the registry dep update, before change detection and formatting -- so the
    # normalization is formatted, validated, committed, and pushed like any
    # other change.
    normalize_sibling_links_to_package_manager "$project_path"

    if [ "$SUBPACKAGES_MODE" = true ]; then
        if ! process_subpackages "$project_path"; then
            log_error "Failed to process sub-packages for $(basename "$project_path")"
            return 1
        fi
    fi

    # Auto-format TypeScript projects after dependency updates to fix prettier
    # drift. Skip when node_modules is absent -- the formatter binary lives
    # there, so running it would just fail with "command not found" (exit 127).
    # When @sudobility deps actually changed, update_sudobility_deps already ran
    # `bun add`, which installed node_modules, so the meaningful case still
    # formats. A project with no deps to install and no node_modules (e.g. right
    # after a disk clean) has no drift to fix and is validated from source after
    # an install below only if it has changes.
    if [ "$PKG_MANAGER" != "python" ] && [ -f "$project_path/package.json" ]; then
        local has_format_script
        has_format_script=$(bun -e "const s=require('$(js_path "$project_path/package.json")').scripts||{};console.log(s.format?'yes':'no')" 2>/dev/null) || has_format_script="no"
        if [ "$has_format_script" = "yes" ]; then
            if [ -d "$project_path/node_modules" ]; then
                log_info "Running format..."
                (cd "$project_path" && pm_run format) 2>&1 || true
            else
                log_info "Skipping format (node_modules absent)"
            fi
        fi
    fi

    local has_changes=false
    if has_project_changes; then
        has_changes=true
    fi

    # Committed-but-unpushed work counts as a change. Without this the project
    # is skipped, its commits never reach the remote, and CI never publishes --
    # while the run still reports success.
    # (Repo-wide, so for a sub-project of a combined repo the question is
    # asked once for the whole repo, in process_combined_project.)
    local has_unpushed=false
    if [ "$DEFER_COMMIT" = false ] && has_unpushed_commits; then
        has_unpushed=true
    fi

    if [ "$has_changes" = true ]; then
        log_info "Changed files:"
        git diff --name-only -- . ':(exclude)node_modules'
        git diff --cached --name-only -- . ':(exclude)node_modules'
    fi

    if [ "$has_changes" = false ] && [ "$has_unpushed" = true ]; then
        log_info "No working-tree changes, but $(git rev-list --count '@{u}..HEAD' 2>/dev/null) commit(s) ahead of upstream -- pushing without another version bump"
        if ! commit_and_push "$project_path" "$project_name"; then
            log_error "Failed to push existing commits for $project_name"
            return 1
        fi
        return 2
    fi

    if [ "$has_changes" = false ] && [ "$has_unpushed" = false ] && [ "$FORCE_MODE" = false ]; then
        log_info "No changes detected in $project_name, skipping"
        return 2  # Return 2 to indicate "skipped, no changes"
    fi

    VERSION_BUMPED=true
    if is_react_native_app "$project_path"; then
        VERSION_BUMPED=false
    fi

    if [ "$VERSION_BUMPED" = false ]; then
        if [ "$has_changes" = false ] && [ "$has_unpushed" = false ]; then
            log_info "$project_name is a React Native app (no version bump) with no changes, skipping"
            return 2
        fi
        log_info "React Native app: proceeding with validation, version will not be bumped"
    elif [ "$FORCE_MODE" = true ] && [ "$has_changes" = false ]; then
        log_warning "FORCE MODE: Proceeding with version bump despite no changes"
    else
        log_info "Changes detected, proceeding with validation and version bump"
    fi

    # Code changes were detected (or --force / an RN app with changes), so this
    # project will be validated and built. Run a fresh install first: only the
    # processing path reaches here -- skipped no-change projects return earlier
    # and never install. This guarantees the tooling that validation needs
    # (typecheck/lint/test/build all live in node_modules) is present even when
    # node_modules was removed beforehand (e.g. by clean.sh), and that it
    # matches a package.json just bumped by the @sudobility dep update. A
    # node_modules created here is deleted after the build when it did not exist
    # before the run (NODE_MODULES_EXISTED=false).
    # Node projects only: validation tooling (typecheck/lint/test/build) lives in
    # node_modules, so a fresh install guarantees it is present and matches a
    # package.json just bumped by the dep update. A Python project has no
    # package.json and `pm_install` has no python branch -- it would fall through
    # to `npm install`, which (finding no package.json in the project) walks up
    # to the parent directory and aborts the whole run with ENOENT. Python
    # validation runs from .venv/bin and needs no install here, so skip it, the
    # same way the format step and the lockfile-update install below are skipped.
    if [ "$PKG_MANAGER" != "python" ] && [ -f "$project_path/package.json" ]; then
        log_info "Code changes detected -- installing dependencies before validation..."
        if ! run_with_timeout 300 pm_install; then
            log_error "Failed to install dependencies before validation for $project_name"
            return 1
        fi
        log_success "Dependencies installed"
    fi

    log_info "Running validation checks..."
    if ! validate_project "$project_path"; then
        log_error "Validation failed for $project_name"
        return 1
    fi

    log_success "All validation checks passed"

    if [ "$PKG_MANAGER" = "python" ]; then
        # Python projects have no package.json, so the node block below never
        # fires. Bump pyproject.toml here (bump_version has a python branch) or
        # the version never moves, CI sees no release, and Docker never
        # publishes. No lockfile pm_install: it has no python branch and would
        # fall through to npm install (see the comment above the install block).
        if ! bump_version "$project_path"; then
            log_error "Failed to bump version for $project_name"
            return 1
        fi
    elif [ -f "$project_path/package.json" ]; then
        if [ "$VERSION_BUMPED" = false ]; then
            log_info "Skipping version bump (React Native app)"
        elif ! bump_version "$project_path"; then
            log_error "Failed to bump version for $project_name"
            return 1
        fi

        log_info "Updating $PKG_LOCKFILE..."
        local install_exit_code=0
        if run_with_timeout "$GIT_OPERATION_TIMEOUT" pm_install; then
            :
        else
            install_exit_code=$?
            if [ "$install_exit_code" -eq 143 ]; then
                log_error "Updating $PKG_LOCKFILE timed out after ${GIT_OPERATION_TIMEOUT}s"
            else
                log_error "Failed to update $PKG_LOCKFILE (exit code: $install_exit_code)"
            fi
            return 1
        fi
        log_success "$PKG_LOCKFILE updated"
    fi

    if [ "$DEFER_COMMIT" = true ]; then
        # Sub-project of a combined repo: the repo commits and pushes once,
        # after every sub-project has passed. Only the disk cleanup that
        # commit_and_push would have done for this directory happens here.
        remove_build_artifacts "$project_path"
        remove_created_node_modules "$project_path"
        log_success "$project_name validated (commit deferred to the repo)"
        return 0
    fi

    # New packages are first-published by CI to GitHub Packages (GITHUB_TOKEN can
    # create a package non-interactively); no local bootstrap/npm-login needed.
    if ! commit_and_push "$project_path" "$project_name"; then
        log_error "Failed to commit and push for $project_name"
        return 1
    fi

    log_success "Successfully processed $project_name"
    return 0
}

# Process a combined repo: every sub-project is updated, validated and bumped
# on its own (process_project with the commit deferred); then the repo as a
# whole gets one commit and one push. Returns like process_project: 0 pushed,
# 1 failed, 2 nothing to do.
process_combined_project() {
    local repo_path="$1"
    local repo_name=$(basename "$repo_path")
    local subs
    subs=$(detect_subprojects "$repo_path")

    log_info "Combined repo $repo_name: sub-projects: $subs"

    if [ -n "$ONLY_SUBPROJECT" ]; then
        case " $subs " in
            *" $ONLY_SUBPROJECT "*) ;;
            *)
                log_info "$repo_name has no '$ONLY_SUBPROJECT' sub-project, skipping"
                return 2
                ;;
        esac
    fi

    COMBINED_PUBLISHED_IDS=()
    local bumped=()
    local sub result sub_version sub_published

    for sub in $subs; do
        if [ -n "$ONLY_SUBPROJECT" ] && [ "$sub" != "$ONLY_SUBPROJECT" ]; then
            log_info "Skipping $repo_name/$sub (--only $ONLY_SUBPROJECT)"
            continue
        fi

        result=0
        DEFER_COMMIT=true
        process_project "$repo_path/$sub" || result=$?
        DEFER_COMMIT=false

        if [ "$result" -eq 1 ]; then
            log_error "$repo_name/$sub failed -- nothing in $repo_name is committed"
            return 1
        fi

        if [ "$result" -eq 0 ] && [ "$VERSION_BUMPED" = true ]; then
            sub_version=$(read_project_version "$repo_path/$sub")
            [ -n "$sub_version" ] && bumped+=("$sub $sub_version")
            sub_published=$(published_package_id "$repo_path/$sub")
            [ -n "$sub_published" ] && COMBINED_PUBLISHED_IDS+=("$repo_path/$sub|$sub_published")
        fi
    done

    # Commit from the repo root, so changes outside every sub-project
    # (app_store/, scripts/, .github/, root docs) are included. With --only,
    # commit from that sub-project's folder instead: change detection and
    # staging are scoped to the current directory, which keeps everything that
    # was not validated in this run out of the commit.
    local commit_dir="$repo_path"
    if [ -n "$ONLY_SUBPROJECT" ]; then
        commit_dir="$repo_path/$ONLY_SUBPROJECT"
    fi
    cd "$commit_dir" || {
        log_error "Failed to navigate to $commit_dir"
        return 1
    }

    if ! has_project_changes && ! has_unpushed_commits; then
        log_info "No changes detected in $repo_name, skipping"
        return 2
    fi

    log_section "Committing: $repo_name"
    if [ ${#bumped[@]} -gt 0 ]; then
        VERSION_BUMPED=true
        local joined
        joined=$(printf '%s, ' "${bumped[@]}")
        COMMIT_VERSION_OVERRIDE="${joined%, }"
        log_info "Versions bumped: $COMMIT_VERSION_OVERRIDE"
    else
        VERSION_BUMPED=false
        COMMIT_VERSION_OVERRIDE="unchanged"
        log_info "No sub-project version was bumped"
    fi

    # The root has no node_modules of its own and no package manager.
    NODE_MODULES_EXISTED=true
    PKG_MANAGER=""

    local commit_result=0
    commit_and_push "$repo_path" "$repo_name" || commit_result=$?
    COMMIT_VERSION_OVERRIDE=""

    if [ "$commit_result" -ne 0 ]; then
        log_error "Failed to commit and push for $repo_name"
        return 1
    fi

    log_success "Successfully processed $repo_name"
    return 0
}

# Main execution function
run_push_projects() {
    local base_dir="$1"
    shift
    local projects=("$@")

    log_section "Starting Multi-Project Update and Release Process (v$PUSH_PROJECTS_VERSION)"
    if [ "$FORCE_MODE" = true ]; then
        log_warning "FORCE MODE: Will bump version on ALL projects regardless of changes"
    else
        log_info "Logic: Update deps -> Check changes -> If changes: validate, bump, commit, push"
    fi
    if [ "$SUBPACKAGES_MODE" = true ]; then
        log_info "SUBPACKAGES MODE: Will also process /packages sub-directories"
    fi
    if [ "$CONTINUE_ON_ERROR" = true ]; then
        log_info "CONTINUE ON ERROR: Will log failures and continue to next project"
    fi
    if [ -n "$STARTING_PROJECT" ]; then
        log_info "STARTING PROJECT: Will skip projects until reaching '$STARTING_PROJECT'"
    fi

    local start_time=$(date +%s)
    local total_projects=${#projects[@]}
    local current_project=0
    local found_starting_project=false
    local changes_counter=0  # Counter for projects with changes
    # "name@version" for each project that has actually published since the
    # last wait. Kept separately from changes_counter because the two answer
    # different questions: the counter says something happened, this says what
    # is in flight on npm. A wait must poll for *these*, never for the project
    # it happens to be standing on — that one may have been skipped, in which
    # case its version is already served and the poll returns instantly,
    # granting no wait at all to whichever project really did publish.
    local pending_published_ids=()

    # If no starting project specified, consider it "found" immediately
    if [ -z "$STARTING_PROJECT" ]; then
        found_starting_project=true
    fi

    for project_spec in "${projects[@]}"; do
        current_project=$((current_project + 1))

        IFS=':' read -r project_path wait_time <<< "$project_spec"

        # Get project name from path for comparison
        local project_name=$(basename "$project_path")

        # Check if this is the starting project
        if [ "$found_starting_project" = false ]; then
            if [ "$project_name" = "$STARTING_PROJECT" ]; then
                found_starting_project=true
                log_info "Found starting project: $STARTING_PROJECT"
            else
                log_info "Skipping $project_name (before starting project '$STARTING_PROJECT')"
                continue
            fi
        fi

        log_info "Progress: $current_project/$total_projects"

        local abs_path="$(cd "$base_dir" && cd "$project_path" 2>/dev/null && pwd)"

        if [ -z "$abs_path" ]; then
            if [ "$CONTINUE_ON_ERROR" = true ]; then
                log_error "Failed to resolve path: $project_path - continuing to next project"
                FAILED_PROJECTS+=("$project_path")
                FAILED_REASONS+=("Failed to resolve path")
                continue
            else
                log_error "Failed to resolve path: $project_path"
                exit 1
            fi
        fi

        local process_result=0
        process_project "$abs_path" || process_result=$?

        if [ "$process_result" -eq 1 ]; then
            if [ "$CONTINUE_ON_ERROR" = true ]; then
                log_error "Failed to process $(basename "$abs_path") - continuing to next project"
                FAILED_PROJECTS+=("$(basename "$abs_path")")
                FAILED_REASONS+=("Validation, build, or push failed")
            else
                log_error "Failed to process $(basename "$abs_path")"
                log_error "Stopping execution (push_projects.sh v$PUSH_PROJECTS_VERSION)"
                exit 1
            fi
        elif [ "$process_result" -eq 0 ]; then
            # Project had changes and was committed
            changes_counter=$((changes_counter + 1))
            # Recorded here, at the moment it publishes, rather than read back
            # at the wait — by then the loop has moved on to another project.
            local just_published
            just_published=$(published_package_id "$abs_path")
            if [ -n "$just_published" ]; then
                pending_published_ids+=("$abs_path|$just_published")
            fi
            # A combined repo publishes from its sub-projects, not its root.
            if [ ${#COMBINED_PUBLISHED_IDS[@]} -gt 0 ]; then
                pending_published_ids+=("${COMBINED_PUBLISHED_IDS[@]}")
            fi
        fi
        COMBINED_PUBLISHED_IDS=()
        # process_result=2 means skipped (no changes), counter stays the same

        if [ "$wait_time" -gt 0 ]; then
            if [ "${#pending_published_ids[@]}" -gt 0 ]; then
                # The configured wait is treated as a floor on the cap, not as
                # the duration: a project that asked for 150s clearly expects a
                # slow publish, but the poll should still be allowed to outlast
                # it rather than give up at the number somebody guessed.
                local poll_cap="$NPM_PUBLISH_POLL_MAX"
                [ "$wait_time" -gt "$poll_cap" ] && poll_cap="$wait_time"

                # Every publish still in flight, not just the most recent —
                # several projects can publish between two waits when the ones
                # in between are configured with a 0 wait. Poll the whole batch
                # concurrently so this boundary costs one cap, not one cap per
                # package.
                if ! wait_for_pending_npm_publishes "$poll_cap" "${pending_published_ids[@]}"; then
                    log_error "Stopping before downstream packages consume stale versions"
                    return 1
                fi

                # Once, after the whole set: the cache only has to be dropped
                # before the next project resolves its dependencies.
                invalidate_packument_cache

                pending_published_ids=()
                changes_counter=0
            elif [ "$changes_counter" -gt 0 ]; then
                # Something was processed, but nothing reached npm — a private
                # package, or a project that publishes no package at all. There
                # is no registry answer to wait for, so waiting is pure delay.
                log_info "$changes_counter project(s) processed, none published — no wait needed"
                changes_counter=0
            else
                log_info "No changes published, skipping wait"
            fi
        fi
    done

    # A list may end with zero-delay projects. There is no later non-zero
    # boundary to trigger their batch, so flush it once before reporting done.
    if [ "${#pending_published_ids[@]}" -gt 0 ]; then
        log_info "Final publication batch: checking ${#pending_published_ids[@]} package(s)..."
        if ! wait_for_pending_npm_publishes "$NPM_PUBLISH_POLL_MAX" "${pending_published_ids[@]}"; then
            log_error "One or more final package releases did not become available"
            return 1
        fi
        invalidate_packument_cache
        pending_published_ids=()
    fi

    # Check if starting project was found (if specified)
    if [ -n "$STARTING_PROJECT" ] && [ "$found_starting_project" = false ]; then
        log_error "Starting project '$STARTING_PROJECT' was not found in the projects list"
        exit 1
    fi

    local end_time=$(date +%s)
    local duration=$((end_time - start_time))
    local minutes=$((duration / 60))
    local seconds=$((duration % 60))

    # Print failure summary if there were failures in continue-on-error mode
    if [ "$CONTINUE_ON_ERROR" = true ] && [ ${#FAILED_PROJECTS[@]} -gt 0 ]; then
        log_section "Failure Summary"
        log_error "${#FAILED_PROJECTS[@]} project(s) failed:"
        for i in "${!FAILED_PROJECTS[@]}"; do
            log_error "  - ${FAILED_PROJECTS[$i]}: ${FAILED_REASONS[$i]}"
        done
        echo ""
        log_warning "Total time: ${minutes}m ${seconds}s"
        log_warning "Completed with ${#FAILED_PROJECTS[@]} failure(s)"
        exit 1
    fi

    log_section "All Projects Processed Successfully!"
    log_success "Total time: ${minutes}m ${seconds}s"
    log_success "All projects updated, validated, versioned, and pushed"
}

# Parse command-line arguments when run directly
parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --help|-h)
                show_help
                ;;
            --force|-f)
                FORCE_MODE=true
                shift
                ;;
            --subpackages|-s)
                SUBPACKAGES_MODE=true
                shift
                ;;
            --continue-on-error|-c)
                CONTINUE_ON_ERROR=true
                shift
                ;;
            --codex)
                AI_COMMIT=true
                AI_COMMIT_PROVIDER="codex"
                shift
                ;;
            --projects-file)
                PROJECTS_FILE="$2"
                shift 2
                ;;
            --starting-project)
                STARTING_PROJECT="$2"
                shift 2
                ;;
            --only)
                ONLY_SUBPROJECT="$2"
                case " $SUBPROJECT_DIRS " in
                    *" $ONLY_SUBPROJECT "*) ;;
                    *)
                        log_error "--only expects one of: $SUBPROJECT_DIRS"
                        exit 1
                        ;;
                esac
                shift 2
                ;;
            --no-ai)
                AI_COMMIT=false
                shift
                ;;
            *)
                log_error "Unknown option: $1"
                echo "Use --help for usage information"
                exit 1
                ;;
        esac
    done
}

# Entry point when script is run directly (not sourced)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    parse_args "$@"

    if [ -n "$PROJECTS_FILE" ]; then
        # Read projects from file
        if [ ! -f "$PROJECTS_FILE" ]; then
            log_error "Projects file not found: $PROJECTS_FILE"
            exit 1
        fi

        PROJECTS=()
        while IFS= read -r line || [ -n "$line" ]; do
            # Skip empty lines and comments
            [[ -z "$line" || "$line" =~ ^# ]] && continue
            PROJECTS+=("$line")
        done < "$PROJECTS_FILE"

        BASE_DIR="$(dirname "$PROJECTS_FILE")"
        run_push_projects "$BASE_DIR" "${PROJECTS[@]}"
    elif [ ${#PROJECTS[@]} -gt 0 ]; then
        # PROJECTS array was defined before sourcing
        run_push_projects "$(pwd)" "${PROJECTS[@]}"
    else
        log_error "No projects defined. Either define PROJECTS array or use --projects-file"
        show_help
    fi
fi
