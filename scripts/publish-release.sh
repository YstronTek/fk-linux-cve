#!/usr/bin/env bash
# Publish or incrementally update a GitHub release with the packages built for
# one profile, preserving existing assets and regenerating authoritative
# SHA256SUMS + release notes from the release's uploaded assets.
#
# Usage:
#   publish-release.sh <tag> <version> <moniker> <source> <prerelease> <latest> <profile> <out-dir>
#   publish-release.sh --reconcile <tag> <version> <moniker> <source>
set -euo pipefail

if [[ -z ${GH_REPO:-} ]]; then
  echo "GH_REPO must be set" >&2
  exit 2
fi

mode="publish"
if [[ ${1:-} == "--reconcile" ]]; then
  mode="reconcile"
  shift
  if [[ $# -ne 4 ]]; then
    echo "usage: $0 --reconcile <tag> <version> <moniker> <source>" >&2
    exit 2
  fi
  tag=$1
  version=$2
  moniker=$3
  source_url=$4
else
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
fi

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

retry() {
  local max_attempts=5
  local attempt=1
  local delay=5
  while true; do
    if "$@"; then
      return 0
    fi
    if (( attempt >= max_attempts )); then
      echo "Command failed after $attempt attempts: $*" >&2
      return 1
    fi
    echo "WARNING: attempt $attempt/$max_attempts failed for '$*'; retrying in ${delay}s..." >&2
    sleep "$delay"
    delay=$((delay * 2))
    attempt=$((attempt + 1))
  done
}

release_is_published() {
  gh api "repos/$GH_REPO/releases/tags/$tag" --jq '.draft' 2>/dev/null | grep -qx 'false'
}

delete_asset_by_name() {
  local asset_name=$1
  local ids
  ids=$(gh api "repos/$GH_REPO/releases/tags/$tag" 2>/dev/null |
    jq -r --arg name "$asset_name" '.assets[] | select(.name == $name) | .id' || true)
  local id
  while IFS= read -r id; do
    [[ -n $id ]] || continue
    gh api -X DELETE "repos/$GH_REPO/releases/assets/$id" >/dev/null 2>&1 || true
  done <<<"$ids"
}

upload_asset_safe() {
  local filepath=$1
  local filename
  filename=$(basename "$filepath")
  local max_attempts=5
  local attempt=1
  local delay=5

  while true; do
    if gh release upload "$tag" "$filepath" --clobber; then
      return 0
    fi
    if (( attempt >= max_attempts )); then
      echo "Failed to upload asset '$filename' to $tag after $attempt attempts" >&2
      return 1
    fi
    echo "WARNING: upload attempt $attempt/$max_attempts failed for '$filename'; cleaning stale/starter asset and retrying in ${delay}s..." >&2
    delete_asset_by_name "$filename"
    sleep "$delay"
    delay=$((delay * 2))
    attempt=$((attempt + 1))
  done
}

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

refresh_checksums_and_notes() {
  local local_sums=${1:-}
  local rel_json="$tmp_dir/release.json"
  local api_sums="$tmp_dir/api.SHA256SUMS"
  local old_sums="$tmp_dir/old.SHA256SUMS"
  local fallback_sums="$tmp_dir/fallback.SHA256SUMS"
  local merged_sums="$tmp_dir/SHA256SUMS"
  local notes_file="$tmp_dir/notes.md"

  retry gh api "repos/$GH_REPO/releases/tags/$tag" >"$rel_json"

  # Prefer GitHub's authoritative per-asset SHA-256 digests so SHA256SUMS is
  # always complete and self-healing even under concurrent profile publishing.
  jq -r '
    .assets[]
    | select((.state // "uploaded") == "uploaded" and .name != "SHA256SUMS")
    | select((.digest // "") | startswith("sha256:"))
    | "\(.digest | ltrimstr("sha256:"))  \(.name)"
  ' "$rel_json" >"$api_sums"

  local missing_digest_names
  missing_digest_names=$(jq -r '
    .assets[]
    | select((.state // "uploaded") == "uploaded" and .name != "SHA256SUMS")
    | select(((.digest // "") | startswith("sha256:")) | not)
    | .name
  ' "$rel_json")

  if [[ -n $missing_digest_names ]]; then
    : >"$fallback_sums"
    rm -f "$old_sums"
    if gh release download "$tag" -p SHA256SUMS -O "$old_sums" --clobber 2>/dev/null; then
      cat "$old_sums" >>"$fallback_sums"
    fi
    if [[ -n $local_sums && -f $local_sums ]]; then
      cat "$local_sums" >>"$fallback_sums"
    fi

    awk '
      FNR == NR {
        want[$0] = 1
        next
      }
      NF >= 2 && ($2 in want) {
        found[$2] = $0
      }
      END {
        for (k in found) print found[k]
      }
    ' <(printf '%s\n' "$missing_digest_names") "$fallback_sums" >>"$api_sums"
  fi

  LC_ALL=C sort -k2,2 -u "$api_sums" >"$merged_sums"

  if [[ ! -s $merged_sums ]]; then
    echo "WARNING: no uploaded assets found on $tag; skipping SHA256SUMS/notes refresh" >&2
    return 0
  fi

  upload_asset_safe "$merged_sums"

  local configs_list
  configs_list=$(jq -r '
    [.assets[]
      | select((.state // "uploaded") == "uploaded")
      | .name
      | select(startswith("config-"))]
    | sort | .[]
  ' "$rel_json")

  write_notes "$merged_sums" "$configs_list" "$notes_file"
  retry gh release edit "$tag" --notes-file "$notes_file"
}

if [[ $mode == "reconcile" ]]; then
  if ! release_is_published; then
    echo "No published release for $tag; skipping reconcile"
    exit 0
  fi
  refresh_checksums_and_notes
  echo "Reconciled SHA256SUMS and release notes for $tag"
  exit 0
fi

# Collect profile build artifacts (excluding SHA256SUMS, which is generated
# authoritatively after all profile assets are uploaded).
upload_files=()
for f in "$out_dir"/*; do
  [[ -f $f ]] || continue
  [[ $(basename "$f") == "SHA256SUMS" ]] && continue
  upload_files+=("$f")
done

if (( ${#upload_files[@]} == 0 )); then
  echo "no build artifacts found in $out_dir for profile '$profile'" >&2
  exit 1
fi

# Ensure a published release exists for $tag (race-safe when parallel batches
# finish their first profile simultaneously).
if ! release_is_published; then
  # Best-effort cleanup of leftover drafts from interrupted runs.
  draft_ids=$(gh api --paginate "repos/$GH_REPO/releases?per_page=100" 2>/dev/null |
    jq -r --arg tag "$tag" '.[] | select(.draft and .tag_name == $tag) | .id' || true)
  while IFS= read -r id; do
    [[ -n $id ]] && gh api -X DELETE "repos/$GH_REPO/releases/$id" >/dev/null 2>&1 || true
  done <<<"$draft_ids"

  configs_list=$(cd "$out_dir" && ls -1 config-* 2>/dev/null | LC_ALL=C sort || true)
  write_notes "$out_dir/SHA256SUMS" "$configs_list" "$tmp_dir/init-notes.md"

  flags=(--latest="$latest")
  if [[ $prerelease == true ]]; then
    flags+=(--prerelease)
  fi

  created=0
  for attempt in 1 2 3; do
    if gh release create "$tag" \
      --target "${GITHUB_SHA:-HEAD}" \
      --title "Linux $version ($moniker)" \
      --notes-file "$tmp_dir/init-notes.md" \
      "${flags[@]}"; then
      created=1
      echo "Created release $tag"
      break
    fi
    if release_is_published; then
      created=1
      echo "Release $tag was created concurrently; continuing with upload"
      break
    fi
    echo "WARNING: gh release create attempt $attempt failed for $tag; retrying..." >&2
    sleep $((attempt * 5))
  done

  if (( ! created )); then
    echo "Failed to create or locate published release $tag" >&2
    exit 1
  fi
fi

for f in "${upload_files[@]}"; do
  upload_asset_safe "$f"
done

refresh_checksums_and_notes "$out_dir/SHA256SUMS"
echo "Published profile '$profile' to release $tag"
