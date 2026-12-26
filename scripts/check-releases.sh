#!/usr/bin/env bash
# Print a JSON array of build matrix entries for kernel versions that are
# missing one or more target profiles from configs/profiles.json in $GH_REPO.
#
# Checks BOTH:
#   1. All active (non-EOL) mainline, stable and longterm releases on kernel.org
#   2. Previously published GitHub releases in $GH_REPO (when INCLUDE_EXISTING=true)
#
# When a version has more missing profiles than MAX_PROFILES_PER_JOB (default 3),
# it is split into multiple batch entries so each CI job finishes well within
# GitHub Actions' 6-hour job timeout while keeping similar profiles together for
# per-job ccache reuse.
#
# Each element:
#   {version, moniker, source, tag, prerelease, latest, existing, batch, profiles, missing_profiles}
#
# Optional environment variables:
#   INCLUDE_EXISTING      true|false (default true) - inspect historical releases for missing profiles
#   PROFILES_FILTER       comma-separated profile IDs (default: all profiles in configs/profiles.json)
#   VERSIONS_FILTER       comma-separated kernel versions (default: all)
#   MAX_VERSIONS          max number of versions to emit; 0 = unlimited (default 0)
#   MAX_PROFILES_PER_JOB  max profiles per matrix job; 0 = unlimited (default 3)
#   MAX_JOBS              hard cap on matrix entries (GitHub Actions limit is 256; 0 = unlimited)
set -euo pipefail

repo_dir=$(realpath "$(dirname "$0")/..")
profiles_file=$repo_dir/configs/profiles.json
include_existing=${INCLUDE_EXISTING:-true}
profiles_filter=${PROFILES_FILTER:-}
versions_filter=${VERSIONS_FILTER:-}
max_versions=${MAX_VERSIONS:-0}
max_profiles_per_job=${MAX_PROFILES_PER_JOB:-3}
max_jobs=${MAX_JOBS:-256}

if [[ -z ${GH_REPO:-} ]]; then
  echo "GH_REPO must be set (e.g. owner/repo)" >&2
  exit 2
fi

for var_name in max_versions max_profiles_per_job max_jobs; do
  val=${!var_name}
  if [[ ! $val =~ ^[0-9]+$ ]]; then
    echo "$var_name must be a non-negative integer, got: $val" >&2
    exit 2
  fi
done

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

releases_json="$tmp_dir/releases.json"
gh_releases_file="$tmp_dir/gh_releases.json"

curl -fsSL --connect-timeout 30 --max-time 60 \
  --retry 5 --retry-delay 5 --retry-all-errors \
  -o "$releases_json" https://www.kernel.org/releases.json

