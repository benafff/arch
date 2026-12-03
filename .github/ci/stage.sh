#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"

build_log="$RUNNER_TEMP/build-stage.log"
CI_LOG="$build_log"
: > "$build_log"
container_pid=''
logger_pid=''
reporter_pid=''
cleanup() {
    local status=$?
    if [[ -n $reporter_pid ]]; then
        kill "$reporter_pid" 2>/dev/null || true
    fi
    if [[ -n $container_pid ]]; then
        kill "$container_pid" 2>/dev/null || true
    fi
    if [[ -n $logger_pid ]]; then
        kill "$logger_pid" 2>/dev/null || true
    fi
    finish_job "$status" "$STAGE"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

start_timing 'Inspect runner environment'
capture_log report_environment 'Build runner' "${GITHUB_WORKSPACE:-$PWD}" "$RUNNER_TEMP" || true
start_timing 'Authenticate and check registry access'
registry_login
check_registry_access
start_timing 'Reclaim runner disk space'
free_space
start_timing 'Install ORAS'
install_oras
start_timing 'Pull Arch image'
[[ $IMAGE_TAG =~ ^image-${GITHUB_RUN_ID}-[0-9]+$ ]] || fail 'Unexpected build image tag.'
image_digest=$(resolve_registry_tag "$IMAGE_TAG")
log_event "Build image digest: $image_digest"
capture_log docker pull "$registry@$image_digest" || fail 'Could not pull the build image.'

work=$(mktemp -d "$RUNNER_TEMP/build-stage.XXXXXX")
mkdir "$work"/{input,output,progress}
tag="$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT-$STAGE"
shopt -s nullglob

if [[ -n $CHECKPOINT_TAG ]]; then
    start_timing 'Download checkpoint'
    [[ $CHECKPOINT_TAG =~ ^checkpoint-${GITHUB_RUN_ID}-[0-9]+-[12]$ ]] || fail 'Unexpected checkpoint tag.'
    checkpoint_digest=$(resolve_registry_tag "$CHECKPOINT_TAG")
    log_event "Checkpoint digest: $checkpoint_digest"
    echo 'Downloading previous checkpoint.'
    cd "$work/input"
    capture_log oras pull --registry-config "$DOCKER_CONFIG/config.json" "$registry@$checkpoint_digest" || fail 'Could not download the checkpoint.'
    test -s part-000000 && test -s progress.tar.zst.sum ||
        fail 'The checkpoint is missing data or its checksum.'
    previous_logs=(stage-*.log.gz)
    if (( ${#previous_logs[@]} )); then
        mv -- "${previous_logs[@]}" "$work/progress/"
    fi
fi
finish_timing

record_container_timings() {
    local end=$1 timestamp phase label='' start=0 next_label
    local timeline="$work/progress/.phase-times"
    [[ -f $timeline ]] || return 0

    while IFS=$'\t' read -r timestamp phase; do
        [[ $timestamp =~ ^[1-9][0-9]{0,10}$ ]] || continue
        (( timestamp >= start && timestamp <= end )) || continue
        case $phase in
            restoring) next_label='Restore checkpoint' ;;
            preparing) next_label='Prepare sources' ;;
            building) next_label='Build and package (makepkg)' ;;
            packaging) next_label='Collect and checksum packages' ;;
            checkpointing) next_label='Compress and checksum checkpoint' ;;
            *) continue ;;
        esac
        if [[ -n $label ]]; then
            record_timing "$label" "$start" "$timestamp"
        fi
        start=$timestamp
        label=$next_label
    done < "$timeline"
    if [[ -n $label ]]; then
        record_timing "$label" "$start" "$end"
    fi
}

ninja_progress() {
    awk -v mode="$1" '
        { sub(/^[0-9][0-9][0-9][0-9]-[^ ]+ /, "") }
        match($0, /^\[[0-9]+\/[0-9]+\]/) {
            split(substr($0, 2, RLENGTH - 2), count, "/")
            if (count[2] + 0 == 0 || count[1] + 0 > count[2] + 0) next
            finished = count[1] + 0
            total = count[2] + 0
            if (total > largest) largest = total
        }
        END {
            if (mode == "largest") print largest + 0
            else if (total > 0) print finished, total, largest
        }
    '
}

