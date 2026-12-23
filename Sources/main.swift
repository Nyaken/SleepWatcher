import AppKit
import DiskArbitration
import IOKit.pwr_mgt
import os
import ServiceManagement

// IOKit의 kIOMessage 매크로는 Swift로 가져와지지 않는다
let messageCanSystemSleep: UInt32 = 0xE000_0270
let messageSystemWillSleep: UInt32 = 0xE000_0280
let messageSystemHasPoweredOn: UInt32 = 0xE000_0300

// macOS는 30초가 지나면 응답을 기다리지 않고 잠들므로 그보다 짧아야 한다
let waitChoices = [10, 20, 27]
let waitKey = "waitSeconds"

func waitSeconds() -> Int {
    let saved = UserDefaults.standard.integer(forKey: waitKey)
    return waitChoices.contains(saved) ? saved : 27
}

let logger = Logger(subsystem: "com.moabom-lab.SleepWatcher", category: "power")

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    var rootPort: io_connect_t = 0
    var pending: [String: String] = [:]  // 볼륨 UUID -> 이름
    var unmounted: [String: (name: String, disk: DADisk)] = [:]  // 메뉴에서 언마운트하거나 추출한 볼륨. 키는 volumeID
    var warnings: [String] = [] { didSet { updateIcon() } }
    var remountTask: Task<Void, Never>?
    var asleep = false
    var mountApproval: DASession?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        updateIcon()
        registerForPower()
        refuseMountsWhileAsleep()
    }

    func registerForPower() {
        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        rootPort = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(), &port, { context, _, message, argument in
            let id = Int(bitPattern: argument)
            MainActor.assumeIsolated {
                Unmanaged<AppDelegate>.fromOpaque(context!).takeUnretainedValue().handlePower(message, id)
            }
        }, &notifier)
        guard rootPort != 0, let port else {
            warnings.append("잠자기 감지를 시작하지 못했습니다")
            return
        }
        IONotificationPortSetDispatchQueue(port, .main)
    }

    // 다크 웨이크에서 다시 잡힌 디스크는 자동 마운트된 채 알림 없이 다시 잠들 수 있어, 잠든 동안에는 마운트를 거부한다
    func refuseMountsWhileAsleep() {
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            warnings.append("잠든 동안의 자동 마운트를 막지 못합니다")
            return
        }
        DARegisterDiskMountApprovalCallback(session, nil, { disk, context in
            guard let id = volumeID(disk) else { return nil }
            let refuse = MainActor.assumeIsolated {
                let app = Unmanaged<AppDelegate>.fromOpaque(context!).takeUnretainedValue()
                guard app.asleep else { return false }
                // 다시 연결되면 BSD 이름이 바뀔 수 있다. 콜백의 disk는 분리해도 설명이 남으므로 새로 만든다
                if let name = app.unmounted[id]?.name, let bsd = DADiskGetBSDName(disk),
                   let fresh = DADiskCreateFromBSDName(kCFAllocatorDefault, app.mountApproval!, bsd) {
                    app.unmounted[id] = (name, fresh)
                }
                return app.pending[id] != nil || app.unmounted[id] != nil
            }
            guard refuse else { return nil }
            let status = DAReturn(truncatingIfNeeded: kDAReturnNotPermitted)
            return Unmanaged.passRetained(DADissenterCreate(kCFAllocatorDefault, status, nil))
        }, Unmanaged.passUnretained(self).toOpaque())
        DASessionSetDispatchQueue(session, .main)
        mountApproval = session
    }

    func handlePower(_ message: UInt32, _ id: Int) {
        logger.notice("전원 메시지 \(String(message, radix: 16), privacy: .public)")
        switch message {
        case messageCanSystemSleep: IOAllowPowerChange(rootPort, id)
        case messageSystemWillSleep: unmountForPowerDown { IOAllowPowerChange(self.rootPort, id) }
        case messageSystemHasPoweredOn: startRemount()
        default: break
        }
    }

    // 잠자기와 종료 공통. 늦어도 설정한 대기 시간 뒤에는 done을 정확히 한 번 부른다
    func unmountForPowerDown(_ done: @escaping () -> Void) {
        asleep = true
        let remounting = remountTask
        remounting?.cancel()
        remountTask = nil
        warnings = []
        let finish = once(timeout: TimeInterval(waitSeconds()), done)
        unmountTargets {
            guard let remounting else { return finish() }
            Task {
                // 취소 전에 시작된 diskutil mount가 뒤늦게 붙인 볼륨을 한 번 더 내린다
                await remounting.value
                // 그사이 깨어났다면 사용 중일 수 있는 디스크를 내리지 않는다
                guard self.asleep else { return finish() }
                self.unmountTargets(finish)
            }
        }
    }

    func unmountTargets(_ done: @escaping () -> Void) {
        let volumes = targetVolumes()
        var problems: [String] = []
        for volume in volumes {
            if let uuid = volume.uuid {
                pending[uuid] = volume.name
            } else {
                problems.append("\(volume.name): UUID가 없어 자동으로 다시 마운트할 수 없습니다")
            }
        }
        unmountAll(volumes, timeout: TimeInterval(waitSeconds())) { failures in
            logger.notice("언마운트 대상 \(volumes.count), 실패 \(failures.count)")
            self.warnings += (problems + failures).filter { !self.warnings.contains($0) }
            done()
        }
    }

    func startRemount() {
        asleep = false
        remountTask?.cancel()
        remountTask = Task {
            for round in 0..<5 where !pending.isEmpty {
                if round > 0 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
                // 도는 중에 메뉴에서 언마운트한 볼륨은 건너뛴다
                for uuid in Array(pending.keys) where pending[uuid] != nil {
                    if Task.isCancelled { return }
                    let mounted = await remount(uuid: uuid)
                    // 다시 잠드는 중이면 pending에 남겨 둔다
                    if Task.isCancelled { return }
                    if mounted { pending[uuid] = nil }
                }
            }
            if Task.isCancelled { return }
            warnings += pending.values.map { "\($0): 다시 마운트하지 못했습니다 (분리되었거나 잠긴 디스크)" }
            pending = [:]
            remountTask = nil
        }
    }

    func disk(for volume: Volume) -> DADisk? {
        mountApproval.flatMap { DADiskCreateFromVolumePath(kCFAllocatorDefault, $0, volume.url as CFURL) }
    }

    // 해제한 뒤에는 경로로 disk를 만들 수 없어 먼저 만들어 둔다
    func identify(_ volumes: [Volume]) -> [(id: String, volume: Volume, disk: DADisk)] {
        volumes.compactMap { volume in
            disk(for: volume).flatMap { disk in volumeID(disk).map { (id: $0, volume: volume, disk: disk) } }
        }
    }

    // 장치는 연결된 채로 두고 내린다. 사용자가 고른 것이라 깨어나도 다시 마운트하지 않는다
    func unmountByUser(_ done: @escaping ([String]) -> Void) {
        let volumes = targetVolumes()
        let targets = identify(volumes)
        unmountAll(volumes, timeout: TimeInterval(waitSeconds())) { failures in
            for target in targets {
                self.unmounted[target.id] = (target.volume.name, target.disk)
                self.pending[target.id] = nil
            }
            done(failures)
        }
    }

    // 장치가 연결되어 있고 같은 볼륨이며 지금 마운트되지 않은 것
    func remountable(_ mounted: [Volume]) -> [(id: String, name: String)] {
        let mountedIDs = Set(mounted.compactMap { disk(for: $0).flatMap(volumeID) })
        return unmounted.filter { !mountedIDs.contains($0.key) && volumeID($0.value.disk) == $0.key }
            .map { (id: $0.key, name: $0.value.name) }
            .sorted { $0.name < $1.name }
    }

    // shortcut: 다른 앱이 시스템 종료를 취소해도 이 앱은 이미 끝난 뒤다, 문제가 되면 종료 취소 감지 추가
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let key = AEKeyword(kAEQuitReason)
        let reason = event?.attributeDescriptor(forKeyword: key) ?? event?.paramDescriptor(forKeyword: key)
        // 시스템 종료와 재시동만 해당. 일반 종료와 로그아웃은 언마운트하지 않는다
        let powerOff = [kAEShutDown, kAERestart, kAEShowShutdownDialog, kAEShowRestartDialog].map { OSType($0) }
        guard let code = reason?.enumCodeValue, powerOff.contains(code) else { return .terminateNow }
        unmountForPowerDown { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    func updateIcon() {
        let normal = warnings.isEmpty
        let image = Bundle.main.image(forResource: normal ? "menubar" : "menubar-warning")
        image?.isTemplate = true
        image?.accessibilityDescription = normal ? "SleepWatcher" : "SleepWatcher 경고"
        statusItem?.button?.image = image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        @discardableResult
        func add(_ title: String, _ action: Selector?) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = action != nil
            return item
        }
        for warning in warnings { add(warning, nil) }
        if !warnings.isEmpty { menu.addItem(.separator()) }

        let volumes = targetVolumes()
        let detached = remountable(volumes)
        if volumes.isEmpty && detached.isEmpty { add("연결된 외장 디스크 없음", nil) }
        for volume in volumes { add("\(volume.name) 추출", #selector(ejectOne)).representedObject = volume }
        add("모두 추출", volumes.isEmpty ? nil : #selector(ejectEverything))
        add("모두 언마운트", volumes.isEmpty ? nil : #selector(unmountEverything))
        menu.addItem(.separator())
        for entry in detached { add("\(entry.name) 다시 마운트", #selector(remountOne)).representedObject = entry.id }
        if !detached.isEmpty { menu.addItem(.separator()) }
        let waitMenu = NSMenu()
        for seconds in waitChoices {
            let item = waitMenu.addItem(withTitle: "최대 \(seconds)초", action: #selector(chooseWait), keyEquivalent: "")
            item.target = self
            item.tag = seconds
            item.state = seconds == waitSeconds() ? .on : .off
        }
        menu.addItem(withTitle: "언마운트 대기 시간", action: nil, keyEquivalent: "").submenu = waitMenu
        add("로그인 시 자동 실행", #selector(toggleLoginItem)).state = SMAppService.mainApp.status == .enabled ? .on : .off
        add("종료", #selector(quit))
    }

    @objc func ejectOne(_ item: NSMenuItem) {
        if let volume = item.representedObject as? Volume { ejectAndReport([volume]) }
    }

    @objc func ejectEverything() { ejectAndReport(targetVolumes()) }

    func ejectAndReport(_ volumes: [Volume]) {
        // 추출해도 연결이 남는 디스크가 있다. 같은 디스크의 다른 볼륨도 함께 내려가므로 전부 기억해 둔다
        let targets = identify(targetVolumes())
        Task {
            let failures = await eject(volumes)
            for target in targets where !isMountPoint(target.volume.url.path) {
                unmounted[target.id] = (target.volume.name, target.disk)
                pending[target.id] = nil
            }
            if !failures.isEmpty { showAlert("추출하지 못했습니다", failures.joined(separator: "\n")) }
        }
    }

    @objc func unmountEverything() {
        unmountByUser { failures in
            if !failures.isEmpty { self.showAlert("언마운트하지 못했습니다", failures.joined(separator: "\n")) }
        }
    }

    @objc func remountOne(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let name = unmounted[id]?.name else { return }
        Task {
            // diskutil은 UUID와 BSD 이름을 모두 받는다
            if !(await remount(uuid: id)) { showAlert("다시 마운트하지 못했습니다", "\(name): 잠겨 있거나 손상된 디스크일 수 있습니다") }
        }
    }

    @objc func chooseWait(_ item: NSMenuItem) { UserDefaults.standard.set(item.tag, forKey: waitKey) }

    @objc func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: break
            default: try service.register()
            }
        } catch {
            showAlert("로그인 항목을 변경하지 못했습니다", error.localizedDescription)
        }
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    @objc func quit() { NSApp.terminate(nil) }

    func showAlert(_ title: String, _ text: String) {
        // main 큐 블록 안에서 모달을 띄우면 창이 닫힐 때까지 잠자기 알림이 막힌다
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = title
                alert.informativeText = text
                alert.runModal()
            }
        }
    }
}

let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
