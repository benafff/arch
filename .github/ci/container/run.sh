#!/usr/bin/env bash
set -euo pipefail

if (( EUID == 0 )); then
    chown builder:builder /mnt/input /mnt/output /mnt/progress
    exec runuser -u builder -- /bin/bash "$0"
fi

cd /home/builder/packaging
export CARGO_HOME="$PWD/src/.cargo"
source /usr/local/lib/build-audit.sh
report_environment 'Build container' "$PWD" /mnt/input /mnt/output /mnt/progress || true

set_phase() {
    printf 'Container phase: %s\n' "$1"
    printf '%s\t%s\n' "$EPOCHSECONDS" "$1" >> /mnt/progress/.phase-times
    printf '%s\n' "$1" > /mnt/progress/.phase
}
export -f set_phase

if [[ -f /mnt/input/progress.tar.zst.sum ]]; then
    set_phase restoring
    (
        cd /mnt/input
        parts=(part-*)
        test -f "${parts[0]}"
        read -r expected _ < progress.tar.zst.sum
        actual=$(cat "${parts[@]}" | sha256sum)
        [[ ${actual%% *} == "$expected" ]]
        for part in "${parts[@]}"; do
            cat "$part"
            rm -- "$part"
        done
    ) | zstd --decompress --stdout | tar -xf -
    test -f src/.prepared
fi

status=0
timeout --kill-after=10m "${STAGE_MINUTES}m" bash -ec '
    if [[ ! -f src/.prepared ]]; then
        set_phase preparing
        makepkg --holdver --nobuild --nodeps --noconfirm
        touch src/.prepared
    fi
    set_phase building
    makepkg --noextract --nodeps --noconfirm
' || status=$?

case $status in
    0)
        set_phase packaging
        packages=("$PKGDEST"/*.pkg.tar.zst)
        test -f "${packages[0]}"
        mv -- "${packages[@]}" /mnt/output/
        cd /mnt/output
        sha256sum -- ./*.pkg.tar.zst > sum.txt
        ;;
    124)
        if [[ ! -f src/.prepared ]]; then
            echo 'Source preparation exceeded the stage budget.' >&2
            exit 1
        fi
        set_phase checkpointing
        tar --create --format=posix --remove-files --file=- src/ |
            zstd -T0 |
            split --bytes=1G --numeric-suffixes=0 --suffix-length=6 - /mnt/progress/part-
        (
            cd /mnt/progress
            cat part-* | sha256sum | awk '{print $1 "  progress.tar.zst"}' > progress.tar.zst.sum
        )
        ;;
    *)
        exit "$status"
        ;;
esac
