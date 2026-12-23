
// test.sh가 Sources/main.swift의 마지막 줄(run)을 빼고 이 파일을 이어 붙여 빌드한다.
// 실제로 재우지 않고 delegate.handlePower를 직접 불러 잠자기와 깨어남을 흉내 낸다
import Darwin.libproc

// 접두어가 없으면 실제 외장 디스크를 내리게 되므로 여기서 죽는다
let testPrefix = ProcessInfo.processInfo.environment["SLEEPWATCHER_TEST_PREFIX"]!
let work = CommandLine.arguments[1]

@MainActor
func power(_ message: UInt32) { delegate.handlePower(message, 0) }

// 인자($0)로 받은 이미지의 장치
let findDevice = """
    hdiutil info | awk -v image="$0" '/^image-path/ { m = index($0, image) > 0 } m && /^\\/dev\\/disk[0-9]+[ \\t]/ { print $1; exit }'
    """

// 인자($0)로 받은 이미지를 뺐다가 다시 연결한다. USB 디스크가 다시 잡힌 상황
let replug = """
    device=$(\(findDevice))
    hdiutil detach "$device" && hdiutil attach -nobrowse -mount optional "$0"
    """

// main을 막으면 마운트 승인 콜백이 답하지 못하므로 끝나기를 비동기로 기다린다
@MainActor
func shell(_ script: String, _ argument: String) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, argument]
        process.standardOutput = FileHandle.nullDevice
        process.terminationHandler = { _ in continuation.resume() }
        try! process.run()
    }
}

@MainActor
func testAsleepMounts() async {
    let all = targetVolumes()
    let allNames = all.map(\.name).sorted()
    let images = attachedImages()
    // 잠들기 전에 내려 둔 볼륨은 pending에 없지만 잠든 동안의 마운트는 막는다
    let outside = all.first { $0.name.hasSuffix("Q") }!
    let replugged = all.first { $0.name.hasSuffix("X") }!
    _ = await unmount([outside])
    // 해제 완료 직후에는 볼륨 목록에 아직 남아 있을 수 있다
    _ = await wait(10) { !names().contains(outside.name) }
    power(messageSystemWillSleep)
    let unmounted = await wait(30) { names().isEmpty }
    check(unmounted && delegate.pending.count == 3, "잠자기: 테스트 볼륨 해제 \(names()), pending \(delegate.pending.count)")

    for volume in all {
        let mounted = await remount(uuid: volume.uuid!)
        check(!mounted && !names().contains(volume.name), "잠든 동안: \(volume.name) diskutil mount 거부")
    }
    await shell(replug, "\(work)/\(replugged.name).dmg")
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    check(attachedImages() == images && !names().contains(replugged.name), "잠든 동안: 다시 연결된 디스크의 자동 마운트 거부")
    // 잠들 때 없던 디스크는 막지 않는다
    let newName = (testPrefix as NSString).lastPathComponent + "N"
    let newImage = "\(work)/\(newName).dmg"
    await shell("hdiutil create -quiet -size 2m -fs HFS+ -volname \(newName) \"$0\" && hdiutil attach -nobrowse -mount optional \"$0\"", newImage)
    let newMounted = await wait(30) { names() == [newName] }
    check(newMounted, "잠든 동안: 잠들 때 없던 디스크는 마운트 가능 \(names())")
    await shell("hdiutil detach \"$(\(findDevice))\"", newImage)

    power(messageSystemHasPoweredOn)
    let rest = allNames.filter { $0 != outside.name }
    let back = await wait(30) { names() == rest && delegate.pending.isEmpty }
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    check(back && names() == rest && delegate.warnings.isEmpty,
          "깨어남: 잠들기 전에 내려 둔 것만 빼고 다시 마운트 \(names()) \(delegate.warnings)")
    let restored = await remountFromMenu(allNames)
    check(restored, "깨어 있는 동안: 내려 둔 볼륨도 마운트 가능 \(names())")
}

