#!/usr/bin/env bash
# A prepared image still has to refresh trusted indexes before cold work starts.
set -euo pipefail
script="$(cd "$(dirname "$0")" && pwd)/dax-benchmark.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
arch="$(dpkg --print-architecture)"
release="$work/repo/dists/test"
mkdir -p "$release/main/binary-$arch" "$work/sourceparts"
packages="main/binary-$arch/Packages"
: >"$release/$packages"
cat >"$release/Release" <<EOF
Origin: Dax test
Suite: test
Codename: test
Date: $(date -Ru)
Architectures: $arch
Components: main
SHA256:
 $(sha256sum <"$release/$packages" | cut -d' ' -f1) 0 $packages
EOF
printf 'deb file:%s/repo test main\n' "$work" >"$work/sources.list"
cat >"$work/apt.conf" <<EOF
Dir::Etc::sourcelist "$work/sources.list";
Dir::Etc::sourceparts "$work/sourceparts";
Acquire::Retries "0";
EOF
chmod -R a+rX "$work"

# Keep the benchmark's CPU admission check active on larger CI runners.
cpus="$(python3 -c 'import os; print(",".join(map(str, sorted(os.sched_getaffinity(0))[:8])))')"
as_user=(taskset --cpu-list "$cpus" setpriv --no-new-privs)
if [[ "$(id -u)" == 0 ]]; then
  as_user+=(--reuid=65534 --regid=65534 --clear-groups)
fi
if "${as_user[@]}" env BENCH_ROOT="$work/project" APT_CONFIG="$work/apt.conf" LC_ALL=C \
    bash "$script" >"$work/stdout" 2>"$work/stderr"; then
  echo "The benchmark accepted an unsigned package index" >&2
  exit 1
fi
if ! grep -Fq 'is not signed' "$work/stderr"; then
  cat "$work/stdout" "$work/stderr" >&2
  exit 1
fi
grep -Fxq $'BENCH_FAIL\tprepare' "$work/stdout"
if grep -Eq '^BENCH_(PHASE[[:space:]]+cache_clear|DONE)' "$work/stdout"; then
  echo "Cold workload started after package preparation failed" >&2
  exit 1
fi

# A privileged image can still install from its existing indexes when a mirror
# fails. Simulate sudo without running a package transaction or downloading Node.
mkdir "$work/bin"
cat >"$work/bin/sudo" <<'SUDO'
#!/bin/sh
case "$*" in
  "-n -l") exit 0 ;;
  "apt-get update -qq") echo update; exit 42 ;;
  "env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "*) echo install; exit 0 ;;
  *) exit 1 ;;
esac
SUDO
for tool in node curl; do
  printf '#!/bin/sh\nexit 1\n' >"$work/bin/$tool"
done
chmod 755 "$work/bin" "$work/bin/"*
if "${as_user[@]}" env PATH="$work/bin:$PATH" BENCH_ROOT="$work/project" \
    bash "$script" >"$work/privileged" 2>"$work/privileged.err"; then
  echo "The benchmark continued past the disabled Node download" >&2
  exit 1
fi
grep -Fxq update "$work/privileged"
grep -Fxq install "$work/privileged"
grep -Fxq $'BENCH_ERROR\tprepare\tnode_download_failed' "$work/privileged.err"
