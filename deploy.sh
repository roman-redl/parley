#!/bin/sh
# Deploy Parley on the VPS: pull the repository, refresh the clone with the bots file, assemble
# librechat.yaml, bring the stack up, recreate LibreChat when the config changed.
# Run from the repository directory (/opt/parley) as a user with access to docker.
#
#   ./deploy.sh              full deploy
#   ./deploy.sh --no-pull    no pulls: this repository and the clones are used as they are (first
#                            start, or a clone that cannot be pulled right now)
#
# The whole body is in main, called on the last line: the script updates itself with git pull,
# so the interpreter must have read the entire file before it can change.
set -eu

usage() {
    echo "usage: $0 [--no-pull]" >&2
}

die() {
    echo "deploy: $*" >&2
    exit 1
}

# env_value KEY [FILE]: the last KEY=value line of FILE (default .env), value verbatim after the
# first "=", without quotes handling. .env is never sourced: it holds secrets and non-shell values.
env_value() {
    sed -n "s/^$1=//p" "${2:-.env}" | tail -n 1 | tr -d '\r'
}

# path_inside FILE DIR: success when FILE lies inside DIR (directory boundary respected).
path_inside() {
    [ -n "$2" ] || return 1
    _dir=${2%/}
    [ -n "$_dir" ] || return 1
    case "$1" in
        "$_dir"/*) return 0 ;;
        *) return 1 ;;
    esac
}

# clone_for BOTS_FILE NOTES_DIR HANDOFF_DIR: print the in-container path of the clone that holds
# the bots file ("/data/handoff" or "/data/notes"); print nothing when it lies in neither.
clone_for() {
    if path_inside "$1" "$3"; then
        echo /data/handoff
    elif path_inside "$1" "$2"; then
        echo /data/notes
    fi
}

tools_running() {
    [ -n "$(docker compose ps -q tools 2>/dev/null || true)" ]
}

# update_clone DIR: fast-forward the clone at the in-container path DIR, like the notes loop of
# the tools container: a pull that fails leaves the clone untouched. One retry, because that loop
# may hold the index lock for a moment.
update_clone() {
    echo "deploy: updating $1 in the tools container"
    docker compose exec -T tools git -C "$1" pull --ff-only -q && return 0
    sleep 5
    docker compose exec -T tools git -C "$1" pull --ff-only -q \
        || die "pull of $1 failed (unpushed commits or edits in the clone?): fix the clone, or deploy what is there with --no-pull"
}

# Success when the running LibreChat was started with the current librechat.yaml. The file is
# replaced, never edited in place, and a single-file mount keeps showing the file the container
# started with, so the container's copy is compared with the new one. A container that is not
# running counts as stale.
librechat_config_current() {
    docker compose exec -T librechat cat /app/librechat.yaml 2>/dev/null | cmp -s - librechat.yaml
}

main() {
    no_pull=0
    for arg in "$@"; do
        case "$arg" in
            --no-pull) no_pull=1 ;;
            -h | --help) usage; exit 0 ;;
            *) echo "deploy: unknown argument: $arg" >&2; usage; exit 2 ;;
        esac
    done

    # 1. Repository. A pull that changed this script restarts it, so the new files are not driven
    # by the old version of main; PARLEY_DEPLOY_FROM carries the commit from before the pull.
    cd "$(dirname "$0")"
    old_commit=${PARLEY_DEPLOY_FROM:-$(git rev-parse HEAD)}
    if [ "$no_pull" -eq 0 ] && [ -z "${PARLEY_DEPLOY_FROM:-}" ]; then
        git pull --ff-only || die "git pull --ff-only failed: resolve it by hand"
        if ! git diff --quiet "$old_commit" HEAD -- deploy.sh; then
            echo "deploy: deploy.sh changed, restarting with the new version"
            PARLEY_DEPLOY_FROM=$old_commit
            export PARLEY_DEPLOY_FROM
            exec ./deploy.sh "$@"
        fi
    fi

    # 2. Settings from .env.
    [ -f .env ] || die ".env not found in $(pwd)"
    bots_file=$(env_value BOTS_FILE)
    notes_dir=$(env_value NOTES_DIR)
    handoff_dir=$(env_value HANDOFF_DIR)
    [ -n "$bots_file" ] || die "BOTS_FILE is empty: set the absolute path of the bots file in .env (see .env.example)"
    [ -n "$notes_dir" ] || die "NOTES_DIR is empty: set the absolute path of the notes clone in .env (see .env.example)"

    # 3. Clones, updated in the tools container, which has the keys: the notes clone (the role
    # texts for @vault-text come from it) and the clone that holds the bots file.
    if [ "$no_pull" -eq 0 ]; then
        clones=/data/notes
        if [ "$(clone_for "$bots_file" "$notes_dir" "$handoff_dir")" = /data/handoff ]; then
            clones="$clones /data/handoff"
        fi
        if tools_running; then
            for clone in $clones; do
                update_clone "$clone"
            done
        else
            echo "deploy: the tools container is not running, the clones are used as they are"
        fi
    fi

    # 4. Assemble librechat.yaml.
    rc=0
    python3 assemble.py --base librechat.base.yaml --bots "$bots_file" --notes "$notes_dir" --out librechat.yaml || rc=$?
    case "$rc" in
        0 | 10) ;;
        *) die "assembling librechat.yaml failed (exit $rc), nothing was deployed" ;;
    esac

    # 5. Stack.
    mkdir -p data/web
    docker compose up -d --build --remove-orphans

    # 6. LibreChat does not notice a changed single-file mount, so it is recreated explicitly. The
    # check looks at the container, not at the exit code of assemble.py: a deploy that failed after
    # the file was written is finished by the next run.
    if librechat_config_current; then
        echo "deploy: librechat runs with the current librechat.yaml, it was not recreated"
    else
        echo "deploy: librechat runs with an older librechat.yaml, recreating it (running conversations are cut off)"
        docker compose up -d --force-recreate librechat
    fi

    # 7. Saved agents.
    new_commit=$(git rev-parse HEAD)
    if [ "$old_commit" != "$new_commit" ] && ! git diff --quiet "$old_commit" "$new_commit" -- agents/; then
        echo "deploy: agents/ changed, apply it with:"
        echo "  docker compose exec -T librechat node /app/parley-agents/apply.js"
    fi

    # 8. State.
    docker compose ps --format 'table {{.Service}}\t{{.Status}}' || docker compose ps
}

main "$@"