// 아래에서 앱을 켜기 전에 모두 언마운트해 둔다
@MainActor
func testListedAtLaunch(_ all: [String]) async {
    let shown = await wait(10) { listed() == all }
    check(all.count == 4 && shown && names().isEmpty, "시작: 앱을 켜기 전에 언마운트된 볼륨이 모두 목록에 있음 \(listed())")
    let restored = await remountFromMenu(all)
    check(restored && listed().isEmpty, "시작: 메뉴에서 모두 다시 마운트 \(names())")
}

@MainActor
func testSleepTwice() async {
    let all = names()
    power(messageSystemWillSleep)
    _ = await wait(30) { names().isEmpty }
    power(messageSystemWillSleep)
    try? await Task.sleep(nanoseconds: 2_000_000_000)
    check(names().isEmpty && delegate.pending.count == all.count, "연속 잠자기: pending 유지 \(delegate.pending.count)")
    power(messageSystemHasPoweredOn)
    let back = await wait(30) { names() == all && delegate.pending.isEmpty }
    check(back && delegate.warnings.isEmpty, "연속 잠자기: 깨어나면 모두 다시 마운트 \(names()) \(delegate.warnings)")
}

@MainActor
func testOutsideUnmount() async {
    let all = names()
    let images = attachedImages()
    let x = all.first { $0.hasSuffix("X") }!
    let rest = all.filter { $0 != x }
    await shell("diskutil unmount \"$0\"", "/Volumes/\(x)")
    let shown = await wait(30) { listed() == [x] }
    check(shown && names() == rest, "밖에서 언마운트: diskutil로 내린 볼륨이 목록에 나옴 \(listed())")
    power(messageSystemWillSleep)
    let asleep = await wait(30) { names().isEmpty }
    check(asleep && delegate.pending.count == rest.count, "밖에서 언마운트: pending에 없음 \(delegate.pending.count)")
    await shell(replug, "\(work)/\(x).dmg")
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    check(attachedImages() == images && !names().contains(x), "밖에서 언마운트: 잠든 동안 다시 연결돼도 자동 마운트 거부")
    power(messageSystemHasPoweredOn)
    _ = await wait(30) { names() == rest && delegate.pending.isEmpty }
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    check(names() == rest && listed() == [x] && delegate.pending.isEmpty && delegate.warnings.isEmpty,
          "밖에서 언마운트: 깨어나도 그대로 \(names()) \(listed()) \(delegate.warnings)")
    let restored = await remountFromMenu(all)
    check(restored, "밖에서 언마운트 시험 뒤 복구 \(names())")
}

// 이 프로세스가 방금 띄운 diskutil을 멈춰, 잠자기에 얼어붙은 재마운트를 만든다
@MainActor
func freezeChild() async -> pid_t? {
    var children = [pid_t](repeating: 0, count: 8)
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
        try? await Task.sleep(nanoseconds: 100_000)
        proc_listchildpids(getpid(), &children, Int32(MemoryLayout<pid_t>.stride * children.count))
        if children[0] > 0, kill(children[0], SIGSTOP) == 0 { return children[0] }
    }
    return nil
}

@MainActor
func testSlowRemount() async {
    let all = names()
    power(messageSystemWillSleep)
    _ = await wait(30) { names().isEmpty }
    power(messageSystemHasPoweredOn)
    guard let frozen = await freezeChild() else { return check(false, "느린 재마운트: diskutil을 멈추지 못함") }
    defer { kill(frozen, SIGCONT) }
    power(messageSystemWillSleep)
    _ = await wait(30) { names().isEmpty }
    power(messageSystemHasPoweredOn)
    let back = await wait(30) { names() == all && delegate.pending.isEmpty }
    check(back && kill(frozen, 0) == 0, "느린 재마운트: 이전 diskutil이 끝나기 전에 깨어나 모두 마운트 \(names())")
    kill(frozen, SIGCONT)
    let exited = await wait(30) { kill(frozen, 0) != 0 }
    // 뒤늦은 2차 해제가 있다면 이 사이에 끝난다
    try? await Task.sleep(nanoseconds: 5_000_000_000)
    check(exited && names() == all, "느린 재마운트: 이전 diskutil이 끝난 뒤에도 마운트 유지 \(names())")
}

