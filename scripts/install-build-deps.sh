#!/usr/bin/env bash
# Install kernel build + packaging dependencies on Debian (run as root).
# When CACHE_DIR is set (e.g. /cache mounted from the self-hosted runner),
# APT package archives and lists are cached across builds under a lock.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

cache_dir=${CACHE_DIR:-}
apt_opts=(
  -o Acquire::Retries=5
  -o Acquire::http::Timeout=30
  -o Acquire::https::Timeout=30
)

run_apt() {
  local attempt=1
  while true; do
    if apt-get "${apt_opts[@]}" update --error-on=any; then
      local extra_pkgs=()
      local debian_cfg_pkg
      debian_cfg_pkg=$(apt-cache pkgnames linux-config- | grep -E '^linux-config-[0-9]' | sort -V | tail -n1 || true)
      if [[ -n $debian_cfg_pkg ]]; then
        extra_pkgs+=("$debian_cfg_pkg")
      fi

      if apt-get "${apt_opts[@]}" install -y --no-install-recommends \
        bc bison build-essential ca-certificates ccache cpio curl debhelper \
        dpkg-dev fakeroot flex gh jq kmod libdw-dev libelf-dev libssl-dev \
        openssl python3 rpm rsync xz-utils zstd "${extra_pkgs[@]}"; then
        return 0
      fi
    fi

    if (( attempt >= 3 )); then
      echo "apt-get failed after $attempt attempts" >&2
      return 1
    fi
    echo "apt-get attempt $attempt failed; retrying in $((attempt * 5))s..." >&2
    sleep $((attempt * 5))
    attempt=$((attempt + 1))
  done
}

if [[ -n $cache_dir ]]; then
  mkdir -p "$cache_dir/apt/archives/partial" "$cache_dir/apt/lists/partial" \
    "$cache_dir/ccache" "$cache_dir/tarballs" "$cache_dir/configs"
  rm -f /etc/apt/apt.conf.d/docker-clean
  cat >/etc/apt/apt.conf.d/99-fk-cache.conf <<EOF
Dir::Cache::archives "$cache_dir/apt/archives";
Dir::State::lists "$cache_dir/apt/lists";
APT::Keep-Downloaded-Packages "true";
Binary::apt::APT::Keep-Downloaded-Packages "true";
EOF
  exec 9>"$cache_dir/apt.lock"
  flock 9
  run_apt
  flock -u 9
else
  run_apt
fi
