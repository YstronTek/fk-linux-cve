#!/usr/bin/env bash
# Publish or incrementally update a GitHub release with the packages built for
# one profile, preserving existing assets and merging SHA256SUMS.
#
# Usage:
#   publish-release.sh <tag> <version> <moniker> <source> <prerelease> <latest> <profile> <out-dir>
set -euo pipefail

if [[ $# -ne 8 ]]; then
  echo "usage: $0 <tag> <version> <moniker> <source> <prerelease> <latest> <profile> <out-dir>" >&2
  exit 2
fi

tag=$1
version=$2
moniker=$3
source_url=$4
prerelease=$5
latest=$6
profile=$7
out_dir=$(realpath "$8")

if [[ -z ${GH_REPO:-} ]]; then
  echo "GH_REPO must be set" >&2
  exit 2
fi

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

write_notes() {
  local sums_file=$1
  local configs_list=$2
  local notes_file=$3
  {
    echo "Linux $version ($moniker), built from $source_url"
    echo
    echo "Included kernel configs (merged with \`configs/fragment.config\`):"
    while IFS= read -r cfg; do
      [[ -n $cfg ]] && echo "- \`$cfg\`"
    done <<<"$configs_list"
    echo
    echo '```'
    cat "$sums_file"
    echo '```'
  } >"$notes_file"
}

# Check if a published (non-draft) release already exists for this tag.
release_exists=0
if gh api "repos/$GH_REPO/releases/tags/$tag" --jq '.draft' 2>/dev/null | grep -qx 'false'; then
  release_exists=1
fi

if (( ! release_exists )); then
  # Drop leftover drafts from interrupted runs of this tag before creating.
  gh api --paginate "repos/$GH_REPO/releases?per_page=100" \
    --jq ".[] | select(.draft and .tag_name == \"$tag\") | .id" |
    while IFS= read -r id; do
      [[ -n $id ]] && gh api -X DELETE "repos/$GH_REPO/releases/$id"
    done

  configs_list=$(cd "$out_dir" && ls -1 config-* 2>/dev/null | LC_ALL=C sort || true)
  write_notes "$out_dir/SHA256SUMS" "$configs_list" "$tmp_dir/notes.md"

  flags=(--latest="$latest")
  if [[ $prerelease == true ]]; then
    flags+=(--prerelease)
  fi

  gh release create "$tag" "$out_dir"/* \
    --target "${GITHUB_SHA:-HEAD}" \
    --title "Linux $version ($moniker)" \
    --notes-file "$tmp_dir/notes.md" \
    "${flags[@]}"
  echo "Created release $tag with profile '$profile'"
  exit 0
fi

# Existing release: upload newly built artifacts (excluding SHA256SUMS first),
# then merge SHA256SUMS and refresh release notes.
upload_files=()
for f in "$out_dir"/*; do
  [[ $(basename "$f") == "SHA256SUMS" ]] && continue
  upload_files+=("$f")
done

if (( ${#upload_files[@]} == 0 )); then
  echo "no build artifacts found in $out_dir for profile '$profile'" >&2
  exit 1
fi

gh release upload "$tag" "${upload_files[@]}" --clobber

old_sums="$tmp_dir/old.SHA256SUMS"
merged_sums="$tmp_dir/SHA256SUMS"
: >"$old_sums"
gh release download "$tag" -p SHA256SUMS -O "$old_sums" 2>/dev/null || true

# Merge existing + new SHA256SUMS: replace entries for newly uploaded files,
# keep all other existing entries intact.
awk '
  FNR == NR {
    new_line[$2] = $0
    next
  }
  NF >= 2 && !($2 in new_line) {
    print $0
  }
  END {
    for (k in new_line) print new_line[k]
  }
' "$out_dir/SHA256SUMS" "$old_sums" | LC_ALL=C sort -k2,2 >"$merged_sums"

gh release upload "$tag" "$merged_sums" --clobber

configs_list=$(gh api "repos/$GH_REPO/releases/tags/$tag" \
  --jq '[.assets[].name | select(startswith("config-"))] | sort | .[]')
write_notes "$merged_sums" "$configs_list" "$tmp_dir/notes.md"
gh release edit "$tag" --notes-file "$tmp_dir/notes.md"

echo "Updated release $tag with profile '$profile'"