@MainActor
func menuItems() -> [NSMenuItem] {
    let menu = NSMenu()
    delegate.menuNeedsUpdate(menu)
    return menu.items
}

// 메뉴의 "다시 마운트" 항목에 나온 볼륨 이름
@MainActor
func listed() -> [String] {
    let suffix = " 다시 마운트"
    return menuItems().map(\.title).filter { $0.hasSuffix(suffix) }.map { String($0.dropLast(suffix.count)) }
}

// 뽑아도 된다고 알린 볼륨
var notified: [String] = []

// 메뉴에서 시작한 작업이 모두 끝났는지
@MainActor
func idle() -> Bool { delegate.unmounting == nil && delegate.remounting.isEmpty }

@MainActor
func click(_ title: String) {
    guard let item = menuItems().first(where: { $0.title == title }), item.isEnabled, let action = item.action else {
        return check(false, "메뉴: 누를 수 있는 '\(title)' 항목이 없음")
    }
    NSApp.sendAction(action, to: item.target, from: item)
}

// 실패 알림 창을 띄우지 않고 "모두 언마운트"를 실행한다
@MainActor
func unmountByUser() async -> [String] {
    await withCheckedContinuation { continuation in
        delegate.unmountByUser { continuation.resume(returning: $0) }
    }
}

@MainActor
func remountFromMenu(_ expected: [String]) async -> Bool {
    for name in listed() { click("\(name) 다시 마운트") }
    return await wait(60) { names() == expected && idle() }
}

@MainActor
func device(of image: String) -> String {
    output("/bin/sh", ["-c", findDevice, image]).trimmingCharacters(in: .whitespacesAndNewlines)
}

// 빈 이미지로 원래 장치 번호를 차지해 두고 다시 연결해, BSD 이름이 바뀐 상황을 만든다
let replugRenamed = """
    device=$(\(findDevice))
    hdiutil detach "$device" || exit 1
    filler="${0%/*}/filler.dmg"
    hdiutil create -quiet -size 2m -layout NONE "$filler"
    taken=$(hdiutil attach -nomount "$filler" | awk 'NR == 1 { print $1 }')
    hdiutil attach -nobrowse -mount optional "$0"
    hdiutil detach "$taken"
    """

