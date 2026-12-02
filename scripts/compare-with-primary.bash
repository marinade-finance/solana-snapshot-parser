#!/bin/bash

set -e
set -o pipefail

primary_build_id="$1"
work_dir="$2"

if [[ -z $primary_build_id ]] || [[ -z $work_dir ]]
then
    echo "Usage: $0 <primary-build-id> <work-dir>" >&2
    exit 1
fi

until buildkite-agent artifact download --build "$primary_build_id" primary-snapshot.txt "$work_dir"
do
    echo "Waiting for the primary build $primary_build_id to finish its parse" >&2
    sleep 60
done

primary_snapshot=$(<"$work_dir/primary-snapshot.txt")
shadow_snapshot=$(basename "$work_dir"/snapshot-*.tar.zst)
if [[ $primary_snapshot != "$shadow_snapshot" ]]
then
    printf 'Not compared: the primary parsed `%s`, this run `%s`\n' "$primary_snapshot" "$shadow_snapshot" \
        | buildkite-agent annotate --style info --context "compare"
    exit 0
fi

mkdir -p "$work_dir/primary" "$work_dir/shadow"
buildkite-agent artifact download --build "$primary_build_id" "*.json" "$work_dir/primary"
buildkite-agent artifact download "*.json" "$work_dir/shadow"

if differences=$(diff -rq "$work_dir/primary" "$work_dir/shadow")
then
    printf 'Output of `%s` is identical to the primary parse\n' "$shadow_snapshot" \
        | buildkite-agent annotate --style success --context "compare"
else
    printf 'Output of `%s` differs from the primary parse:\n```\n%s\n```\n' "$shadow_snapshot" "$differences" \
        | buildkite-agent annotate --style warning --context "compare"
    exit 1
fi
