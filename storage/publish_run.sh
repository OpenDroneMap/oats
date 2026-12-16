#!/bin/bash
#
# Publish an OATS run directory to the Garage (S3) store and regenerate the
# store's index.json. Idempotent per run key. See storage/README.md.
#
# Only the files named in run_filter.txt, test_filter.txt and each test's
# publish lines are published. files.json then lists every file stored for the
# run.
#
# Usage:
#   publish_run.sh <run_dir> <s3_url> --endpoint URL
#   publish_run.sh --reindex <s3_url> --endpoint URL
#   publish_run.sh --remove <run_key> <s3_url> --endpoint URL
#
#   <run_dir>   A run directory containing run_manifest.json, e.g.
#               results/runs/<rev>/<img>/<timestamp>
#   <s3_url>    Bucket URL, e.g. s3://oats-runs
#
# Options:
#   --endpoint URL   S3 endpoint, e.g. http://127.0.0.1:3900 (required)
#   --reindex        Rebuild every run's files.json and index.json from what
#                    is already in the store, without publishing a run
#   --remove KEY     Delete the run stored under KEY, e.g.
#                    <rev>/<img>/<timestamp>, and rebuild index.json
#   -h, --help       Show this help
#
# S3 credentials are read from the environment:
#   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY
#
# Needs rclone and jq.

set -euo pipefail

usage() {
	sed -n '2,/^set -euo/p' "$0" | sed 's/^#\?//;s/^ //' | head -n -1
	exit "${1:-0}"
}

die() {
	echo "$*" >&2
	exit 1
}

# jq program turning a stream of run manifests into the store index. Each run
# contributes its identity plus an aggregate pass/fail count derived from the
# per-dataset bats exit codes.
INDEX_JQ='{
  generated: (now | todateiso8601),
  runs: [ .[] | {
      key: .run_key,
      timestamp: .timestamp,
      image: .image,
      image_digest: .image_digest,
      odm_git_revision: .odm_git_revision,
      group: .group,
      datasets_total: (.datasets | length),
      passed: ([.datasets[] | select(.bats_exit == 0)] | length),
      failed: ([.datasets[] | select(.bats_exit != 0)] | length)
    } ] | sort_by(.timestamp) | reverse
}'

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
RUN_FILTER="$SCRIPT_DIR/run_filter.txt"
COMMON_TEST_FILTER="$SCRIPT_DIR/test_filter.txt"

# Prints a list file's entries, without comments and blank lines.
list_entries(){
	grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$1" || true
}

# Writes the run's rclone filter to stdout. A published path ending in / takes
# everything under that directory.
write_filter(){
	local run_dir="$1"

	list_entries "$RUN_FILTER" | sed 's|^|+ /|'
	list_entries "$COMMON_TEST_FILTER" | sed 's|^|+ /tests/*/*/|'

	jq -r '.tests[] | .output_dir as $dir | .files[]? |
		"+ /" + $dir + (if endswith("/") then . + "**" else . end)' \
		"$run_dir/run_manifest.json"

	echo '- *'
}

# The run key is the run's identity path, written by the harness. Fall back
# to the run directory's own trailing <rev>/<img>/<timestamp> path if absent.
run_key_of() {
	local run_dir="$1" manifest="$1/run_manifest.json" key
	[ -f "$manifest" ] || die "No run_manifest.json in $run_dir"

	key=$(jq -r '.run_key // empty' "$manifest")
	[ -n "$key" ] || key=$(cd "$run_dir" && pwd | awk -F/ '{ print $(NF-2) "/" $(NF-1) "/" $NF }')
	[ -n "$key" ] || die "Could not determine run key"

	echo "$key"
}

# Lists every file stored under a run key, with its size, as files.json in that
# key. It is assembled locally and checked before upload: a failed listing must
# not replace the file list with an empty one. Prints the number of files.
write_file_list() {
	local key="$1" list="$CFG/files.json" count

	rclone lsjson -R --files-only --no-mimetype --no-modtime "$STORE/$key" \
		| jq -c '[.[] | {path: .Path, size: .Size} | select(.path != "files.json")] | sort_by(.path)' > "$list"
	count=$(jq 'length' "$list")
	[ "$count" -gt 0 ] || die "Listed no files under $key; leaving files.json alone"

	rclone rcat "$STORE/$key/files.json" < "$list"
	echo "$count"
}

# Rewrites files.json for every run in the store: each directory holding a
# run_manifest.json. Prints the number of runs.
write_all_file_lists() {
	local keys="$CFG/keys" key count=0

	rclone lsf -R --files-only --include 'run_manifest.json' "$STORE" \
		| sed 's|/\?run_manifest\.json$||' > "$keys"
	while read -r key; do
		write_file_list "$key" > /dev/null
		count=$((count + 1))
	done < "$keys"

	echo "$count"
}