@MainActor
func testManualUnmount() async {
    let all = names()
    let images = attachedImages()
    let q = all.first { $0.hasSuffix("Q") }!
    let x = all.first { $0.hasSuffix("X") }!
    let a = targetVolumes().first { $0.name.hasSuffix("A") }!
    let xImage = "\(work)/\(x).dmg"

    click("모두 언마운트")
    let done = await wait(30) { listed() == all && idle() }
    check(done && names().isEmpty && attachedImages() == images,
          "모두 언마운트: 장치는 연결된 채 다시 마운트 목록에 나옴 \(listed())")
    let titles = menuItems().map(\.title)
    let disabled = menuItems().filter { ["모두 추출", "모두 언마운트"].contains($0.title) && !$0.isEnabled }.count
    check(!titles.contains("연결된 외장 디스크 없음") && disabled == 2, "모두 언마운트 뒤 메뉴 \(titles)")

    click("\(q) 다시 마운트")
    let back = await wait(30) { names() == [q] && idle() }
    check(back && listed() == all.filter { $0 != q }, "다시 마운트: 돌아오고 목록에서 빠짐 \(names()) \(listed())")

    await shell("hdiutil detach \"$(\(findDevice))\"", xImage)
    check(attachedImages() == images - 1 && listed() == all.filter { $0 != q && $0 != x }, "분리된 디스크는 목록에 없음 \(listed())")
    await shell("hdiutil attach -nobrowse -mount optional \"$0\"", xImage)
    let automounted = await wait(30) { names().contains(x) }
    check(automounted && !listed().contains(x), "깨어 있는 동안: 다시 연결한 디스크는 그대로 마운트됨")

    // q만 마운트된 채, 나머지는 직접 언마운트한 상태로 잠든다
    let failures = await unmountByUser()
    check(failures.isEmpty && listed() == all, "언마운트 직후에도 목록이 맞음 \(failures) \(listed())")
    click("\(q) 다시 마운트")
    _ = await wait(30) { names() == [q] && idle() }
    power(messageSystemWillSleep)
    let asleep = await wait(30) { names().isEmpty }
    check(asleep && delegate.pending.count == 1, "잠자기: 직접 언마운트한 볼륨은 pending에 없음 \(delegate.pending.count)")
    let refused = await remount(uuid: a.uuid!)
    check(!refused && !names().contains(a.name), "잠든 동안: 직접 언마운트한 볼륨의 마운트 거부")
    let before = device(of: xImage)
    await shell(replugRenamed, xImage)
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    let after = device(of: xImage)
    check(attachedImages() == images && before != after && !names().contains(x),
          "잠든 동안: 다른 BSD 이름으로 다시 연결돼도 자동 마운트 거부 \(before) -> \(after)")
    power(messageSystemHasPoweredOn)
    let woke = await wait(30) { names() == [q] && delegate.pending.isEmpty }
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    check(woke && names() == [q] && delegate.warnings.isEmpty, "깨어남: 직접 언마운트한 볼륨은 그대로 \(names()) \(delegate.warnings)")
    check(listed() == all.filter { $0 != q }, "깨어남: 다시 연결됐던 디스크도 목록에 있음 \(listed())")
    await shell("hdiutil detach \"$(\(findDevice))\"", xImage)
    check(attachedImages() == images - 1 && !listed().contains(x), "BSD 이름이 바뀐 디스크도 분리하면 목록에서 빠짐 \(listed())")
    await shell("hdiutil attach -nobrowse -mount optional \"$0\"", xImage)
    _ = await wait(30) { names().contains(x) }
    let restored = await remountFromMenu(all)
    check(restored && listed().isEmpty, "다시 마운트: 모두 복구 \(names()) \(listed())")
}

@MainActor
func testBusyManualUnmount() async {
    let all = names()
    let a = targetVolumes().first { $0.name.hasSuffix("A") }!
    let file = a.url.appendingPathComponent("busy.txt")
    try! Data("x".utf8).write(to: file)
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
    holder.arguments = ["-f", file.path]
    holder.standardOutput = FileHandle.nullDevice
    try! holder.run()
    try? await Task.sleep(nanoseconds: 1_000_000_000)
    notified = []
    let failures = await unmountByUser()
    check(notified.isEmpty, "사용 중: 실패하면 뽑아도 된다고 알리지 않음 \(notified)")
    check(failures.count == 1 && failures[0].contains("PID \(holder.processIdentifier)") && names() == [a.name],
          "사용 중: 강제하지 않고 실패 보고 \(failures) \(names())")
    check(listed() == all.filter { $0 != a.name }, "사용 중: 마운트된 볼륨은 목록에 없음 \(listed())")
    holder.terminate()
    _ = await wait(5) { !holder.isRunning }
    let restored = await remountFromMenu(all)
    check(restored, "사용 중 시험 뒤 복구 \(names())")
}

@MainActor
func testEject() async {
    let all = names()
    let images = attachedImages()
    let volumes = targetVolumes()
    let x = volumes.first { $0.name.hasSuffix("X") }!
    delegate.pending = Dictionary(uniqueKeysWithValues: volumes.map { ($0.uuid!, $0.name) })
    let kept = Set(volumes.map { $0.uuid! }).subtracting([x.uuid!])
    click("\(x.name) 추출")
    let ejected = await wait(30) { attachedImages() == images - 1 && Set(delegate.pending.keys) == kept && idle() }
    check(ejected, "추출: 내려간 볼륨만 pending에서 뺌 \(delegate.pending.values)")
    check(listed().isEmpty, "추출: 분리된 디스크는 목록에 없음 \(listed())")
    delegate.pending = [:]
    await shell("hdiutil attach -nobrowse -mount optional \"$0\"", "\(work)/\(x.name).dmg")
    let restored = await wait(30) { names() == all }
    check(restored, "추출 시험 뒤 복구 \(names())")
}

