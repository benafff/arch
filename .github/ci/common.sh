#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/audit.sh"

CI_LOG="$RUNNER_TEMP/build-ci.log"

export DOCKER_CONFIG="$RUNNER_TEMP/build-registry"

capture_log() {
    "$@" 2>&1 | timestamp_lines >>"$CI_LOG"
}

capture_errors() {
    # Preserve stdout for callers that parse command results.
    { "$@" 2>&1 1>&3 | timestamp_lines >>"$CI_LOG"; } 3>&1
}

log_event() {
    TZ=UTC printf '%(%Y-%m-%dT%H:%M:%SZ)T %s\n' -1 "$1" >>"$CI_LOG"
}

trap 'log_event "Command failed at line $LINENO (exit code $?)" 2>/dev/null || true' ERR

fail() {
    log_event "Error: $1" 2>/dev/null || true
    printf '::error::%s\n' "$1" >&2
    exit 1
}

timing_phase=''
timing_start=0

record_timing() {
    local label=$1 start=$2 end=$3 row seconds
    seconds=$((end - start))
    TZ=UTC printf -v row 'Phase timing: %s | %(%Y-%m-%dT%H:%M:%SZ)T to %(%Y-%m-%dT%H:%M:%SZ)T | %02d:%02d:%02d' \
        "$label" "$start" "$end" \
        "$((seconds / 3600))" "$((seconds / 60 % 60))" "$((seconds % 60))"
    log_event "$row"
}

finish_timing() {
    if [[ -n $timing_phase ]]; then
        record_timing "$timing_phase" "$timing_start" "$EPOCHSECONDS"
        log_event "Finished $timing_phase"
        timing_phase=''
    fi
}

start_timing() {
    finish_timing
    timing_phase=$1
    timing_start=$EPOCHSECONDS
    log_event "Started $timing_phase"
}

free_space() {
    capture_log sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache/CodeQL
    capture_log sudo docker image prune --all --force
}

install_oras() {
    local archive="$RUNNER_TEMP/oras_1.3.0_linux_amd64.tar.gz"
    capture_log curl --fail --silent --show-error --location --retry 3 --output "$archive" \
        https://github.com/oras-project/oras/releases/download/v1.3.0/oras_1.3.0_linux_amd64.tar.gz || return
    printf '%s  %s\n' '6cdc692f929100feb08aa8de584d02f7bcc30ec7d88bc2adc2054d782db57c64' "$archive" |
        capture_log sha256sum --check || return
    capture_log tar --extract --gzip --file "$archive" --directory "$RUNNER_TEMP" oras || return
    export PATH="$RUNNER_TEMP:$PATH"
}

registry_login() {
    [[ -n ${GHCR_PACKAGE:-} ]] || fail 'GHCR_PACKAGE is empty. Add it as a secret in the package-build environment.'
    [[ $GHCR_PACKAGE =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] ||
        fail 'GHCR_PACKAGE must be a bare lowercase package name using letters, digits, and single hyphens.'
    [[ -n ${GHCR_TOKEN:-} ]] || fail 'Set the GHCR_TOKEN environment secret.'
    mkdir -m 700 -p "$DOCKER_CONFIG" || fail 'Could not create the registry credential directory.'
    printf '%s\n' "$GHCR_TOKEN" |
        capture_log docker login ghcr.io --username "$GITHUB_REPOSITORY_OWNER" --password-stdin ||
        fail 'GHCR authentication failed.'
    registry="ghcr.io/${GITHUB_REPOSITORY_OWNER,,}/$GHCR_PACKAGE"
}

check_registry_access() {
    local metadata
    metadata=$(capture_errors curl --fail --silent --show-error \
        --header "Authorization: Bearer $GHCR_TOKEN" \
        "$GITHUB_API_URL/user/packages/container/$GHCR_PACKAGE") ||
        fail 'Registry package unavailable. Run initialize-registry first.'
    jq -e --arg owner "$GITHUB_REPOSITORY_OWNER" \
        '.visibility == "private" and (.owner.login | ascii_downcase) == ($owner | ascii_downcase)' \
        <<<"$metadata" >/dev/null || fail 'GHCR package must be private and owned by the CI account.'
}

push_files() {
    local tag=$1 reference
    shift
    reference=$(capture_errors oras push "$registry:$tag" --registry-config "$DOCKER_CONFIG/config.json" --format json "$@" |
        capture_errors jq -er '.reference') || return 1
    [[ $reference == "$registry"@* ]] || fail 'Unexpected registry reference.'
    verify_digest "${reference#"$registry"@}"
}

upload_diagnostic() {
    local tag=$1 path=$2
    if (
        # Leave the log untouched while ORAS reads it.
        CI_LOG=/dev/null
        if [[ -z ${registry:-} ]]; then
            registry_login || exit 1
        fi
        check_registry_access &&
            { command -v oras >/dev/null || install_oras; } &&
            cd "$(dirname "$path")" &&
            push_files "$tag" "$(basename "$path")"
    ) >/dev/null 2>&1; then
        echo 'Diagnostic log uploaded.'
    else
        echo '::warning::Could not upload the diagnostic log.'
    fi
}

finish_job() {
    local status=$1 suffix=$2
    finish_timing || true
    if (( status != 0 )) && [[ -s $CI_LOG ]]; then
        log_event "Job exited with code $status" || true
        upload_diagnostic "log-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT-$suffix" "$CI_LOG"
    fi
}

verify_digest() {
    [[ $1 =~ ^sha256:[0-9a-f]{64}$ ]] || fail 'Unexpected registry digest.'
}

resolve_registry_tag() {
    local digest
    digest=$(capture_errors oras resolve --registry-config "$DOCKER_CONFIG/config.json" "$registry:$1") ||
        fail 'Could not resolve the registry tag.'
    verify_digest "$digest"
    printf '%s\n' "$digest"
}
