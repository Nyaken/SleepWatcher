import Foundation

// 사용법: test.sh가 만든 디스크 이미지에 대해서만 실행한다. 인자: 작업 폴더, 앱 실행 파일
let work = CommandLine.arguments[1]
let appBinary = CommandLine.arguments[2]
let prefix = ProcessInfo.processInfo.environment["SLEEPWATCHER_TEST_PREFIX"]!

@MainActor
func remountAll(_ volumes: [Volume]) async -> Bool {
    var ok = true
    for volume in volumes {
        let mounted = await remount(uuid: volume.uuid ?? "")
        ok = ok && mounted
    }
    return ok
}

@MainActor
func testFilter() {
    check(isTarget(path: "/Volumes/A", isInternal: false, testPrefix: nil), "필터: 외장 디스크는 대상")
    check(!isTarget(path: "/Volumes/A", isInternal: true, testPrefix: nil), "필터: 내장 디스크 제외")
    check(!isTarget(path: "/Volumes/A", isInternal: nil, testPrefix: nil), "필터: nil 제외")
    check(!isTarget(path: "/", isInternal: false, testPrefix: nil), "필터: /Volumes 밖 제외")
    check(!isTarget(path: "/Volumes/A", isInternal: false, testPrefix: "/Volumes/SW"), "필터: 테스트 접두어 밖 제외")
    check(!isTarget(path: "/", isInternal: false, testPrefix: ""), "필터: 빈 접두어는 아무것도 대상 아님")
}