# The manifests in the store are the source of truth and index.json is derived
# from them, so it can be rebuilt at any time. It is assembled locally and
# checked before upload: a failed enumeration must not replace a populated
# index with a short or empty one. Prints the number of runs indexed.
reindex() {
	local required="${1:-}" manifests="$CFG/manifests" index="$CFG/index.json" count

	rclone cat "$STORE" --include 'run_manifest.json' > "$manifests"
	jq -s "$INDEX_JQ" < "$manifests" > "$index"
	count=$(jq '.runs | length' "$index")

	[ "$count" -gt 0 ] || die "Enumerated no runs; leaving index.json alone"
	if [ -n "$required" ]; then
		jq -e --arg k "$required" 'any(.runs[]; .key == $k)' "$index" >/dev/null \
			|| die "$required missing from the rebuilt index; leaving index.json alone"
	fi

	rclone rcat "$STORE/index.json" < "$index"
	echo "$count"
}

# --- Arguments ---------------------------------------------------------------

ENDPOINT=""
REINDEX=false
REMOVE=""
positional=()

while [ $# -gt 0 ]; do
	case "$1" in
		--endpoint) ENDPOINT="$2"; shift 2;;
		--reindex) REINDEX=true; shift;;
		--remove) REMOVE="$2"; shift 2;;
		-h|--help) usage 0;;
		-*) echo "Unknown option: $1" >&2; usage 1;;
		*) positional+=("$1"); shift;;
	esac
done

RUN_DIR=""
if $REINDEX || [ -n "$REMOVE" ]; then
	[ ${#positional[@]} -eq 1 ] || usage 1
	TARGET="${positional[0]}"
else
	[ ${#positional[@]} -eq 2 ] || usage 1
	RUN_DIR="${positional[0]}"
	TARGET="${positional[1]}"
fi

case "$TARGET" in
	s3://*) ;;
	*) echo "Target must be an s3:// URL (e.g. s3://oats-runs)" >&2; usage 1;;
esac
[ -n "$ENDPOINT" ] || { echo "--endpoint is required" >&2; usage 1; }
[ -n "${AWS_ACCESS_KEY_ID:-}" ] && [ -n "${AWS_SECRET_ACCESS_KEY:-}" ] \
	|| die "AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY must be set"

command -v jq >/dev/null || die "jq is required"
command -v rclone >/dev/null || die "rclone is required"

# --- Publish -----------------------------------------------------------------

CFG=$(mktemp -d)
trap 'rm -rf "$CFG"' EXIT

# An on-the-fly S3 remote against the Garage endpoint, credentials from the
# AWS_* variables. The empty config file stops rclone announcing that it has
# none; the key never appears on a command line.
: > "$CFG/rclone.conf"
export RCLONE_CONFIG="$CFG/rclone.conf"
export RCLONE_S3_PROVIDER=Other
export RCLONE_S3_ENDPOINT="$ENDPOINT"
export RCLONE_S3_REGION=garage
export RCLONE_S3_ENV_AUTH=true
export RCLONE_S3_NO_CHECK_BUCKET=true

# :s3:bucket[/prefix] from s3://bucket[/prefix]
STORE=":s3:${TARGET#s3://}"

# A key with an empty, . or .. segment could resolve to a parent of the run,
# so only an exact stored run is accepted.
if [ -n "$REMOVE" ]; then
	case "/$REMOVE/" in
		*//*|*/./*|*/../*) die "Invalid run key: $REMOVE";;
	esac
	files=$(rclone lsf --files-only --max-depth 1 "$STORE/$REMOVE" 2>/dev/null || true)
	grep -qx run_manifest.json <<< "$files" || die "No run stored under $REMOVE"
	rclone purge "$STORE/$REMOVE"
	count=$(reindex)
	echo "Removed run $REMOVE from $TARGET"
	echo "Regenerated $TARGET/index.json ($count runs)"
	exit 0
fi

if $REINDEX; then
	listed=$(write_all_file_lists)
	echo "Rebuilt files.json for $listed runs"
	count=$(reindex)
	echo "Rebuilt $TARGET/index.json ($count runs)"
	exit 0
fi

RUN_KEY=$(run_key_of "$RUN_DIR")
write_filter "$RUN_DIR" > "$CFG/filter"
# --delete-excluded also trims anything a fuller earlier publish left behind.
rclone sync "$RUN_DIR" "$STORE/$RUN_KEY" --filter-from "$CFG/filter" --delete-excluded
files=$(write_file_list "$RUN_KEY")
count=$(reindex "$RUN_KEY")

echo "Published run $RUN_KEY to $TARGET/$RUN_KEY ($files files)"
echo "Regenerated $TARGET/index.json ($count runs)"
