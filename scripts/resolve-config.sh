#!/usr/bin/env bash
# Resolve and fetch the base kernel .config for a profile defined in
# configs/profiles.json, caching remote configs under $CACHE_DIR/configs.
#
# Usage: resolve-config.sh <profile> <dest-config-file>
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <profile> <dest-config-file>" >&2
  exit 2
fi

profile=$1
dest=$2
repo_dir=$(realpath "$(dirname "$0")/..")
profiles_file=$repo_dir/configs/profiles.json
cache_dir=${CACHE_DIR:-}
ttl=${CONFIG_CACHE_TTL:-86400}

curl_opts=(
  -fsSL
  --connect-timeout 30
  --max-time 120
  --retry 5
  --retry-delay 5
  --retry-all-errors
)

validate_config() {
  local f=$1
  [[ -s $f ]] && grep -qE '^CONFIG_[A-Za-z0-9_]+=' "$f"
}

if [[ -n ${BASE_CONFIG_URL:-} ]]; then
  echo "Downloading override base config from $BASE_CONFIG_URL"
  tmp=$(mktemp)
  trap 'rm -f "$tmp"' EXIT
  curl "${curl_opts[@]}" -o "$tmp" "$BASE_CONFIG_URL"
  validate_config "$tmp" || { echo "invalid config from $BASE_CONFIG_URL" >&2; exit 1; }
  cp "$tmp" "$dest"
  exit 0
fi

entry=$(jq -ce --arg id "$profile" '.[] | select(.id == $id)' "$profiles_file") || {
  echo "unknown profile: $profile" >&2
  exit 2
}

config_type=$(jq -r '.config_type' <<<"$entry")
config_source=$(jq -r '.config_source' <<<"$entry")
mapfile -t fallback_urls < <(jq -r '(.config_fallback_urls // [])[]' <<<"$entry")

fetch_url_to() {
  local url=$1
  local target=$2
  echo "Fetching $profile base config from $url"
  if ! curl "${curl_opts[@]}" -o "$target" "$url"; then
    rm -f "$target"
    return 1
  fi
  if ! validate_config "$target"; then
    echo "downloaded config from $url is invalid" >&2
    rm -f "$target"
    return 1
  fi
  return 0
}

fetch_remote_to() {
  local target=$1
  local tmp="${target}.tmp.$$"
  case "$config_type" in
    url)
      local urls=("$config_source" "${fallback_urls[@]}")
      local ok=0
      local url
      for url in "${urls[@]}"; do
        [[ -n $url ]] || continue
        if fetch_url_to "$url" "$tmp"; then
          ok=1
          break
        fi
        echo "WARNING: failed to fetch $profile base config from $url" >&2
      done
      if (( ! ok )); then
        rm -f "$tmp"
        return 1
      fi
      ;;
    elrepo)
      local api_url="https://api.github.com/repos/elrepo/kernel/contents/$config_source"
      local curl_auth=()
      if [[ -n ${GH_TOKEN:-} ]]; then
        curl_auth=(-H "Authorization: Bearer $GH_TOKEN")
      fi
      echo "Resolving $profile base config from $api_url"
      local listing download_url
      if ! listing=$(curl "${curl_opts[@]}" -H "Accept: application/vnd.github+json" "${curl_auth[@]}" "$api_url"); then
        rm -f "$tmp"
        return 1
      fi
      download_url=$(jq -r '
        [.[] | select(.type == "file" and (.name | test("^config-.*-x86_64$"))) | "\(.name)\t\(.download_url)"]
        | .[]
      ' <<<"$listing" | sort -V | tail -n1 | cut -f2)
      if [[ -z $download_url ]]; then
        echo "failed to find x86_64 config in elrepo/kernel/$config_source" >&2
        rm -f "$tmp"
        return 1
      fi
      if ! fetch_url_to "$download_url" "$tmp"; then
        rm -f "$tmp"
        return 1
      fi
      ;;
    *)
      echo "unsupported remote config_type: $config_type" >&2
      rm -f "$tmp"
      return 1
      ;;
  esac

  mv -f "$tmp" "$target"
}

if [[ $config_type == "debian-pkg" ]]; then
  cfg_xz=$(find /usr/src -maxdepth 2 -path "/usr/src/linux-config-*/$config_source" 2>/dev/null | sort -V | tail -n1 || true)
  if [[ -z $cfg_xz ]]; then
    echo "Debian kernel config not found (/usr/src/linux-config-*/$config_source). Run scripts/install-build-deps.sh first." >&2
    exit 1
  fi
  echo "Using Debian base config $cfg_xz"
  tmp=$(mktemp)
  trap 'rm -f "$tmp"' EXIT
  xz -dc "$cfg_xz" >"$tmp"
  validate_config "$tmp" || { echo "invalid Debian config $cfg_xz" >&2; exit 1; }
  cp "$tmp" "$dest"
  exit 0
fi

if [[ -n $cache_dir ]]; then
  mkdir -p "$cache_dir/configs"
  cached="$cache_dir/configs/${profile}.config"
  lock="$cache_dir/configs/${profile}.lock"
  exec 9>"$lock"
  flock 9
  need_fetch=1
  if validate_config "$cached"; then
    now=$(date +%s)
    mtime=$(stat -c %Y "$cached")
    if (( now - mtime < ttl )); then
      need_fetch=0
      echo "Using cached base config $cached"
    fi
  fi
  if (( need_fetch )); then
    if ! fetch_remote_to "$cached"; then
      if validate_config "$cached"; then
        echo "WARNING: refresh failed for $profile; falling back to stale cached config $cached" >&2
      else
        flock -u 9
        exit 1
      fi
    fi
  fi
  cp "$cached" "$dest"
  flock -u 9
else
  tmp=$(mktemp)
  trap 'rm -f "$tmp"' EXIT
  fetch_remote_to "$tmp"
  cp "$tmp" "$dest"
fi
