#!/bin/sh
# 임시 디스크 이미지를 만들어 그 볼륨만 대상으로 시험한다
set -eu
cd "$(dirname "$0")"
./build.sh

work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/sleepwatcher.XXXXXX")" && pwd -P)
# ExFAT 볼륨 이름은 11자 제한
prefix="SW$$"

cleanup() {
    # 이 작업 폴더의 이미지에서 나온 장치만 분리한다
    hdiutil info | awk -v dir="$work/" '
        /^image-path/ { mine = index($0, dir) > 0 }
        mine && /^\/dev\/disk[0-9]+[ \t]/ { print $1; mine = 0 }' |
    while read -r device; do hdiutil detach "$device" >/dev/null || echo "분리 실패: $device"; done
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

if ls -d /Volumes/"$prefix"* >/dev/null 2>&1; then
    echo "접두어 $prefix 볼륨이 이미 있어 중단합니다"
    exit 1
fi

image() {
    hdiutil create -quiet -size 40m -fs "$1" -volname "$2" "$work/$2.dmg"
    hdiutil attach -quiet -nobrowse "$work/$2.dmg"
}
image APFS "${prefix}A"
image ExFAT "${prefix}X"

# 볼륨 두 개가 있는 이미지
hdiutil create -quiet -size 100m -layout NONE "$work/two.dmg"
device=$(hdiutil attach -nomount "$work/two.dmg" | awk 'NR == 1 { print $1 }')
diskutil partitionDisk "$device" GPT JHFS+ "${prefix}P" 50% JHFS+ "${prefix}Q" R >/dev/null

# 잠자기 경로: 실제 main.swift에서 마지막 줄(run)만 빼고 시험 코드를 붙여 임시 번들로 만든다
[ "$(tail -n 1 Sources/main.swift)" = "NSApplication.shared.run()" ] || { echo "Sources/main.swift의 마지막 줄이 run()이 아닙니다"; exit 1; }
sleepapp="$work/sleep/SleepWatcher.app/Contents"
mkdir -p "$sleepapp/MacOS"
cp Info.plist "$sleepapp/"
cp -R Resources "$sleepapp/"
{ sed '$d' Sources/main.swift; cat Tests/Sleep.swift; } > "$work/sleep/main.swift"
swiftc -warnings-as-errors -target arm64-apple-macosx13.0 Sources/Disks.swift Tests/Support.swift "$work/sleep/main.swift" -o "$sleepapp/MacOS/SleepWatcher"
SLEEPWATCHER_TEST_PREFIX="/Volumes/$prefix" "$sleepapp/MacOS/SleepWatcher" "$work"

swiftc -warnings-as-errors -target arm64-apple-macosx13.0 Sources/Disks.swift Tests/Support.swift Tests/main.swift -o "$work/tests"
SLEEPWATCHER_TEST_PREFIX="/Volumes/$prefix" "$work/tests" "$work" "$PWD/build/SleepWatcher.app/Contents/MacOS/SleepWatcher"
