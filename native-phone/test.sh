#!/bin/bash
set -eu
cd "$(dirname "$0")"
mkdir -p build/cache
swiftc -DTEST -module-cache-path build/cache Format.swift Parser.swift Sources.swift Reader.swift Tests.swift -o build/test
build/test
