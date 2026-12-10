#!/bin/sh
# Run from the checkout root. Xcode and the release CLI must use the same
# source of build numbers, including on Macs without Bun in Xcode's PATH.
set -eu
fail() { echo "error: $*" >&2; exit 1; }

[ "$(git rev-parse --is-shallow-repository)" = false ] || fail "Mac distribution requires full Git history"
head=$(git rev-parse HEAD)
base=$(git merge-base "$head" refs/remotes/origin/kolmogor) ||
    fail "Cannot resolve Mac release history. Fetch origin/kolmogor and its full history."
if [ "${1:-}" = --merged ] && [ "$head" != "$base" ]; then
    fail "Alpha tags require a commit merged into origin/kolmogor"
fi

# Read both values from the committed common ancestor. Local edits and
# feature commits that will be squashed cannot reserve future builds.
config=$(git show "$base:Config/Version.xcconfig")
setting() {
    printf '%s\n' "$config" | awk -F= -v name="$1" '
        { sub(/\/\/.*/, ""); gsub(/[[:space:]]/, "", $1) }
        $1 == name {
            if (NF != 2 || ++seen != 1) exit 1
            sub(/^[[:space:]]+/, "", $2); sub(/[[:space:]]+$/, "", $2)
            print $2
        }
        END { if (seen != 1) exit 1 }
    ' || fail "Expected one $1 in the committed version config"
}
anchor=$(setting COMPUTA_ALPHA_BUILD_ANCHOR)
baseline=$(setting CURRENT_PROJECT_VERSION)
printf '%s\n' "$anchor" | grep -Eq '^[0-9a-f]{40}$' || fail "Invalid alpha build anchor"
printf '%s\n' "$baseline" | grep -Eq '^[1-9][0-9]{0,3}$' || fail "Invalid Mac build baseline"
git merge-base --is-ancestor "$anchor" "$base" || fail "Source is outside release history"
count=$(git rev-list --count "$anchor..$base")
build=$((baseline + count))
[ "$build" -le 9999 ] || fail "Alpha build exceeds the Apple build number range"
printf '%s\n' "$build"
