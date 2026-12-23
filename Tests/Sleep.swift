
// test.sh가 Sources/main.swift의 마지막 줄(run)을 빼고 이 파일을 이어 붙여 빌드한다.
// 실제로 재우지 않고 delegate.handlePower를 직접 불러 잠자기와 깨어남을 흉내 낸다
import Darwin.libproc

// 접두어가 없으면 실제 외장 디스크를 내리게 되므로 여기서 죽는다
_ = ProcessInfo.processInfo.environment["SLEEPWATCHER_TEST_PREFIX"]!
let work = CommandLine.arguments[1]

@MainActor
func power(_ message: UInt32) { delegate.handlePower(message, 0) }

// 인자($0)로 받은 이미지를 뺐다가 다시 연결한다. USB 디스크가 다시 잡힌 상황
let replug = """
    device=$(hdiutil info | awk -v image="$0" '/^image-path/ { m = index($0, image) > 0 } m && /^\\/dev\\/disk[0-9]+[ \\t]/ { print $1; exit }')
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
    // 잠들기 전에 내려 둔 볼륨은 pending에 들어가지 않는다
    let outside = all.first { $0.name.hasSuffix("Q") }!
    let replugged = all.first { $0.name.hasSuffix("X") }!
    _ = await unmount([outside])
    // 해제 완료 직후에는 볼륨 목록에 아직 남아 있을 수 있다
    _ = await wait(10) { !names().contains(outside.name) }
    power(messageSystemWillSleep)
    let unmounted = await wait(30) { names().isEmpty }
    check(unmounted && delegate.pending.count == 3, "잠자기: 테스트 볼륨 해제 \(names()), pending \(delegate.pending.count)")

    for volume in all where volume.name != outside.name {
        let mounted = await remount(uuid: volume.uuid!)
        check(!mounted && !names().contains(volume.name), "잠든 동안: \(volume.name) diskutil mount 거부")
    }
    await shell(replug, "\(work)/\(replugged.name).dmg")
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    check(attachedImages() == images && !names().contains(replugged.name), "잠든 동안: 다시 연결된 디스크의 자동 마운트 거부")
    let mounted = await remount(uuid: outside.uuid!)
    check(mounted && names().contains(outside.name), "잠든 동안: pending에 없는 볼륨은 마운트 가능")

    power(messageSystemHasPoweredOn)
    let back = await wait(30) { names() == allNames && delegate.pending.isEmpty }
    check(back && delegate.warnings.isEmpty, "깨어남: 모두 다시 마운트 \(names()) \(delegate.warnings)")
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

Task { @MainActor in
    // applicationDidFinishLaunching이 끝나기를 기다린다
    _ = await wait(10) { delegate.statusItem != nil }
    testWaitSeconds()
    await testAsleepMounts()
    await testSlowRemount()
    print(failedCount == 0 ? "잠자기 시험 통과" : "잠자기 시험 실패 \(failedCount)건")
    exit(failedCount == 0 ? 0 : 1)
}
NSApplication.shared.run()
