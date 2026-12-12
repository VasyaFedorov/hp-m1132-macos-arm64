#!/bin/bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
output=${1:-"$root/bin/m1132-escl"}
cache=$(mktemp -d "${TMPDIR:-/tmp}/m1132-swift.XXXXXX")
trap 'rm -rf -- "$cache"' EXIT

mkdir -p -- "$(dirname -- "$output")"
xcrun swiftc -O -module-cache-path "$cache" -framework IOUSBHost \
    -o "$output" "$root/m1132-escl.swift"
