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
    var attached: Set<String> = []  // 연결된 디스크의 BSD 이름
    var heldUnmounted: Set<String> = []  // 잠들 때 이미 언마운트돼 있던 볼륨(volumeID). 잠든 동안 마운트를 막는다
    var warnings: [String] = [] { didSet { updateIcon() } }
    var remountTask: Task<Void, Never>?
    var asleep = false
    var diskSession: DASession?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        updateIcon()
        registerForPower()
        watchDisks()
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
    func watchDisks() {
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            warnings.append("디스크를 감시하지 못해 잠든 동안의 마운트 차단과 다시 마운트를 쓸 수 없습니다")
            return
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        // 이미 연결된 디스크는 마운트되지 않은 것까지 등록 직후에 모두 알려 온다
        DARegisterDiskAppearedCallback(session, nil, { disk, context in
            guard let bsd = bsdName(disk) else { return }
            MainActor.assumeIsolated {
                _ = Unmanaged<AppDelegate>.fromOpaque(context!).takeUnretainedValue().attached.insert(bsd)
            }
        }, context)
        DARegisterDiskDisappearedCallback(session, nil, { disk, context in
            guard let bsd = bsdName(disk) else { return }
            MainActor.assumeIsolated {
                let app = Unmanaged<AppDelegate>.fromOpaque(context!).takeUnretainedValue()
                app.attached.remove(bsd)
                app.updateIcon()
            }
        }, context)
        // 어디서 마운트하고 내리든 볼륨 경로가 바뀌므로 그때 아이콘을 맞춘다
        DARegisterDiskDescriptionChangedCallback(session, nil, [kDADiskDescriptionVolumePathKey] as CFArray, { _, _, context in
            MainActor.assumeIsolated { Unmanaged<AppDelegate>.fromOpaque(context!).takeUnretainedValue().updateIcon() }
        }, context)
        DARegisterDiskMountApprovalCallback(session, nil, { disk, context in
            guard let id = volumeID(disk) else { return nil }
            let refuse = MainActor.assumeIsolated {
                let app = Unmanaged<AppDelegate>.fromOpaque(context!).takeUnretainedValue()
                return app.asleep && (app.pending[id] != nil || app.heldUnmounted.contains(id))
            }
            guard refuse else { return nil }
            let status = DAReturn(truncatingIfNeeded: kDAReturnNotPermitted)
            return Unmanaged.passRetained(DADissenterCreate(kCFAllocatorDefault, status, nil))
        }, context)
        DASessionSetDispatchQueue(session, .main)
        diskSession = session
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
        // 내리기 전의 상태를 적는다. 깨지 않고 WillSleep이 또 와도 앞의 것은 남긴다
        heldUnmounted.formUnion(remountable().map(\.id))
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
        heldUnmounted = []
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

    // 장치는 연결된 채로 두고 내린다. 사용자가 고른 것이라 깨어나도 다시 마운트하지 않는다
    func unmountByUser(_ done: @escaping ([String]) -> Void) {
        let volumes = targetVolumes()
        unmountAll(volumes, timeout: TimeInterval(waitSeconds())) { failures in
            self.dropPending(volumes)
            done(failures)
        }
    }

    func dropPending(_ volumes: [Volume]) {
        for uuid in volumes.compactMap(\.uuid) { pending[uuid] = nil }
    }

    // 연결돼 있지만 마운트되지 않은 외장 볼륨. 마운트 상태는 알림 없이 바뀌므로 매번 새로 읽는다
    func remountable() -> [(id: String, name: String)] {
        guard let diskSession else { return [] }
        return attached
            .compactMap { DADiskCreateFromBSDName(kCFAllocatorDefault, diskSession, $0).flatMap(remountableVolume) }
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
        let (name, description) = !warnings.isEmpty ? ("menubar-warning", "SleepWatcher 경고")
            : targetVolumes().isEmpty ? ("menubar", "SleepWatcher, 마운트된 외장 디스크 없음")
            : ("menubar-mounted", "SleepWatcher, 외장 디스크 마운트됨")
        let image = Bundle.main.image(forResource: name)
        image?.isTemplate = true
        image?.accessibilityDescription = description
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
        let detached = remountable()
        if volumes.isEmpty && detached.isEmpty { add("연결된 외장 디스크 없음", nil) }
        for volume in volumes { add("\(volume.name) 추출", #selector(ejectOne)).representedObject = volume }
        add("모두 추출", volumes.isEmpty ? nil : #selector(ejectEverything))
        add("모두 언마운트", volumes.isEmpty ? nil : #selector(unmountEverything))
        menu.addItem(.separator())
        for entry in detached { add("\(entry.name) 다시 마운트", #selector(remountOne)).representedObject = entry }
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
        let mounted = targetVolumes()  // 같은 디스크의 다른 볼륨도 함께 내려간다
        Task {
            let failures = await eject(volumes)
            let left = localMountPoints()
            dropPending(mounted.filter { !left.contains($0.url.path) })
            if !failures.isEmpty { showAlert("추출하지 못했습니다", failures.joined(separator: "\n")) }
        }
    }

    @objc func unmountEverything() {
        unmountByUser { failures in
            if !failures.isEmpty { self.showAlert("언마운트하지 못했습니다", failures.joined(separator: "\n")) }
        }
    }

    @objc func remountOne(_ item: NSMenuItem) {
        guard let entry = item.representedObject as? (id: String, name: String) else { return }
        Task {
            // diskutil은 UUID와 BSD 이름을 모두 받는다
            if !(await remount(uuid: entry.id)) { showAlert("다시 마운트하지 못했습니다", "\(entry.name): 잠겨 있거나 손상된 디스크일 수 있습니다") }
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
