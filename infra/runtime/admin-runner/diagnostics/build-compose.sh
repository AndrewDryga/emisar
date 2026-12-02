#!/bin/sh
set -eu

# Build the signed upstream source with the pinned compiler and patched
# networking, telemetry and compression dependencies.
source_commit=aee88dcde588d9dc7d8d2902f97b6b5502fdb771
source_url=https://codeload.github.com/docker/compose/tar.gz/$source_commit
source_sha256=28857f8acf88506ffc9f4295de4631bc1bc8518058bd9a7cc96c603d8de406d1
compiler_image=golang:1.27.4-alpine3.24@sha256:70bd7ddea8b6cbe5d6943cde279d6b67feb10cc924fb9100d1d8757c1575b280
test "$(go env GOVERSION)" = go1.27.4
mkdir /compose /compose-src
wget -O /compose-source.tar.gz "$source_url"
printf '%s  %s\n' "$source_sha256" /compose-source.tar.gz | sha256sum -c -
tar -xzf /compose-source.tar.gz -C /compose-src --strip-components=1
cd /compose-src
printf '%s  %s\n' \
  714753dd6ab2fdf2616c8c3146da56276f448ecf1b828a1a5b8358e388860b6b go.mod \
  0ca519a40422953551161c987d7c8d3b7236d17d31524afefee02c4939a71455 go.sum | sha256sum -c -
export GOWORK=off GOTOOLCHAIN=local CGO_ENABLED=0 GOOS=linux GOARCH=amd64
go get golang.org/x/net@v0.63.0 go.opentelemetry.io/otel@v1.47.0 go.opentelemetry.io/otel/sdk@v1.47.0 github.com/klauspost/compress@v1.20.5
printf '%s  %s\n' \
  d3aafdbd441380d6de30015a44fcf4100af5c9aeb193076d153088c37f040dbf go.mod \
  c204774413314bdb58b2ea202bf6dee12a65f21934dc62540c516fa4345470b7 go.sum | sha256sum -c -
go build -mod=readonly -trimpath -tags=e2e \
  -ldflags='-w -X github.com/docker/compose/v5/internal.Version=v5.8.0' \
  -o /compose/docker-compose ./cmd
# The download cache is only an optimization, never source-integrity evidence.
go mod verify
# The build must not rewrite the reviewed, hash-bound derived module inputs.
printf '%s  %s\n' \
  d3aafdbd441380d6de30015a44fcf4100af5c9aeb193076d153088c37f040dbf go.mod \
  c204774413314bdb58b2ea202bf6dee12a65f21934dc62540c516fa4345470b7 go.sum | sha256sum -c -
cp LICENSE NOTICE /compose/
cp /usr/local/go/LICENSE /compose/GO-LICENSE
go version -m /compose/docker-compose > /compose/buildinfo.txt
{
  printf 'source_url=%s\nsource_sha256=%s\nsource_commit=%s\n' "$source_url" "$source_sha256" "$source_commit"
  printf 'toolchain_image=%s\ntoolchain_version=go1.27.4\n' "$compiler_image"
  printf '%s\n' \
    'go_mod_sha256=714753dd6ab2fdf2616c8c3146da56276f448ecf1b828a1a5b8358e388860b6b' \
    'go_sum_sha256=0ca519a40422953551161c987d7c8d3b7236d17d31524afefee02c4939a71455' \
    'module_update=go get golang.org/x/net@v0.63.0 go.opentelemetry.io/otel@v1.47.0 go.opentelemetry.io/otel/sdk@v1.47.0 github.com/klauspost/compress@v1.20.5' \
    'module_update_advisories=CVE-2026-78661 / GO-2026-6860, CVE-2026-128085 / GO-2026-6974, CVE-2026-128086 / GO-2026-6975, CVE-2026-116591 / GO-2026-6865' \
    'derived_go_mod_sha256=d3aafdbd441380d6de30015a44fcf4100af5c9aeb193076d153088c37f040dbf' \
    'derived_go_sum_sha256=c204774413314bdb58b2ea202bf6dee12a65f21934dc62540c516fa4345470b7' \
    'build_flags=GOWORK=off GOTOOLCHAIN=local CGO_ENABLED=0 GOOS=linux GOARCH=amd64 -mod=readonly -trimpath -tags=e2e -ldflags=-w -X github.com/docker/compose/v5/internal.Version=v5.8.0'
  printf 'binary_sha256=%s\n' "$(sha256sum /compose/docker-compose | cut -d' ' -f1)"
  printf 'build_info_sha256=%s\n' "$(sha256sum /compose/buildinfo.txt | cut -d' ' -f1)"
} > /compose/build.txt
