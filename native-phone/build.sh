#!/bin/bash
set -eu
cd "$(dirname "$0")"
app=build/PhoneTime.app
mkdir -p "$app/Contents/MacOS" build/cache
cp Info.plist "$app/Contents/"
mkdir -p "$app/Contents/Resources"
cp NOTICE "$app/Contents/Resources/"
swiftc -module-cache-path build/cache -O Format.swift Parser.swift Sources.swift Collector.swift -o "$app/Contents/MacOS/PhoneTime"
swiftc -module-cache-path build/cache -O Format.swift Reader.swift -o build/phone-time-mcp
codesign --force --sign - --options runtime "$app"
codesign --force --sign - --options runtime build/phone-time-mcp
