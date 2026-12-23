import AppKit
import DiskArbitration
import IOKit.pwr_mgt
import os
import ServiceManagement
import UserNotifications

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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    var statusItem: NSStatusItem!
    var rootPort: io_connect_t = 0
    var pending: [String: String] = [:]  // 볼륨 UUID -> 이름
    var attached: Set<String> = []  // 연결된 디스크의 BSD 이름
    var heldUnmounted: Set<String> = []  // 잠들 때 이미 언마운트돼 있던 볼륨(volumeID). 잠든 동안 마운트를 막는다
    var warnings: [String] = [] { didSet { updateIcon() } }
    var remountTask: Task<Void, Never>?
    // 메뉴에서 시작한 작업. 메뉴는 누르면 닫히므로 아이콘 옆 글자로 알린다
    var unmounting: String? { didSet { updateIcon() } }  // 누른 메뉴 항목의 제목
    var remounting: Set<String> = [] { didSet { updateIcon() } }  // volumeID
    var justRemoved: [Volume] = [] { didSet { updateIcon() } }  // "뽑아도 됩니다"를 보여 줄 볼륨
    var clearJustRemoved: Task<Void, Never>?
    var asleep = false
    // 시험 중에는 권한 요청과 실제 알림을 띄우지 않는다
    let notifications = ProcessInfo.processInfo.environment["SLEEPWATCHER_TEST_PREFIX"] == nil ? UNUserNotificationCenter.current() : nil
    lazy var notifySafeToRemove: ([Volume]) -> Void = postSafeToRemove
    var diskSession: DASession?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        updateIcon()
        registerForPower()
        watchDisks()
        notifications?.delegate = self
        notifications?.requestAuthorization(options: [.alert, .sound]) { @Sendable granted, error in
            logger.notice("알림 허용 \(granted), 오류 \(error?.localizedDescription ?? "없음", privacy: .public)")
        }
    }

    // 앱이 앞에 있을 때도 배너를 띄운다
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func postSafeToRemove(_ volumes: [Volume]) {
        for volume in volumes {
            let content = UNMutableNotificationContent()
            content.title = volume.name
            content.body = "이제 디스크를 뽑아도 됩니다"
            content.sound = .default
            notifications?.add(UNNotificationRequest(identifier: volume.notificationID, content: content, trigger: nil)) { @Sendable error in
                if let error { logger.error("알림 실패 \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    func volumesChanged() {
        updateIcon()
        // 다시 마운트된 디스크의 "뽑아도 됩니다"가 알림 센터에 남지 않게 한다
        notifications?.removeDeliveredNotifications(withIdentifiers: targetVolumes().map(\.notificationID))
    }

    // 실패가 있으면 같은 디스크의 다른 볼륨이 아직 마운트돼 있을 수 있어 뽑아도 된다고 하지 않는다
    func endUnmounting(_ volumes: [Volume], failed: Bool) {
        unmounting = nil
        guard !failed else { return }
        notifySafeToRemove(volumes)
        justRemoved = volumes
        clearJustRemoved?.cancel()
        clearJustRemoved = Task {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if !Task.isCancelled { justRemoved = [] }
        }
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
            MainActor.assumeIsolated { Unmanaged<AppDelegate>.fromOpaque(context!).takeUnretainedValue().volumesChanged() }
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
        unmounting = "모두 언마운트"
        unmountAll(volumes, timeout: TimeInterval(waitSeconds())) { failures in
            self.dropPending(volumes)
            self.endUnmounting(volumes, failed: !failures.isEmpty)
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
        statusItem?.button?.title = statusText()
        statusItem?.button?.toolTip = description
    }

    func progressText(_ title: String) -> String { title.hasSuffix("추출") ? "추출 중…" : "언마운트 중…" }

    func statusText() -> String {
        if let unmounting { return " " + progressText(unmounting) }
        if !remounting.isEmpty { return " 마운트 중…" }
        // 그사이 다시 마운트됐으면 뽑아도 된다고 하지 않는다
        guard !justRemoved.isEmpty, Set(localMountPoints()).isDisjoint(with: justRemoved.map(\.url.path)) else { return "" }
        // 다른 디스크가 아직 마운트돼 있으면 어느 것을 뽑아도 되는지 밝힌다
        return targetVolumes().isEmpty ? " 뽑아도 됩니다" : " \(justRemoved.map(\.name).joined(separator: ", ")) 뽑아도 됩니다"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        @discardableResult
        func add(_ title: String, _ action: Selector?) -> NSMenuItem {
            let progress = title == unmounting ? " (\(progressText(title)))" : ""
            let item = menu.addItem(withTitle: title + progress, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = action != nil
            return item
        }
        for warning in warnings { add(warning, nil) }
        if !warnings.isEmpty { menu.addItem(.separator()) }

        if unmounting != nil {
            add("아직 디스크를 뽑지 마세요", nil)
            menu.addItem(.separator())
        }
        let volumes = targetVolumes()
        let detached = remountable()
        let locked = volumes.isEmpty || unmounting != nil
        if volumes.isEmpty && detached.isEmpty { add("연결된 외장 디스크 없음", nil) }
        for volume in volumes { add("\(volume.name) 추출", locked ? nil : #selector(ejectOne)).representedObject = volume }
        add("모두 추출", locked ? nil : #selector(ejectEverything))
        add("모두 언마운트", locked ? nil : #selector(unmountEverything))
        menu.addItem(.separator())
        for entry in detached {
            let working = remounting.contains(entry.id)
            add("\(entry.name) 다시 마운트\(working ? "하는 중…" : "")", working || unmounting != nil ? nil : #selector(remountOne)).representedObject = entry
        }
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
        if let volume = item.representedObject as? Volume { ejectAndReport([volume], item.title) }
    }

    @objc func ejectEverything() { ejectAndReport(targetVolumes(), "모두 추출") }

    func ejectAndReport(_ volumes: [Volume], _ title: String) {
        let mounted = targetVolumes()  // 같은 디스크의 다른 볼륨도 함께 내려간다
        unmounting = title
        Task {
            let failures = await eject(volumes)
            let left = localMountPoints()
            let gone = mounted.filter { !left.contains($0.url.path) }
            dropPending(gone)
            endUnmounting(failures.isEmpty ? gone : volumes, failed: !failures.isEmpty)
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
        remounting.insert(entry.id)
        Task {
            // diskutil은 UUID와 BSD 이름을 모두 받는다
            let mounted = await remount(uuid: entry.id)
            remounting.remove(entry.id)
            if !mounted { showAlert("다시 마운트하지 못했습니다", "\(entry.name): 잠겨 있거나 손상된 디스크일 수 있습니다") }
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
