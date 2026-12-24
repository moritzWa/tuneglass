#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
mkdir -p "$root/build"
xcrun swiftc -parse-as-library -swift-version 5 -target arm64-apple-macosx26.0 -Onone \
  "$root/Sources/Models.swift" "$root/Sources/SoundCloudModels.swift" "$root/Sources/Auth.swift" \
  "$root/Sources/Service.swift" "$root/Sources/SoundCloud.swift" "$root/Sources/SCPlayer.swift" \
  "$root/Sources/ChromeTab.swift" "$root/Sources/SCWidget.swift" "$root/Sources/PlayerModel.swift" "$root/Sources/Views.swift" \
  "$root/Tests/SCPlayerTests.swift" -o "$root/build/player-tests"
TUNEGLASS_FIXTURE=1 TUNEGLASS_SC_TOKEN=dummy TUNEGLASS_TEST_MUTE=1 "$root/build/player-tests"
