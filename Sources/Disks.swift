import Foundation
import DiskArbitration
import Darwin.libproc
import IOKit

struct Volume {
    let url: URL
    let name: String
    let uuid: String?
    var notificationID: String { uuid ?? name }
}

func isTarget(path: String, isInternal: Bool?, testPrefix: String?) -> Bool {
    // 테스트 접두어가 /Volumes/ 아래 이름을 가리키지 않으면 아무것도 건드리지 않는다
    if let testPrefix {
        return testPrefix.hasPrefix("/Volumes/") && testPrefix != "/Volumes/" && path.hasPrefix(testPrefix)
    }
    // nil(디스크 이미지 등)은 대상이 아니다
    return isInternal == false && path.hasPrefix("/Volumes/")
}

// 시스템이 쓰는 파티션. 차례로 EFI, Apple_Boot, Windows 복구
let systemContents: Set<String> = [
    "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
    "426F6F74-0000-11AA-AA11-00306543ECAC",
    "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC",
]
let systemRoles: Set<String> = ["Preboot", "Recovery", "VM", "Update"]  // APFS 볼륨 역할

// 연결돼 있지만 마운트되지 않아 "다시 마운트"에 올릴 볼륨인지
func isRemountable(name: String?, isInternal: Bool?, isMountable: Bool?, path: String?,
                   content: String?, roles: [String], testPrefix: String?) -> Bool {
    guard let name, !name.isEmpty, isMountable == true, path == nil,
          !systemContents.contains(content ?? ""), systemRoles.isDisjoint(with: roles) else { return false }
    // 마운트됐을 때의 경로로 isTarget과 같은 규칙을 적용한다. 시험 중에는 접두어만 본다
    return isTarget(path: "/Volumes/\(name)", isInternal: isInternal, testPrefix: testPrefix)
}

// FileManager의 목록은 마운트하거나 해제한 직후 몇 ms 동안 늦을 수 있어 커널에 직접 묻는다. 네트워크 볼륨은 뺀다
func localMountPoints() -> [String] {
    var list: UnsafeMutablePointer<statfs>?
    let count = Int(getmntinfo_r_np(&list, MNT_NOWAIT))
    guard count > 0, let list else { return [] }
    defer { free(list) }
    return UnsafeBufferPointer(start: list, count: count).filter { $0.f_flags & UInt32(MNT_LOCAL) != 0 }.map { entry in
        withUnsafeBytes(of: entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

func targetVolumes() -> [Volume] {
    let prefix = ProcessInfo.processInfo.environment["SLEEPWATCHER_TEST_PREFIX"]
    let keys: Set<URLResourceKey> = [.volumeIsInternalKey, .volumeNameKey, .volumeUUIDStringKey]
    return localMountPoints().compactMap { path in
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let values = try? url.resourceValues(forKeys: keys)
        guard isTarget(path: path, isInternal: values?.volumeIsInternal, testPrefix: prefix) else { return nil }
        return Volume(url: url, name: values?.volumeName ?? url.lastPathComponent, uuid: values?.volumeUUIDString)
    }
}

// UUID가 없으면 BSD 이름으로 구분한다. 분리된 장치의 disk는 nil
func volumeID(_ disk: DADisk) -> String? {
    guard let description = DADiskCopyDescription(disk) as? [CFString: Any] else { return nil }
    if let uuid = description[kDADiskDescriptionVolumeUUIDKey] { return CFUUIDCreateString(nil, (uuid as! CFUUID)) as String }
    return bsdName(disk)
}

func bsdName(_ disk: DADisk) -> String? { DADiskGetBSDName(disk).map { String(cString: $0) } }

// disk는 방금 만든 것이어야 한다. 콜백이 넘긴 DADisk는 설명이 그때 값으로 남는다
func remountableVolume(_ disk: DADisk) -> (id: String, name: String)? {
    guard let description = DADiskCopyDescription(disk) as? [CFString: Any] else { return nil }
    let media = DADiskCopyIOMedia(disk)
    defer { IOObjectRelease(media) }
    let roles = IORegistryEntryCreateCFProperty(media, "Role" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String]
    let name = description[kDADiskDescriptionVolumeNameKey] as? String
    guard isRemountable(name: name,
                        isInternal: description[kDADiskDescriptionDeviceInternalKey] as? Bool,
                        isMountable: description[kDADiskDescriptionVolumeMountableKey] as? Bool,
                        path: (description[kDADiskDescriptionVolumePathKey] as? URL)?.path,
                        content: description[kDADiskDescriptionMediaContentKey] as? String,
                        roles: roles ?? [],
                        testPrefix: ProcessInfo.processInfo.environment["SLEEPWATCHER_TEST_PREFIX"]),
          let name, let id = volumeID(disk) else { return nil }
    return (id, name)
}

func failureMessage(_ name: String, _ error: Error) -> String {
    let error = error as NSError
    var message = "\(name): \(error.localizedDescription)"
    if let pid = (error.userInfo[NSFileManagerUnmountDissentingProcessIdentifierErrorKey] as? NSNumber)?.int32Value {
        var buffer = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buffer, UInt32(buffer.count))
        let process = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        message += " (사용 중인 프로세스: \(process), PID \(pid))"
    }
    return message
}

// 완료와 시간 초과 중 먼저 온 쪽에서 done을 한 번만 부른다. main에서만 호출한다
func once(timeout: TimeInterval, _ done: @escaping () -> Void) -> () -> Void {
    var fired = false
    let fire = {
        if fired { return }
        fired = true
        done()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: fire)
    return fire
}

// shortcut: 시간 초과 뒤에 늦게 끝난 해제는 다시 마운트되지 않을 수 있다, 실제로 겪으면 완료 시점에 재마운트
// 장치는 연결된 채로 두고 마운트만 해제한다(강제 해제 없음). completion은 main에서 실패 목록을 받는다
func unmountAll(_ volumes: [Volume], timeout: TimeInterval, completion: @escaping ([String]) -> Void) {
    var waiting = Dictionary(uniqueKeysWithValues: volumes.map { ($0.url, $0.name) })
    var failures: [String] = []
    let finish = once(timeout: timeout) {
        completion(failures + waiting.values.map { "\($0): 마운트 해제 시간 초과" })
    }
    // 대상이 없어도 호출자가 반환한 뒤에 completion이 불려야 한다
    if volumes.isEmpty { DispatchQueue.main.async(execute: finish) }
    for volume in volumes {
        FileManager.default.unmountVolume(at: volume.url, options: [.withoutUI]) { error in
            DispatchQueue.main.async {
                waiting[volume.url] = nil
                if let error { failures.append(failureMessage(volume.name, error)) }
                if waiting.isEmpty { finish() }
            }
        }
    }
}

func eject(_ volumes: [Volume]) async -> [String] {
    var failures: [String] = []
    // 하나를 추출하면 같은 디스크의 다른 볼륨도 빠지므로 매번 다시 확인한다
    for volume in volumes where targetVolumes().contains(where: { $0.url == volume.url }) {
        do {
            try await FileManager.default.unmountVolume(at: volume.url, options: [.allPartitionsAndEjectDisk, .withoutUI])
        } catch {
            failures.append(failureMessage(volume.name, error))
        }
    }
    return failures
}

// shortcut: diskutil이 멈추면 재마운트 루프도 멈춘다, 실제로 겪으면 제한 시간 추가
func remount(uuid: String) async -> Bool {
    await withCheckedContinuation { continuation in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["mount", uuid]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
        do { try process.run() } catch { continuation.resume(returning: false) }
    }
}
