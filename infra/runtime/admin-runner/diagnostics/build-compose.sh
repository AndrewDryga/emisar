#!/bin/sh
set -eu

# Build the signed upstream source with the pinned compiler and patched
# networking, telemetry and compression dependencies.
source_commit=60046ef6022f64924562cb01806aaee0353ea5a1
source_url=https://codeload.github.com/docker/compose/tar.gz/$source_commit
source_sha256=186a0cd4ba95a5a9b98f4768d86d3ea29b9e8d96ec09df0eec50f4bf6be8deaf
compiler_image=golang:1.27.5-alpine3.24@sha256:73ccbb50bd7aee45389a12248d61e76f144a841429551fd6208201b535b09868
test "$(go env GOVERSION)" = go1.27.5
mkdir /compose /compose-src
wget -O /compose-source.tar.gz "$source_url"
printf '%s  %s\n' "$source_sha256" /compose-source.tar.gz | sha256sum -c -
tar -xzf /compose-source.tar.gz -C /compose-src --strip-components=1
cd /compose-src
printf '%s  %s\n' \
  4c936234c7f1e9e3935ea1bedf04543a4adbc07e1fa14fe130d4141b461543be go.mod \
  da7daaf562181089384f238e1d207c4fc46cc752d3d4f4c42c739ed66525eefc go.sum | sha256sum -c -
export GOWORK=off GOTOOLCHAIN=local CGO_ENABLED=0 GOOS=linux GOARCH=amd64
go get golang.org/x/net@v0.64.0 go.opentelemetry.io/otel@v1.47.0 go.opentelemetry.io/otel/sdk@v1.47.0 github.com/klauspost/compress@v1.20.5
printf '%s  %s\n' \
  64a42c3673c0996682a61561d621673f2a7cdfef979b51165b76040b478a0085 go.mod \
  a0233a9e2ae4cb466a6e784a8d2d4c00ac5df7a71301633427060ded85fc4e70 go.sum | sha256sum -c -
go build -mod=readonly -trimpath -tags=e2e \
  -ldflags='-w -X github.com/docker/compose/v5/internal.Version=v5.8.1' \
  -o /compose/docker-compose ./cmd
# The download cache is only an optimization, never source-integrity evidence.
go mod verify
# The build must not rewrite the reviewed, hash-bound derived module inputs.
printf '%s  %s\n' \
  64a42c3673c0996682a61561d621673f2a7cdfef979b51165b76040b478a0085 go.mod \
  a0233a9e2ae4cb466a6e784a8d2d4c00ac5df7a71301633427060ded85fc4e70 go.sum | sha256sum -c -
cp LICENSE NOTICE /compose/
cp /usr/local/go/LICENSE /compose/GO-LICENSE
go version -m /compose/docker-compose > /compose/buildinfo.txt
{
  printf 'source_url=%s\nsource_sha256=%s\nsource_commit=%s\n' "$source_url" "$source_sha256" "$source_commit"
  printf 'toolchain_image=%s\ntoolchain_version=go1.27.5\n' "$compiler_image"
  printf '%s\n' \
    'go_mod_sha256=4c936234c7f1e9e3935ea1bedf04543a4adbc07e1fa14fe130d4141b461543be' \
    'go_sum_sha256=da7daaf562181089384f238e1d207c4fc46cc752d3d4f4c42c739ed66525eefc' \
    'module_update=go get golang.org/x/net@v0.64.0 go.opentelemetry.io/otel@v1.47.0 go.opentelemetry.io/otel/sdk@v1.47.0 github.com/klauspost/compress@v1.20.5' \
    'module_update_advisories=CVE-2026-78661 / GO-2026-6860, CVE-2026-128085 / GO-2026-6974, CVE-2026-128086 / GO-2026-6975, CVE-2026-116591 / GO-2026-6865, CVE-2026-97047 / GO-2026-7052, CVE-2026-97044 / GO-2026-7051' \
    'derived_go_mod_sha256=64a42c3673c0996682a61561d621673f2a7cdfef979b51165b76040b478a0085' \
    'derived_go_sum_sha256=a0233a9e2ae4cb466a6e784a8d2d4c00ac5df7a71301633427060ded85fc4e70' \
    'build_flags=GOWORK=off GOTOOLCHAIN=local CGO_ENABLED=0 GOOS=linux GOARCH=amd64 -mod=readonly -trimpath -tags=e2e -ldflags=-w -X github.com/docker/compose/v5/internal.Version=v5.8.1'
  printf 'binary_sha256=%s\n' "$(sha256sum /compose/docker-compose | cut -d' ' -f1)"
  printf 'build_info_sha256=%s\n' "$(sha256sum /compose/buildinfo.txt | cut -d' ' -f1)"
} > /compose/build.txt