report_progress() {
    local phase_file=$1 log=$2 delay='' phase count last_count=''
    local overall_total=0 finished total largest percent
    shift 2
    trap 'if [[ -n $delay ]]; then kill "$delay" 2>/dev/null || true; fi; exit 0' TERM
    if (( $# )); then
        # A resumed Ninja invocation reports only the work left in its graph.
        overall_total=$(gzip -cd -- "$@" 2>/dev/null | ninja_progress largest) || overall_total=0
    fi

    while true; do
        sleep 60 &
        delay=$!
        wait "$delay" || return
        delay=''

        phase=''
        if [[ -f $phase_file ]]; then
            read -r phase < "$phase_file" || phase=''
        fi

        case $phase in
            restoring) echo "Stage $STAGE: restoring checkpoint." ;;
            preparing) echo "Stage $STAGE: preparing sources." ;;
            building)
                count=$(tail -c 65536 -- "$log" | ninja_progress latest)
                last_count=${count:-$last_count}
                if [[ -n $last_count ]]; then
                    read -r finished total largest <<< "$last_count"
                    if (( largest > overall_total )); then
                        overall_total=$largest
                    fi
                    percent=$((10000 * (overall_total - total + finished) / overall_total))
                    printf 'Stage %s: building (%d.%02d%% overall).\n' "$STAGE" "$((percent / 100))" "$((percent % 100))"
                else
                    echo "Stage $STAGE: building."
                fi
                ;;
            packaging) echo "Stage $STAGE: preparing package upload." ;;
            checkpointing) echo "Stage $STAGE: compressing checkpoint." ;;
            *) echo "Stage $STAGE: waiting for the build container." ;;
        esac
    done
}

echo "Starting build stage $STAGE (budget: $STAGE_MINUTES minutes)."
log_event "Starting build container for stage $STAGE"
exec {log_fd}> >(timestamp_lines >> "$build_log")
logger_pid=$!
docker run --rm --env STAGE_MINUTES \
    --mount "type=bind,source=$work/input,target=/mnt/input" \
    --mount "type=bind,source=$work/output,target=/mnt/output" \
    --mount "type=bind,source=$work/progress,target=/mnt/progress" \
    "$registry@$image_digest" >&"$log_fd" 2>&1 &
container_pid=$!
exec {log_fd}>&-
report_progress "$work/progress/.phase" "$build_log" "$work/progress"/stage-*.log.gz &
reporter_pid=$!

build_status=0
wait "$container_pid" || build_status=$?
container_pid=''
container_end=$EPOCHSECONDS
wait "$logger_pid" || fail 'Could not write the build log.'
logger_pid=''
log_event "Build container exited with code $build_status"
kill "$reporter_pid" 2>/dev/null || true
wait "$reporter_pid" || true
reporter_pid=''
record_container_timings "$container_end"

if (( build_status != 0 )); then
    fail 'The build stage failed.'
fi

start_timing 'Prepare stage log'
# The container assigns these bind mounts to its builder UID.
capture_log sudo chown -hR -- "$(id -u):$(id -g)" "$work/progress" "$work/output" ||
    fail 'Could not restore runner ownership of build outputs.'

gzip -1 -c -- "$build_log" > "$work/progress/stage-$STAGE.log.gz" ||
    fail 'Could not compress the stage log.'

check_registry_access
if [[ -f $work/output/sum.txt ]]; then
    start_timing 'Upload package and build logs'
    mv -- "$work/progress"/stage-*.log.gz "$work/output/"
    cd "$work/output"
    sha256sum -- stage-*.log.gz >> sum.txt
    capture_log sha256sum --check sum.txt || fail 'Package or build log checksum failed.'
    echo "Uploading package."
    push_files "package-$tag" ./*.pkg.tar.zst stage-*.log.gz sum.txt ||
        fail 'Could not upload the Arch package and build logs.'
    printf 'package=package-%s\n' "$tag" >> "$GITHUB_OUTPUT"
    echo 'Package uploaded.'
else
    start_timing 'Upload checkpoint and build logs'
    cd "$work/progress"
    test -s progress.tar.zst.sum && test -s part-000000 ||
        fail 'Build did not produce a usable checkpoint.'
    echo "Uploading checkpoint."
    push_files "checkpoint-$tag" part-* progress.tar.zst.sum stage-*.log.gz ||
        fail 'Could not upload the checkpoint.'
    printf 'checkpoint=checkpoint-%s\n' "$tag" >> "$GITHUB_OUTPUT"
    echo 'Checkpoint uploaded.'
fi