// 깨어난 뒤 재마운트가 도는 중에 "모두 언마운트"를 누른 상황
@MainActor
func testUnmountDuringRemount() async {
    let all = names()
    delegate.pending = Dictionary(uniqueKeysWithValues: targetVolumes().map { ($0.uuid!, $0.name) })
    delegate.startRemount()
    guard let frozen = await freezeChild() else { return check(false, "재마운트 중 언마운트: diskutil을 멈추지 못함") }
    defer { kill(frozen, SIGCONT) }
    let failures = await unmountByUser()
    check(failures.isEmpty && names().isEmpty && delegate.pending.isEmpty, "재마운트 중 언마운트: 모두 내리고 pending에서 뺌 \(failures) \(names())")
    kill(frozen, SIGCONT)
    let exited = await wait(60) { kill(frozen, 0) != 0 }
    try? await Task.sleep(nanoseconds: 5_000_000_000)
    // 이미 실행 중이던 diskutil 하나는 되돌릴 수 없다
    check(exited && names().count <= 1 && delegate.warnings.isEmpty, "재마운트 중 언마운트: 남은 재마운트는 하지 않음 \(names())")
    let restored = await remountFromMenu(all)
    check(restored, "재마운트 중 언마운트 뒤 복구 \(names())")
}

// 저장된 사용자 설정을 건드리지 않도록 이 프로세스에만 적용되는 값으로 시험한다
@MainActor
func testWaitSeconds() {
    func set(_ value: Int) { UserDefaults.standard.setVolatileDomain([waitKey: value], forName: UserDefaults.argumentDomain) }
    set(10)
    check(waitSeconds() == 10, "대기 시간: 고른 값 사용")
    set(99)
    check(waitSeconds() == 27, "대기 시간: 목록에 없는 값은 기본 27초")
    check(waitChoices.allSatisfy { $0 < 30 }, "대기 시간: 모두 macOS 한도 30초 미만")
}

// 앱이 켜지기 전에 모두 내려 둔다. 승인 콜백이 아직 없어 main을 막아도 된다
let initialNames = MainActor.assumeIsolated {
    let all = names()
    for volume in targetVolumes() { _ = output("/usr/sbin/diskutil", ["unmount", volume.url.path]) }
    return all
}

// 메뉴를 열지 않아도 앱 밖에서 일어난 변화가 아이콘에 반영되는지 본다
@MainActor
func testIcon() async {
    let all = targetVolumes()
    let mounted = "SleepWatcher, 외장 디스크 마운트됨"
    let empty = "SleepWatcher, 마운트된 외장 디스크 없음"
    func icon() -> String? { delegate.statusItem.button?.image?.accessibilityDescription }
    delegate.warnings = []
    check(icon() == mounted, "아이콘: 마운트된 디스크 있음 \(icon() ?? "없음")")
    for volume in all.dropLast() { await shell("diskutil unmount \"$0\"", volume.url.path) }
    check(icon() == mounted, "아이콘: 하나라도 남아 있으면 그대로")
    await shell("diskutil unmount \"$0\"", all.last!.url.path)
    let cleared = await wait(5) { icon() == empty }
    check(cleared, "아이콘: 밖에서 모두 내리면 없음으로 바뀜 \(icon() ?? "없음")")
    await shell("diskutil mount \"$0\"", all[0].uuid!)
    let filled = await wait(5) { icon() == mounted }
    check(filled, "아이콘: 밖에서 마운트하면 있음으로 바뀜 \(icon() ?? "없음")")
    delegate.warnings = ["시험"]
    check(icon() == "SleepWatcher 경고", "아이콘: 경고가 우선")
    delegate.warnings = []
    for volume in all.dropFirst() { _ = await remount(uuid: volume.uuid!) }
    check(names() == all.map(\.name).sorted(), "아이콘 시험 뒤 복구 \(names())")
}

