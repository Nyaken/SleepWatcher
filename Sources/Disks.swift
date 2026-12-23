import Foundation
import DiskArbitration
import Darwin.libproc

struct Volume {
    let url: URL
    let name: String
    let uuid: String?
}

func isTarget(path: String, isInternal: Bool?, testPrefix: String?) -> Bool {
    // 테스트 접두어가 /Volumes/ 아래 이름을 가리키지 않으면 아무것도 건드리지 않는다
    if let testPrefix {
        return testPrefix.hasPrefix("/Volumes/") && testPrefix != "/Volumes/" && path.hasPrefix(testPrefix)
    }
    // nil(디스크 이미지 등)은 대상이 아니다
    return isInternal == false && path.hasPrefix("/Volumes/")
}

// FileManager의 목록에는 방금 해제한 볼륨이 몇 ms 동안 남을 수 있어 커널에 직접 묻는다
func isMountPoint(_ path: String) -> Bool {
    var info = statfs()
    guard statfs(path, &info) == 0 else { return false }
    return withUnsafeBytes(of: &info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == path
}

func targetVolumes() -> [Volume] {
    let prefix = ProcessInfo.processInfo.environment["SLEEPWATCHER_TEST_PREFIX"]
    let keys: [URLResourceKey] = [.volumeIsInternalKey, .volumeNameKey, .volumeUUIDStringKey]
    let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: []) ?? []
    return urls.compactMap { url in
        let values = try? url.resourceValues(forKeys: Set(keys))
        guard isTarget(path: url.path, isInternal: values?.volumeIsInternal, testPrefix: prefix),
              isMountPoint(url.path) else { return nil }
        return Volume(url: url, name: values?.volumeName ?? url.lastPathComponent, uuid: values?.volumeUUIDString)
    }
}

// UUID가 없으면 BSD 이름으로 구분한다. 분리된 장치의 disk는 nil
func volumeID(_ disk: DADisk) -> String? {
    guard let description = DADiskCopyDescription(disk) as? [CFString: Any] else { return nil }
    if let uuid = description[kDADiskDescriptionVolumeUUIDKey] { return CFUUIDCreateString(nil, (uuid as! CFUUID)) as String }
    return DADiskGetBSDName(disk).map { String(cString: $0) }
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
