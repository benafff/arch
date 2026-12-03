#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"

trap 'finish_job "$?" prepare' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
start_timing 'Inspect runner environment'
capture_log report_environment 'Image preparation runner' "${GITHUB_WORKSPACE:-$PWD}" "$RUNNER_TEMP" || true
start_timing 'Reclaim runner disk space'
free_space
start_timing 'Install ORAS'
install_oras
start_timing 'Authenticate to registry'
registry_login

if [[ $MODE == initialize-registry ]]; then
    start_timing 'Registry probe'
    cd "$RUNNER_TEMP"
    printf 'Registry check.\n' > registry-probe.txt
    push_files registry-probe registry-probe.txt || fail 'Could not initialize GHCR.'
    check_registry_access
    echo 'Registry check passed.'
    exit
fi

check_registry_access
[[ $SOURCE_REPOSITORY =~ ^[A-Za-z0-9.-]+/[A-Za-z0-9_.-]+$ && -n $SOURCE_TOKEN ]] ||
    fail 'Set SOURCE_REPOSITORY and SOURCE_TOKEN in the environment.'
git check-ref-format "refs/heads/$SOURCE_BRANCH" || fail 'Set SOURCE_BRANCH to a valid branch name.'
[[ $STAGE_MINUTES =~ ^[0-9]{2,3}$ ]] && (( 10#$STAGE_MINUTES >= 30 && 10#$STAGE_MINUTES <= 330 )) ||
    fail 'Stage budget must be a whole number between 30 and 330 minutes.'

context=$(mktemp -d "$RUNNER_TEMP/build-context.XXXXXX")
mkdir -p "$context/packaging" "$context/.github/ci/container"

start_timing 'Fetch packaging commit'
source_url="$GITHUB_API_URL/repos/$SOURCE_REPOSITORY"
branch_path=$(jq -nr --arg branch "$SOURCE_BRANCH" '$branch | @uri')
revision=$(capture_errors curl --fail --silent --show-error --retry 3 \
    --header "Authorization: Bearer $SOURCE_TOKEN" \
    "$source_url/commits/heads/$branch_path" |
    capture_errors jq -er '[.sha, .commit.committer.date] | @tsv') ||
    fail 'Could not resolve the source branch. Check SOURCE_BRANCH and source repository access.'
IFS=$'\t' read -r source_commit commit_date <<< "$revision"
[[ $source_commit =~ ^[0-9a-f]{40}$ && -n $commit_date ]] ||
    fail 'The source branch resolved to invalid commit metadata.'
source_epoch=$(date --date="$commit_date" +%s) || fail 'Invalid commit timestamp.'
if ! capture_log curl --fail --silent --show-error --location --retry 3 \
        --header "Authorization: Bearer $SOURCE_TOKEN" \
        --output "$context/source.tar.gz" "$source_url/tarball/$source_commit" ||
    ! capture_log tar -xf "$context/source.tar.gz" -C "$context/packaging" --strip-components=1; then
    fail 'Could not download and extract the selected source commit.'
fi
rm "$context/source.tar.gz"
test -f "$context/packaging/PKGBUILD" || fail 'The selected commit does not contain PKGBUILD.'
cp .github/ci/container/{Dockerfile,run.sh} "$context/.github/ci/container/"
cp .github/ci/audit.sh "$context/.github/ci/"
unset SOURCE_TOKEN

tag="$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
image_tag="image-$tag"
image="$registry:$image_tag"
start_timing 'Build Arch image'
echo 'Preparing the Arch Linux build image.'
capture_log docker build --platform linux/amd64 --build-arg "SOURCE_DATE_EPOCH=$source_epoch" \
    --file "$context/.github/ci/container/Dockerfile" --tag "$image" "$context" ||
    fail 'Could not prepare the build image.'
start_timing 'Upload Arch image'
check_registry_access
capture_log docker push "$image" || fail 'Could not upload the build image.'
printf 'image=%s\n' "$image_tag" >> "$GITHUB_OUTPUT"
echo 'Build image ready.'
