#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-.work/candidate}"
mkdir -p "$out"
go run github.com/tc-hib/go-winres@v0.3.3 make --arch amd64,arm64
for a in amd64 arm64; do
  GOOS=windows GOARCH="$a" go vet ./...
  CGO_ENABLED=0 GOOS=windows GOARCH="$a" go test -c -trimpath -o "$out/tests-$a.exe" .
  CGO_ENABLED=0 GOOS=windows GOARCH="$a" go build -trimpath -buildvcs=false -ldflags='-H windowsgui -s -w' -o "$out/ai-desk-$a.exe" .
done
