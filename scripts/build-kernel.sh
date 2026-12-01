#!/usr/bin/env bash
# Build .deb and .rpm binary packages for one kernel.org release.
#
# Usage: build-kernel.sh <version> <source-url> <out-dir>
#
# Config: Fedora rawhide's x86_64 kernel config ($BASE_CONFIG_URL) +
# configs/fragment.config; symbols missing from the base get defaults.
# Writes *.deb, *.rpm, config-<kernelrelease> and SHA256SUMS to <out-dir>.
# Scratch tree: $WORK_DIR (default $RUNNER_TEMP/kernel-build or /tmp/...).
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $0 <version> <source-url> <out-dir>" >&2
  exit 2
fi
version=$1
source_url=$2
out_dir=$(realpath -m "$3")
repo_dir=$(realpath "$(dirname "$0")/..")
work_dir=${WORK_DIR:-${RUNNER_TEMP:-/tmp}/kernel-build}
src_dir=$work_dir/linux
base_config_url=${BASE_CONFIG_URL:-https://src.fedoraproject.org/rpms/kernel/raw/rawhide/f/kernel-x86_64-fedora.config}

rm -rf "$work_dir" "$HOME/rpmbuild"
mkdir -p "$src_dir" "$out_dir"

echo "Downloading linux $version from $source_url"
tarball=$work_dir/${source_url##*/}
curl -fL --retry 3 -o "$tarball" "$source_url"
tar -xf "$tarball" -C "$src_dir" --strip-components=1
rm -f "$tarball"
cd "$src_dir"

echo "Configuring from $base_config_url"
curl -fsSL --retry 3 -o .config "$base_config_url"
scripts/kconfig/merge_config.sh -m .config "$repo_dir/configs/fragment.config"
make olddefconfig
krelease=$(make -s kernelrelease)

jobs=$(nproc)
# Debian packages land in the parent directory ($work_dir).
make -j"$jobs" bindeb-pkg
# --nodeps: the RPM database on Debian is empty, so BuildRequires never match.
# --build-in-place --buildroot: rpm >= 4.20 runs %install in a per-package
# subdirectory; older kernel specs (e.g. 5.10) use paths relative to srctree.
rpmopts="--nodeps --build-in-place --buildroot=$work_dir/rpmroot"
# RPM output dir: <srctree>/rpmbuild since 6.x, ~/rpmbuild on older trees.
rpm_dirs=("$src_dir/rpmbuild/RPMS" "$HOME/rpmbuild/RPMS")
collect_rpms() {
  local rpm_dir
  for rpm_dir in "${rpm_dirs[@]}"; do
    if [[ -d $rpm_dir ]]; then
      find "$rpm_dir" -name '*.rpm' -exec cp -t "$out_dir" {} +
      rm -rf "$rpm_dir"
    fi
  done
}
make -j"$jobs" binrpm-pkg RPMOPTS="$rpmopts"
collect_rpms

# EL8 variant: dist tag .el8 and xz payload (EL8's rpm 4.14 predates the
# zstd default of newer rpm). Specs without %{?dist} in Release (older trees)
# only get the .el8 suffix in the file name.
el8opts="--define 'dist .el8' --define '_binary_payload w9.xzdio'"
if ! grep -qF '%{?dist}' scripts/package/kernel.spec 2>/dev/null; then
  el8opts+=" --define '_rpmfilename %{ARCH}/%{NAME}-%{VERSION}-%{RELEASE}.el8.%{ARCH}.rpm'"
fi
# EL8 hosts keep these tools under sbin, not where upstream scriptlets
# hardcode them (/usr/bin/kernel-install, ...): resolve via the scriptlet PATH
# (/sbin:/bin:/usr/sbin:/usr/bin), falling back to the original path.
# mkspec (older trees) emits the spec from an unquoted heredoc, so escape $.
tools='kernel-install|depmod|installkernel|new-kernel-pkg|update-bootloader'
for spec_src in scripts/package/kernel.spec scripts/package/mkspec; do
  [[ -f $spec_src ]] || continue
  esc=''
  [[ $spec_src == */mkspec ]] && esc='\\'
  sed -i -E 's#(/usr)?/s?bin/('"$tools"')\b#'"$esc"'$(command -v \2 || echo &)#g' "$spec_src"
done
make -j"$jobs" binrpm-pkg RPMOPTS="$rpmopts $el8opts"
collect_rpms

cp "$work_dir"/*.deb "$out_dir"/
cp .config "$out_dir/config-$krelease"

cd "$out_dir"
compgen -G '*.deb' >/dev/null || { echo "no .deb produced" >&2; exit 1; }
compgen -G '*.rpm' >/dev/null || { echo "no .rpm produced" >&2; exit 1; }
compgen -G '*.el8.*.rpm' >/dev/null || { echo "no el8 .rpm produced" >&2; exit 1; }
sha256sum -- *.deb *.rpm "config-$krelease" >SHA256SUMS
cat SHA256SUMS
