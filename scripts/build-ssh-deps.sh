#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD/.build/muty-deps"
prefix="$root/arm64-macos14"
downloads="$root/downloads"
[[ "$(uname -m)" == arm64 ]] || { echo 'Build SSH dependencies on Apple Silicon.' >&2; exit 1; }
fingerprint="$(shasum -a 256 scripts/build-ssh-deps.sh | cut -d ' ' -f1)"
if [[ -f "$prefix/.complete" && "$(cat "$prefix/.complete")" == "$fingerprint" &&
      -f "$prefix/lib/libssh.dylib" && -f "$prefix/lib/libcrypto.4.dylib" ]]; then
    exit 0
fi
command -v cmake >/dev/null || { echo 'Install CMake and add it to PATH.' >&2; exit 1; }
mkdir -p "$downloads" "$prefix"
download() {
    local url="$1" digest="$2" name
    name="${url##*/}"
    if [[ ! -f "$downloads/$name" ]]; then
        curl --fail --location --retry 2 -o "$downloads/$name.part" "$url"
        mv "$downloads/$name.part" "$downloads/$name"
    fi
    printf '%s  %s\n' "$digest" "$downloads/$name" | shasum -a 256 -c -
}
download https://www.libssh.org/files/0.12/libssh-0.12.2.tar.xz 49560f677d96e3706a904ac2de1116e25f3680937d51e5c92198fcba4a1c1e9f
download https://github.com/openssl/openssl/releases/download/openssl-4.1.1/openssl-4.1.1.tar.gz cb6a1080edd2f71fd0cf785d57df479fe67998aa166151f407cb50e50db8fc62
work="$(mktemp -d "$root/build.XXXXXX")"
trap 'rm -rf "$work"' EXIT
tar -xf "$downloads/openssl-4.1.1.tar.gz" -C "$work"
tar -xf "$downloads/libssh-0.12.2.tar.xz" -C "$work"
export MACOSX_DEPLOYMENT_TARGET=14.0
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
jobs="$(sysctl -n hw.logicalcpu)"
(
    cd "$work/openssl-4.1.1"
    /usr/bin/perl ./Configure darwin64-arm64-cc shared no-tests --prefix="$prefix" --libdir=lib
    make -j "$jobs" build_libs
    make install_dev
)
cmake -S "$work/libssh-0.12.2" -B "$work/libssh-build" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DCMAKE_INSTALL_NAME_DIR="$prefix/lib" -DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF \
    -DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_CRYPTO_LIBRARY="$prefix/lib/libcrypto.dylib" \
    -DOPENSSL_INCLUDE_DIR="$prefix/include" -DWITH_EXAMPLES=OFF -DBUILD_TESTING=OFF
cmake --build "$work/libssh-build" --parallel "$jobs"
cmake --install "$work/libssh-build"
install -m 644 "$work/libssh-0.12.2/COPYING" "$prefix/COPYING"
install -m 644 "$work/openssl-4.1.1/LICENSE.txt" "$prefix/LICENSE.txt"
printf '%s\n' "$fingerprint" > "$prefix/.complete"
