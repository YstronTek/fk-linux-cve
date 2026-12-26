#!/usr/bin/env bash
# Build binary kernel packages (.deb or .rpm) for one kernel.org release and
# one distro config profile from configs/profiles.json.
#
# Usage: build-kernel.sh <version> <source-url> <out-dir> [profile]
#
# Writes *.deb or *.rpm, config-<kernelrelease> and SHA256SUMS to <out-dir>.
# Optional environment variables:
#   CACHE_DIR         persistent cache dir (tarballs/, configs/, ccache/)
#   CCACHE_MAXSIZE    ccache size limit (default 50G)
#   USE_CCACHE        set to 0 to disable ccache (default 1)
#   BASE_CONFIG_URL   override base kernel config URL
#   WORK_DIR          scratch build directory
#   BUILD_JOBS        override parallel make job count (default: cgroup-aware nproc)
set -euo pipefail

if [[ $# -lt 3 || $# -gt 4 ]]; then
  echo "usage: $0 <version> <source-url> <out-dir> [profile]" >&2
  exit 2
fi

version=$1
source_url=$2
out_dir=$(realpath -m "$3")
profile=${4:-fedora}

repo_dir=$(realpath "$(dirname "$0")/..")
profiles_file=$repo_dir/configs/profiles.json
cache_dir=${CACHE_DIR:-}
work_dir=${WORK_DIR:-${RUNNER_TEMP:-/tmp}/kernel-build-${version}-${profile}}
src_dir=$work_dir/linux

curl_tarball_opts=(
  -fL
  --connect-timeout 30
  --max-time 600
  --retry 5
  --retry-delay 5
  --retry-all-errors
)

detect_jobs() {
  if [[ -n ${BUILD_JOBS:-} && ${BUILD_JOBS} =~ ^[1-9][0-9]*$ ]]; then
    echo "$BUILD_JOBS"
    return
  fi

  local host_cpus quota_cpus=""
  host_cpus=$(nproc)

  if [[ -r /sys/fs/cgroup/cpu.max ]]; then
    local quota period
    read -r quota period </sys/fs/cgroup/cpu.max || true
    if [[ ${quota:-} =~ ^[0-9]+$ && ${period:-} =~ ^[1-9][0-9]*$ && $quota -gt 0 ]]; then
      quota_cpus=$(( (quota + period - 1) / period ))
    fi
  elif [[ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us && -r /sys/fs/cgroup/cpu/cpu.cfs_period_us ]]; then
    local quota period
    read -r quota </sys/fs/cgroup/cpu/cpu.cfs_quota_us || true
    read -r period </sys/fs/cgroup/cpu/cpu.cfs_period_us || true
    if [[ ${quota:-} =~ ^[0-9]+$ && ${period:-} =~ ^[1-9][0-9]*$ && $quota -gt 0 ]]; then
      quota_cpus=$(( (quota + period - 1) / period ))
    fi
  fi

  if [[ -n $quota_cpus && $quota_cpus -lt $host_cpus ]]; then
    echo $(( quota_cpus < 1 ? 1 : quota_cpus ))
  else
    echo "$host_cpus"
  fi
}

download_tarball_to() {
  local dest=$1
  local tmp="${dest}.tmp.$$"
  if ! curl "${curl_tarball_opts[@]}" -o "$tmp" "$source_url"; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$dest"
}

entry=$(jq -ce --arg id "$profile" '.[] | select(.id == $id)' "$profiles_file") || {
  echo "unknown profile: $profile" >&2
  exit 2
}

format=$(jq -r '.format' <<<"$entry")
dist=$(jq -r '.dist' <<<"$entry")
rpm_payload=$(jq -r '.rpm_payload' <<<"$entry")
legacy_sbin=$(jq -r '.legacy_sbin' <<<"$entry")
profile_fragment=$(jq -r '.fragment' <<<"$entry")

rm -rf "$work_dir" "$HOME/rpmbuild"
mkdir -p "$src_dir" "$out_dir"

tarball_name=${source_url##*/}
if [[ -n $cache_dir ]]; then
  mkdir -p "$cache_dir/tarballs"
  cached_tarball="$cache_dir/tarballs/$tarball_name"
  lock_file="$cache_dir/tarballs/${tarball_name}.lock"
  exec 8>"$lock_file"
  flock 8
  if [[ ! -s $cached_tarball ]]; then
    echo "Downloading linux $version from $source_url into cache"
    download_tarball_to "$cached_tarball"
  else
    echo "Using cached tarball $cached_tarball"
  fi
  flock -u 8

  if ! tar -xf "$cached_tarball" -C "$src_dir" --strip-components=1; then
    echo "WARNING: cached tarball $cached_tarball failed to extract; re-downloading" >&2
    rm -rf "$src_dir"
    mkdir -p "$src_dir"
    exec 8>"$lock_file"
    flock 8
    rm -f "$cached_tarball"
    download_tarball_to "$cached_tarball"
    flock -u 8
    tar -xf "$cached_tarball" -C "$src_dir" --strip-components=1
  fi
else
  echo "Downloading linux $version from $source_url"
  tarball="$work_dir/$tarball_name"
  download_tarball_to "$tarball"
  tar -xf "$tarball" -C "$src_dir" --strip-components=1
  rm -f "$tarball"
fi

cd "$src_dir"

# Configure ccache via PATH symlinks so make, rpmbuild and dpkg-buildpackage
# all use ccache transparently.
if [[ ${USE_CCACHE:-1} != 0 ]] && command -v ccache >/dev/null 2>&1; then
  if [[ -n $cache_dir ]]; then
    export CCACHE_DIR=${CCACHE_DIR:-$cache_dir/ccache}
    mkdir -p "$CCACHE_DIR"
  fi
  export CCACHE_MAXSIZE=${CCACHE_MAXSIZE:-50G}
  export CCACHE_COMPRESS=${CCACHE_COMPRESS:-1}
  export CCACHE_BASEDIR="$src_dir"
  export CCACHE_NOHASHDIR=1
  export CCACHE_SLOPPINESS="file_macro,time_macros,include_file_mtime,include_file_ctime,random_seed"
  export KBUILD_BUILD_TIMESTAMP=${KBUILD_BUILD_TIMESTAMP:-"1970-01-01"}
  if [[ -d /usr/lib/ccache ]]; then
    export PATH="/usr/lib/ccache:$PATH"
  fi
fi

echo "Configuring linux $version for profile '$profile'"
bash "$repo_dir/scripts/resolve-config.sh" "$profile" .config

localver_frag="$work_dir/localversion.config"
printf 'CONFIG_LOCALVERSION="-%s"\n' "$profile" >"$localver_frag"

fragments=("$repo_dir/configs/fragment.config")
if [[ -n $profile_fragment ]]; then
  fragments+=("$repo_dir/$profile_fragment")
fi
fragments+=("$localver_frag")

scripts/kconfig/merge_config.sh -m .config "${fragments[@]}"
make olddefconfig

krelease=$(make -s kernelrelease)
if [[ $krelease != *"-${profile}" ]]; then
  echo "expected kernelrelease ending with -${profile}, got: $krelease" >&2
  exit 1
fi
echo "Kernel release: $krelease"

export KBUILD_BUILD_VERSION=1
jobs=$(detect_jobs)
echo "Build parallelism: $jobs (nproc=$(nproc))"

case "$format" in
  deb)
    deb_pkgver="${krelease//-/.}-1"
    make -j"$jobs" KDEB_PKGVERSION="$deb_pkgver" bindeb-pkg
    cp "$work_dir"/*.deb "$out_dir"/
    ;;
  rpm)
    # --nodeps: the RPM database on Debian is empty, so BuildRequires never match.
    # --build-in-place --buildroot: rpm >= 4.20 runs %install in a per-package
    # subdirectory; older kernel specs (e.g. 5.10) use paths relative to srctree.
    rpmopts="--nodeps --build-in-place --buildroot=$work_dir/rpmroot"
    if [[ -n $dist ]]; then
      rpmopts+=" --define 'dist $dist'"
      # Ensure Release includes %{?dist} on older kernel specs (5.10 - 6.18) so
      # all subpackages (kernel, kernel-devel, kernel-headers) get the dist tag.
      for spec_src in scripts/package/kernel.spec scripts/package/mkspec; do
        [[ -f $spec_src ]] || continue
        sed -i -E '/^[[:space:]]*Release:/ { /%\{\?dist\}/! s/[[:space:]]*$/%{?dist}/ }' "$spec_src"
      done
    fi
    if [[ -n $rpm_payload ]]; then
      # Bind T0 auto-threading to a bounded thread count (<=8) to speed up xz
      # packaging without risking OOM on high-core-count runners.
      xz_threads=$(( jobs > 8 ? 8 : jobs ))
      resolved_payload=${rpm_payload/T0./T${xz_threads}.}
      rpmopts+=" --define '_binary_payload $resolved_payload' --define '_source_payload $resolved_payload'"
    fi
    if [[ $legacy_sbin == "true" ]]; then
      # EL7/EL8 hosts keep these tools under sbin, not where upstream scriptlets
      # hardcode them (/usr/bin/kernel-install, ...): resolve via scriptlet PATH
      # (/sbin:/bin:/usr/sbin:/usr/bin), falling back to the original path.
      tools='kernel-install|depmod|installkernel|new-kernel-pkg|update-bootloader'
      for spec_src in scripts/package/kernel.spec scripts/package/mkspec; do
        [[ -f $spec_src ]] || continue
        esc=''
        [[ $spec_src == */mkspec ]] && esc='\\'
        sed -i -E 's#(/usr)?/s?bin/('"$tools"')\b#'"$esc"'$(command -v \2 || echo &)#g' "$spec_src"
      done
    fi

    make -j"$jobs" binrpm-pkg RPMOPTS="$rpmopts"

    # RPM output dir: <srctree>/rpmbuild since 6.x, ~/rpmbuild on older trees.
    for rpm_dir in "$src_dir/rpmbuild/RPMS" "$HOME/rpmbuild/RPMS"; do
      if [[ -d $rpm_dir ]]; then
        find "$rpm_dir" -name '*.rpm' -exec cp -t "$out_dir" {} +
        rm -rf "$rpm_dir"
      fi
    done
    ;;
  *)
    echo "unsupported format '$format' for profile '$profile'" >&2
    exit 1
    ;;
esac

cp .config "$out_dir/config-$krelease"

if [[ ${USE_CCACHE:-1} != 0 ]] && command -v ccache >/dev/null 2>&1; then
  echo "=== ccache stats ==="
  ccache -s || true
fi

cd "$out_dir"
if [[ $format == "deb" ]]; then
  compgen -G "linux-image-*-${profile}_*.deb" >/dev/null || { echo "no .deb produced for $profile" >&2; exit 1; }
  sha256sum -- *.deb "config-$krelease" >SHA256SUMS
else
  compgen -G "kernel-*_${profile}-*.rpm" >/dev/null || { echo "no .rpm produced for $profile" >&2; exit 1; }
  sha256sum -- *.rpm "config-$krelease" >SHA256SUMS
fi
cat SHA256SUMS
