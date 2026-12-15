#!/bin/bash
# Builds libtsembed.a (C archive of the embedded tsnet node) for the macOS host.
set -eu
cd "$(dirname "$0")"
arch=${ARCH:-$(uname -m)}
case "$arch" in arm64) goarch=arm64 ;; x86_64) goarch=amd64 ;; *) echo "unsupported arch $arch" >&2; exit 2 ;; esac
out=.build/$arch
mkdir -p "$out"
CGO_ENABLED=1 GOOS=darwin GOARCH=$goarch MACOSX_DEPLOYMENT_TARGET=13.0 \
CGO_CFLAGS="-mmacosx-version-min=13.0" CGO_LDFLAGS="-mmacosx-version-min=13.0" \
    go build -trimpath -ldflags="-s -w" -buildmode=c-archive -o "$out/libtsembed.a" .
printf '%s\n' "$PWD/$out/libtsembed.a"
