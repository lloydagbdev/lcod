#!/usr/bin/env bash
# A deployment helper written for the syntax corpus.
set -euo pipefail
IFS=$'\n\t'

readonly SCRIPT_NAME="${0##*/}"
readonly VERSION="2.4.1"
readonly ROOT="${ROOT:-/srv/app}"
readonly MAX_RETRIES=5

declare -a TARGETS=()
declare -A SEEN=()
VERBOSE=0

usage() {
    cat <<-EOF
	usage: $SCRIPT_NAME [-v] [-r root] target...

	Deploy the given targets under $ROOT.
	Version: $VERSION
	EOF
}

log() {
    local level=$1
    shift
    printf '[%s] %s: %s\n' "$(date -u +%H:%M:%S)" "$level" "$*" >&2
}

die() {
    log ERROR "$@"
    exit 1
}

parse_args() {
    while getopts ':vr:h' opt; do
        case "$opt" in
            v) VERBOSE=$((VERBOSE + 1)) ;;
            r) ROOT=$OPTARG ;;
            h) usage; exit 0 ;;
            :) die "option -$OPTARG needs a value" ;;
            \?) die "unknown option -$OPTARG" ;;
        esac
    done
    shift $((OPTIND - 1))
    TARGETS=("$@")
}

check_root() {
    if [[ ! -d $ROOT ]]; then
        die "no such directory: $ROOT"
    fi
    if [[ ! -w $ROOT ]]; then
        die "cannot write to $ROOT"
    fi
}

wait_for() {
    local url=$1 tries=${2:-$MAX_RETRIES} delay=1
    local attempt=1
    until curl --fail --silent --show-error "$url" >/dev/null 2>&1; do
        if ((attempt >= tries)); then
            return 1
        fi
        log WARN "attempt $attempt of $tries failed for $url"
        sleep "$delay"
        delay=$((delay * 2))
        attempt=$((attempt + 1))
    done
}

deploy_one() {
    local target=$1
    local source="$ROOT/src/$target"
    local dest="${DESTINATION:-/var/www}/$target"

    [[ -e $source ]] || { log WARN "skipping missing $source"; return 0; }
    [[ -n ${SEEN[$target]:-} ]] && { log INFO "already deployed $target"; return 0; }
    SEEN[$target]=1

    mkdir -p "$dest"
    rsync --archive --delete --exclude='*.tmp' "$source/" "$dest/"
    log INFO "deployed $target -> $dest"
}

summarise() {
    local total=${#TARGETS[@]} ok=0 failed=0
    for target in "${TARGETS[@]}"; do
        if [[ -d "${DESTINATION:-/var/www}/$target" ]]; then
            ok=$((ok + 1))
        else
            failed=$((failed + 1))
        fi
    done
    printf 'targets: %d, ok: %d, failed: %d\n' "$total" "$ok" "$failed"
    ((failed == 0))
}

main() {
    parse_args "$@"
    check_root

    if ((${#TARGETS[@]} == 0)); then
        usage
        exit 64
    fi

    trap 'log WARN "interrupted"; exit 130' INT TERM

    for target in "${TARGETS[@]}"; do
        deploy_one "$target" &
        while (( $(jobs -rp | wc -l) >= 4 )); do
            wait -n || true
        done
    done
    wait

    if wait_for "http://localhost:8080/health"; then
        log INFO "service is healthy"
    else
        log ERROR "service did not come up"
    fi

    local greeting="hello, ${USER:-world}!"
    local escaped=$'tab\there and newline\n'
    local count
    count=$(find "$ROOT" -type f -name '*.sh' | wc -l)
    printf '%s %s files=%d\n' "$greeting" "${escaped%$'\n'}" "$count"

    case "$VERBOSE" in
        0) ;;
        1) log INFO "verbose mode" ;;
        *) log DEBUG "very verbose ($VERBOSE)" ;;
    esac

    summarise
}

main "$@"
