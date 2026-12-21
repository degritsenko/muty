#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash scripts/build-ssh-deps.sh
swift build --build-system native
bin="$(swift build --build-system native --show-bin-path)"
objects=()
# Use SwiftPM's current link inputs to exclude stale objects.
while IFS= read -r object; do
 [[ "$object" == */muty.build/MutyApp.swift.o ]] && continue
 objects+=("$object")
done < "$bin/muty.product/Objects.LinkFileList"
swiftc -I Sources/CLibSSH -Xcc "-I$PWD/.build/muty-deps/arm64-macos14/include" -L "$PWD/.build/muty-deps/arm64-macos14/lib" -lssh -parse-as-library -enable-testing -I "$bin/Modules" -Xcc -fmodule-map-file="$bin/SecureCRTSupport.build/module.modulemap" -Xcc -I -Xcc "$PWD/Sources/SecureCRTSupport/include" Tests/MutyTests/*.swift "${objects[@]}" -o "$bin/muty-regression-tests"
python3 -B Tests/Support/run_cases.py "$bin/muty-regression-tests"