// 언마운트가 끝나기 전에 뽑아도 되는 것처럼 보이지 않아야 한다
@MainActor
func testWorking() async {
    let all = names()
    func text() -> String { delegate.statusItem.button!.title }
    func enabled() -> [String] { menuItems().filter { $0.isEnabled && ($0.title.contains("추출") || $0.title.contains("마운트")) && $0.submenu == nil }.map(\.title) }
    delegate.justRemoved = []
    check(text().isEmpty, "작업 중: 평소에는 글자 없음")

    notified = []
    click("모두 언마운트")
    check(notified.isEmpty && text() == " 언마운트 중…", "작업 중: 누르는 즉시 아이콘 옆에 표시")
    check(menuItems()[0].title == "아직 디스크를 뽑지 마세요" && menuItems().contains { $0.title == "모두 언마운트 (언마운트 중…)" } && enabled().isEmpty,
          "작업 중: 메뉴에도 표시하고 버튼을 잠금 \(enabled())")
    let done = await wait(30) { idle() }
    check(done && names().isEmpty && text() == " 뽑아도 됩니다" && notified.sorted() == all, "작업 중: 끝나면 뽑아도 된다고 알림 \(text()) \(notified)")
    check(!menuItems().contains { $0.title.contains(" 중…") }, "작업 중: 끝나면 메뉴도 원래대로")

    click("\(all[0]) 다시 마운트")
    check(text() == " 마운트 중…" && !enabled().contains("\(all[0]) 다시 마운트") && enabled().contains("\(all[1]) 다시 마운트"),
          "작업 중: 다시 마운트하는 디스크만 잠금 \(enabled())")
    let back = await wait(30) { names() == [all[0]] && idle() }
    check(back && text().isEmpty, "작업 중: 다시 마운트되면 뽑아도 된다는 글자가 사라짐 \(text())")

    click("\(all[1]) 다시 마운트")
    _ = await wait(30) { names() == [all[0], all[1]] && idle() }
    notified = []
    click("\(all[0]) 추출")
    check(text() == " 추출 중…" && enabled().isEmpty, "작업 중: 추출도 누르는 즉시 표시")
    let ejected = await wait(30) { idle() }
    check(ejected && notified == [all[0]] && text() == " \(all[0]) 뽑아도 됩니다", "작업 중: 다른 디스크가 남아 있으면 이름을 밝힘 \(text())")
    let cleared = await wait(12) { text().isEmpty }
    check(cleared, "작업 중: 잠시 뒤 글자가 사라짐")
    await shell("hdiutil attach -nobrowse -mount optional \"$0\"", "\(work)/\(all[0]).dmg")
    _ = await wait(30) { names().contains(all[0]) }
    let restored = await remountFromMenu(all)
    check(restored, "작업 중 시험 뒤 복구 \(names())")
}

Task { @MainActor in
    // applicationDidFinishLaunching이 끝나기를 기다린다
    _ = await wait(10) { delegate.statusItem != nil }
    delegate.notifySafeToRemove = { notified += $0.map(\.name) }
    testWaitSeconds()
    await testListedAtLaunch(initialNames)
    await testAsleepMounts()
    await testSleepTwice()
    await testOutsideUnmount()
    await testSlowRemount()
    await testManualUnmount()
    await testBusyManualUnmount()
    await testUnmountDuringRemount()
    await testEject()
    await testIcon()
    await testWorking()
    print(failedCount == 0 ? "잠자기 시험 통과" : "잠자기 시험 실패 \(failedCount)건")
    exit(failedCount == 0 ? 0 : 1)
}
NSApplication.shared.run()