@MainActor
func testRemountableFilter() {
    func listed(name: String? = "A", isInternal: Bool? = false, isMountable: Bool? = true, path: String? = nil,
                content: String? = "Windows_NTFS", roles: [String] = [], testPrefix: String? = nil) -> Bool {
        isRemountable(name: name, isInternal: isInternal, isMountable: isMountable, path: path,
                      content: content, roles: roles, testPrefix: testPrefix)
    }
    check(listed(), "다시 마운트 판정: 언마운트된 외장 볼륨은 대상")
    check(!listed(isInternal: true) && !listed(isInternal: nil), "다시 마운트 판정: 내장 디스크와 nil 제외")
    check(!listed(path: "/Volumes/A"), "다시 마운트 판정: 마운트된 볼륨 제외")
    check(!listed(name: nil) && !listed(name: ""), "다시 마운트 판정: 이름 없는 볼륨 제외")
    check(!listed(isMountable: false) && !listed(isMountable: nil), "다시 마운트 판정: 마운트할 수 없는 볼륨 제외")
    check(!listed(content: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"), "다시 마운트 판정: EFI 제외")
    check(!listed(content: "426F6F74-0000-11AA-AA11-00306543ECAC") && !listed(content: "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC"),
          "다시 마운트 판정: Apple_Boot와 Windows 복구 제외")
    check(["Preboot", "Recovery", "VM", "Update"].allSatisfy { !listed(roles: [$0]) }, "다시 마운트 판정: 시스템 역할의 APFS 볼륨 제외")
    check(["Backup", "Data", "System"].allSatisfy { listed(roles: [$0]) }, "다시 마운트 판정: Backup, Data, System 역할은 대상")
    check(listed(name: "SW1A", isInternal: nil, testPrefix: "/Volumes/SW1") && listed(name: "SW1A", isInternal: true, testPrefix: "/Volumes/SW1"),
          "다시 마운트 판정: 시험 중에는 내장 여부와 무관하게 접두어 볼륨")
    check(!listed(name: "Samsung_T5", testPrefix: "/Volumes/SW1"), "다시 마운트 판정: 시험 중 접두어 밖의 외장 디스크 제외")
    check(!listed(testPrefix: "") && !listed(testPrefix: "/Volumes/"), "다시 마운트 판정: 빈 접두어는 아무것도 대상 아님")
}

@MainActor
func testTimeout() async {
    var calls = 0
    _ = once(timeout: 0.2) { calls += 1 }
    let fired = await wait(3) { calls == 1 }
    check(fired, "제한 시간: 완료 신호가 없어도 호출됨")
    var early = 0
    let finish = once(timeout: 0.2) { early += 1 }
    finish()
    try? await Task.sleep(nanoseconds: 500_000_000)
    check(early == 1, "제한 시간: 먼저 완료되면 한 번만 호출됨")
}

@MainActor
func testUnmountAndRemount() async {
    let before = targetVolumes()
    let images = attachedImages()
    check(before.count == 4 && before.allSatisfy { $0.uuid != nil }, "준비: 테스트 볼륨 4개, 모두 UUID 있음 \(names())")
    let failures = await unmount(before)
    check(failures.isEmpty && names().isEmpty, "자동 해제: APFS, ExFAT, HFS+ 모두 해제 \(failures)")
    check(attachedImages() == images, "자동 해제: 장치는 연결된 채로 남음")
    let remounted = await remountAll(before)
    check(remounted && names() == before.map(\.name).sorted(), "UUID로 다시 마운트 \(names())")
    let again = await remountAll(before)
    check(again, "이미 마운트된 볼륨의 재마운트도 성공")
}

@MainActor
func testBusy() async {
    let volume = targetVolumes().first { $0.name.hasSuffix("A") }!
    let file = volume.url.appendingPathComponent("busy.txt")
    try! Data("x".utf8).write(to: file)
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
    holder.arguments = ["-f", file.path]
    holder.standardOutput = FileHandle.nullDevice
    try! holder.run()
    try? await Task.sleep(nanoseconds: 1_000_000_000)
    let failures = await unmount([volume])
    check(names().contains(volume.name), "사용 중: 마운트 상태 유지")
    check(failures.count == 1 && failures[0].contains("tail, PID \(holder.processIdentifier)"),
          "사용 중: 막고 있는 프로세스 보고 \(failures)")
    let ejected = await eject([volume])
    check(names().contains(volume.name) && ejected.first?.contains("PID \(holder.processIdentifier)") == true,
          "사용 중: 수동 추출도 실패하고 프로세스 보고 \(ejected)")
    holder.terminate()
    _ = await wait(5) { !holder.isRunning }
}

func fourCC(_ text: String) -> OSType { text.utf8.reduce(0) { $0 << 8 | OSType($1) } }

// reason이 있으면 속성 또는 매개변수로 실어 보낸다(앱은 둘 다 읽어야 한다)
@MainActor
func sendQuit(to pid: pid_t, reason: String?, asParameter: Bool) throws {
    let event = NSAppleEventDescriptor(
        eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
        targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    if let reason {
        // 보내는 쪽의 자료형(enum/type)에 기대지 않는지 두 가지를 모두 보낸다
        let value = asParameter ? NSAppleEventDescriptor(typeCode: fourCC(reason)) : NSAppleEventDescriptor(enumCode: fourCC(reason))
        if asParameter {
            event.setParam(value, forKeyword: fourCC("why?"))
        } else {
            event.setAttribute(value, forKeyword: fourCC("why?"))
        }
    }
    _ = try event.sendEvent(options: .noReply, timeout: 5)
}

@MainActor
func testQuit(reason: String?, asParameter: Bool = false, unmounts: Bool) async {
    let volumes = targetVolumes()
    let label = reason.map { "'\($0)' 종료(\(asParameter ? "매개변수" : "속성"))" } ?? "일반 종료"
    let app = Process()
    app.executableURL = URL(fileURLWithPath: appBinary)
    try! app.run()
    defer { if app.isRunning { app.terminate() } }
    // 전원 알림 등록이 보이면 시작이 끝난 것이다
    let registered = await wait(10) {
        output("/usr/sbin/ioreg", ["-c", "IOPMrootDomain", "-r", "-l"]).contains("pid \(app.processIdentifier), SleepWatcher")
    }
    check(registered, "\(label): 앱이 시작되어 전원 알림에 등록됨")
    try? await Task.sleep(nanoseconds: 1_000_000_000)
    do {
        try sendQuit(to: app.processIdentifier, reason: reason, asParameter: asParameter)
    } catch {
        check(false, "\(label): Apple 이벤트 전송 실패 \(error)")
        return
    }
    let exited = await wait(30) { !app.isRunning }
    check(exited, "\(label): 프로세스 종료")
    if unmounts {
        check(names().isEmpty, "\(label): 볼륨 마운트 해제됨 \(names())")
        let remounted = await remountAll(volumes)
        check(remounted, "\(label): 확인 후 다시 마운트")
    } else {
        check(names() == volumes.map(\.name).sorted(), "\(label): 볼륨 마운트 유지 \(names())")
    }
}

@MainActor
func testEject() async {
    let first = targetVolumes().first { $0.name.hasSuffix("A") }!
    let single = await eject([first])
    check(single.isEmpty && !names().contains(first.name) && attachedImages() == 2, "수동 추출: 하나 추출하면 장치 분리 \(single)")
    let all = targetVolumes()
    let failures = await eject(all)
    check(failures.isEmpty, "모두 추출: 같은 이미지의 두 볼륨이 있어도 오류 없음 \(failures)")
    check(names().isEmpty && attachedImages() == 0, "모두 추출: 모든 장치 분리")
}

Task { @MainActor in
    testFilter()
    testRemountableFilter()
    await testTimeout()
    await testUnmountAndRemount()
    await testBusy()
    await testQuit(reason: "shut", unmounts: true)
    await testQuit(reason: "rest", asParameter: true, unmounts: true)
    await testQuit(reason: "rlgo", unmounts: false)
    await testQuit(reason: nil, unmounts: false)
    await testEject()
    print(failedCount == 0 ? "전체 통과" : "실패 \(failedCount)건")
    exit(failedCount == 0 ? 0 : 1)
}
dispatchMain()