# Fetch all releases (including assets and body) via REST API into a file
# (avoids ARG_MAX limits as the number of releases grows).
# Drafts and incomplete ("starter") assets are ignored so interrupted uploads
# never count as published.
attempt=1
while true; do
  if gh api --paginate "repos/$GH_REPO/releases?per_page=100" |
    jq -cs '
      (add // [])
      | map({
          tag_name,
          draft: (.draft // false),
          prerelease: (.prerelease // false),
          body: (.body // ""),
          assets: [(.assets // [])[] | select((.state // "uploaded") == "uploaded") | .name]
        })
    ' >"$gh_releases_file"; then
    break
  fi
  if (( attempt >= 5 )); then
    echo "Failed to fetch GitHub releases after $attempt attempts" >&2
    exit 1
  fi
  sleep $((attempt * 5))
  attempt=$((attempt + 1))
done

result=$(jq -c \
  --slurpfile all_profiles "$profiles_file" \
  --slurpfile gh_releases_wrap "$gh_releases_file" \
  --arg include_existing "$include_existing" \
  --arg profiles_filter "$profiles_filter" \
  --arg versions_filter "$versions_filter" \
  --argjson max_versions "$max_versions" \
  --argjson max_profiles_per_job "$max_profiles_per_job" '

  def csv_list($s):
    ($s | gsub("[[:space:]]"; "") | split(",") | map(select(length > 0)));

  def fallback_source($ver):
    if ($ver | contains("-rc")) then
      "https://git.kernel.org/torvalds/t/linux-" + $ver + ".tar.gz"
    else
      "https://cdn.kernel.org/pub/linux/kernel/v" + ($ver | split(".")[0]) + ".x/linux-" + $ver + ".tar.xz"
    end;

  def extract_source($body; $ver):
    ($body // "") as $b
    | if ($b | test("built from https?://[^\\s\\r\\n]+")) then
        ($b | capture("built from (?<u>https?://[^\\s\\r\\n]+)") | .u)
      else
        fallback_source($ver)
      end;

  def extract_moniker($body; $ver):
    ($body // "") as $b
    | if ($b | test("^Linux [^ ]+ \\([^)]+\\)")) then
        ($b | capture("^Linux [^ ]+ \\((?<m>[^)]+)\\)") | .m)
      else
        (if ($ver | contains("-rc")) then "mainline" else "longterm" end)
      end;

  def profile_present($assets; $p):
    ($p.id) as $id
    | (
        ($assets | any(test("^config-.*-" + $id + "$")))
        and (
          if $p.format == "deb" then
            ($assets | any(test("^linux-image-.*-" + $id + "_.*\\.deb$")))
          else
            ($assets | any(test("^kernel-.*_" + $id + "-.*\\.rpm$")))
          end
        )
      )
      or (
        ($p.legacy_match == true)
        and ($assets | any(test("^config-[0-9]+(\\.[0-9]+)+(-rc[0-9]+)?$")))
        and ($assets | any(test("^kernel-[0-9].*\\.x86_64\\.rpm$") and (test("\\.el[0-9]+\\.") | not)))
      );

  def chunk_list($list; $size):
    if $size <= 0 or ($list | length) <= $size then
      [$list]
    else
      [range(0; $list | length; $size) as $i | $list[$i : $i + $size]]
    end;

  ($all_profiles[0]) as $defs
  | ($gh_releases_wrap[0]) as $gh_releases
  | (csv_list($profiles_filter)) as $pfilter
  | (if ($pfilter | length) > 0 then
       [$defs[] | select(.id | IN($pfilter[]))]
     else
       $defs
     end) as $target_profiles

  | (csv_list($versions_filter)) as $vfilter

  | ($gh_releases
     | map(select(.draft | not))
     | map({
         key: .tag_name,
         value: {
           tag: .tag_name,
           prerelease: (.prerelease // false),
           body: (.body // ""),
           assets: (.assets // [])
         }
       })
     | from_entries) as $pub_map

  | (first(.releases[] | select(.moniker == "stable" and (.iseol | not))) | .version) as $newest_stable

  # 1. Active non-EOL kernel.org releases (priority 0 = built first).
  | ([.releases[]
      | select(.moniker == "mainline" or .moniker == "stable" or .moniker == "longterm")
      | select(.iseol | not)
      | ("v" + .version) as $tag
      | {
          version,
          moniker,
          source,
          tag: $tag,
          prerelease: (.version | contains("-rc")),
          latest: (.version == $newest_stable),
          existing: ($pub_map | has($tag)),
          priority: 0
        }] | unique_by(.version)) as $live

  | ([$live[].tag]) as $live_tags

  # 2. Historical published GitHub releases not in current kernel.org releases.json (priority 1).
  | (if $include_existing == "true" then
       [$gh_releases[]
        | select(.draft | not)
        | select(.tag_name | startswith("v"))
        | select(.tag_name | IN($live_tags[]) | not)
        | (.tag_name | ltrimstr("v")) as $ver
        | {
            version: $ver,
            moniker: extract_moniker(.body; $ver),
            source: extract_source(.body; $ver),
            tag: .tag_name,
            prerelease: (.prerelease // ($ver | contains("-rc"))),
            latest: false,
            existing: true,
            priority: 1
          }]
     else
       []
     end) as $hist

  | ($live + $hist)
  | (if ($vfilter | length) > 0 then
       map(select(.version | IN($vfilter[])))
     else
       .
     end)
  | map(
      ($pub_map[.tag].assets // []) as $assets
      | ([$target_profiles[] | select(profile_present($assets; .) | not) | .id]) as $missing
      | select(($missing | length) > 0)
      | {
          version,
          moniker,
          source,
          tag,
          prerelease,
          latest,
          existing,
          priority,
          missing_profiles: $missing
        }
    )
  | sort_by(.priority, (if .existing then 1 else 0 end))
  | map(del(.priority))
  | (if $max_versions > 0 then .[:$max_versions] else . end)
  | map(
      . as $item
      | chunk_list($item.missing_profiles; $max_profiles_per_job) as $batches
      | ($batches | length) as $total
      | range(0; $total) as $idx
      | ($batches[$idx]) as $chunk
      | {
          version: $item.version,
          moniker: $item.moniker,
          source: $item.source,
          tag: $item.tag,
          prerelease: $item.prerelease,
          latest: $item.latest,
          existing: $item.existing,
          batch: "\($idx + 1)/\($total)",
          profiles: ($chunk | join(",")),
          missing_profiles: $chunk
        }
    )
' "$releases_json")

total_jobs=$(jq length <<<"$result")
if (( max_jobs > 0 && total_jobs > max_jobs )); then
  echo "WARNING: truncating matrix from $total_jobs to $max_jobs jobs (GitHub Actions limit); remaining jobs will run next cycle" >&2
  result=$(jq -c --argjson max "$max_jobs" '.[:$max]' <<<"$result")
fi

printf '%s\n' "$result"
