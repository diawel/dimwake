import AppKit
import IOKit
import IOKit.pwr_mgt
import os
import ServiceManagement

// Dimwake は互いを参照しない2つの機能からなる。
//   Awake: スリープ禁止（pmset disablesleep）。CapsLock かメニューで切り替える。
//   Lid:   スリープ禁止中に蓋が閉じたら、内蔵画面を暗くしてロックさせない。開いたらロックしてから明るさを戻す。
// Lid は Awake の状態を OS（IOPMrootDomain の SleepDisabled）から読むので、どちらも単独で成り立つ。

// MARK: - IOPMrootDomain

private func rootDomainBool(_ key: String) -> Bool {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != 0 else { return false }
    defer { IOObjectRelease(service) }
    guard let prop = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else { return false }
    return (prop.takeRetainedValue() as? Bool) ?? false
}

private func run(_ path: String, _ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

// MARK: - Awake

final class Awake {
    private static let sudoersPath = "/etc/sudoers.d/dimwake"
    private static let sudoersRule = "%admin ALL=(root) NOPASSWD: /usr/bin/pmset disablesleep 0, /usr/bin/pmset disablesleep 1\n"

    var isOn: Bool { rootDomainBool("SleepDisabled") }

    @discardableResult
    func set(_ on: Bool) -> Bool {
        let args = ["-n", "/usr/bin/pmset", "disablesleep", on ? "1" : "0"]
        if run("/usr/bin/sudo", args) { return true }
        guard installSudoersRule() else { return false }
        return run("/usr/bin/sudo", args)
    }

    private func installSudoersRule() -> Bool {
        let tmp = NSTemporaryDirectory() + "dimwake_sudoers"
        guard FileManager.default.createFile(atPath: tmp, contents: Self.sudoersRule.data(using: .utf8)) else { return false }
        let cmd = "/usr/sbin/visudo -c -f \(tmp) >/dev/null && " +
            "cp \(tmp) \(Self.sudoersPath) && chown root:wheel \(Self.sudoersPath) && " +
            "chmod 0440 \(Self.sudoersPath) && rm -f \(tmp)"
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \"\(cmd)\" with administrator privileges")?.executeAndReturnError(&error)
        return error == nil
    }
}

// MARK: - Lid

final class Lid {
    private var engaged = false
    private var dimmed = false          // engage で内蔵画面を暗くした
    private var restorePending = false  // ロック済み。内蔵画面が戻ったら明るさを戻す
    private let log = Logger(subsystem: "com.dimwake.app", category: "lid")
    private var savedBrightness: Float = 0.5
    private var assertion: IOPMAssertionID = 0
    private var notifyPort: IONotificationPortRef?
    private var notification: io_object_t = 0
    private var lockObserver: NSObjectProtocol?

    // kIOPMMessageClamshellStateChange = iokit_family_msg(sub_iokit_powermanagement, 0x100)
    private static let clamshellMessage: UInt32 = 0xE003_4100

    func start() {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        defer { IOObjectRelease(root) }
        notifyPort = port
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)
        IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { refcon, _, type, arg in
            guard type == Lid.clamshellMessage, let refcon else { return }
            // 引数の bit1（kClamshellSleepBit）: 今蓋を閉じたら眠る＝カーネルから見て外部モニターがない
            let causesSleep = UInt(bitPattern: arg) & 2 != 0
            Unmanaged<Lid>.fromOpaque(refcon).takeUnretainedValue().lidChanged(causesSleep: causesSleep)
        }, Unmanaged.passUnretained(self).toOpaque(), &notification)
        CGDisplayRegisterReconfigurationCallback({ id, flags, refcon in
            guard !flags.contains(.beginConfigurationFlag), let refcon else { return }
            Unmanaged<Lid>.fromOpaque(refcon).takeUnretainedValue().displaysChanged(added: flags.contains(.addFlag) ? id : nil)
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    func stop() {
        if notification != 0 { IOObjectRelease(notification); notification = 0 }
        if let notifyPort { IONotificationPortDestroy(notifyPort) }
        notifyPort = nil
        releaseDisplaySleep()
        if dimmed || restorePending { Brightness.set(savedBrightness) }
        engaged = false
    }

    // 判断には「物理的な外部モニターがあるか」をカーネルの判断（蓋の通知の引数）で使う。
    // 画面の一覧は当てにならない。Sill の仮想ディスプレイでも内蔵画面は消えるし、
    // クラムシェルでモニターを抜いても蓋を開けるまで一覧に残る（どちらも実測）。
    private func lidChanged(causesSleep: Bool) {
        let closed = rootDomainBool("AppleClamshellState")
        log.notice("lid closed=\(closed) causesSleep=\(causesSleep) builtin=\(Brightness.builtin != nil) sleepDisabled=\(rootDomainBool("SleepDisabled")) engaged=\(self.engaged)")
        if closed && causesSleep && !engaged && rootDomainBool("SleepDisabled") {
            // 蓋を閉じて外部モニターもない＝手元で誰も画面を見ていない。開けたときにロックする
            engage()
        } else if engaged && (!closed || !causesSleep) {
            // 開けた、または閉じたままモニターがつながった（純正でスリープから起こしたのと同じくロック画面を出す）
            disengage()
        }
    }

    private func displaysChanged(added: CGDirectDisplayID?) {
        if restorePending && Brightness.builtin != nil {
            log.notice("builtin back: restoring brightness")
            restorePending = false
            Brightness.set(savedBrightness)
        }
        // 閉じたままモニターを挿し直しても、カーネルの判断は開けるまで変わらない（実測）ので、画面が増えたことで見る。
        // Sill の仮想ディスプレイや、モニターを抜いたときに macOS が置く仮の画面は増えても無視する。
        if engaged, let added {
            let physical = Self.isPhysicalExternal(added)
            log.notice("display added id=\(added) vendor=\(CGDisplayVendorNumber(added), format: .hex) physical=\(physical)")
            if physical { disengage() }
        }
    }

    // 物理的な外部モニター＝外部のフレームバッファ（IOMobileFramebufferShim）に、同じメーカー番号の画面がつながっている。
    // ponytail: Apple Silicon のみ。Intel Mac では常に false になり、閉じたままの挿し直しではロックしない。
    private static func isPhysicalExternal(_ id: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsBuiltin(id) == 0 else { return false }
        let vendor = Int(CGDisplayVendorNumber(id))
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &iter) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iter) }
        while case let fb = IOIteratorNext(iter), fb != 0 {
            defer { IOObjectRelease(fb) }
            let prop = { (key: String) in IORegistryEntryCreateCFProperty(fb, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
            guard prop("external") as? Bool == true,
                  let attrs = prop("DisplayAttributes") as? [String: Any],
                  let product = attrs["ProductAttributes"] as? [String: Any],
                  product["LegacyManufacturerID"] as? Int == vendor else { continue }
            return true
        }
        return false
    }

    private func engage() {
        log.notice("engage builtin=\(Brightness.builtin != nil)")
        engaged = true
        // ponytail: 閉じている間に自動調整で明るさが上がっても戻さない。上がるようなら engage 中だけ明るさを監視する。
        if let b = Brightness.get() {
            if b > 0 { savedBrightness = b }
            Brightness.set(0)
            dimmed = true
        }
        // ディスプレイスリープ＝即ロックになる設定なので、閉じている間は画面を寝かせない（Sill からいつでも使える）
        IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Dimwake: lid closed, keeping the session unlocked for remote use" as CFString,
            &assertion
        )
    }

    private func disengage() {
        log.notice("disengage: locking")
        engaged = false
        releaseDisplaySleep()
        // ロック画面に切り替わってから明るさを戻し、中身を一瞬も映さない。内蔵画面がまだ戻っていなければ戻ったときに
        let restored = { [weak self] in
            guard let self, self.dimmed else { return }
            self.dimmed = false
            if Brightness.builtin != nil { Brightness.set(self.savedBrightness) } else { self.restorePending = true }
        }
        if Self.screenIsLocked { restored(); return }
        lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            restored()
            if let self, let o = self.lockObserver {
                DistributedNotificationCenter.default().removeObserver(o)
                self.lockObserver = nil
            }
        }
        lockScreen()
    }

    private static var screenIsLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private func releaseDisplaySleep() {
        if assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
    }

    private func lockScreen() {
        for path in [
            "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login",
            "/System/Library/PrivateFrameworks/login.framework/login",
        ] {
            guard let h = dlopen(path, RTLD_LAZY), let sym = dlsym(h, "SACLockScreenImmediate") else { continue }
            typealias Lock = @convention(c) () -> Void
            unsafeBitCast(sym, to: Lock.self)()
            return
        }
    }
}

// 内蔵画面の明るさ（DisplayServices private API）
enum Brightness {
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getFn = dlsym(handle, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: Get.self) }
    private static let setFn = dlsym(handle, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: Set.self) }

    static var builtin: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    static func get() -> Float? {
        guard let id = builtin, let getFn else { return nil }
        var b: Float = 0
        return getFn(id, &b) == 0 ? b : nil
    }

    static func set(_ value: Float) {
        guard let id = builtin, let setFn else { return }
        _ = setFn(id, value)
    }
}

// MARK: - CapsLock

/// CapsLock を F18 にリマップして押下を拾い、LED を外から制御する。
final class CapsLockKey {
    var onPress: () -> Void = {}
    var ledOn = false { didSet { applyLED() } }
    private(set) var enabled = false
    var needsPermission: Bool { enabled && eventTap == nil }

    private let capsLockSrc = 0x700000039
    private let f18Dst = 0x70000006D
    private let kVK_F18: Int64 = 0x4F
    private var eventTap: CFMachPort?
    private var hid: IOHIDManager?
    private var timer: DispatchSourceTimer?

    func enable() {
        guard !enabled else { return }
        enabled = true
        if !AXIsProcessTrusted() {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        }
        // 権限待ちと LED の維持を同じタイマーで回す（LED は OS に戻されることがある）
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(500))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if self.eventTap == nil && AXIsProcessTrusted() { self.startTap() }
            if self.eventTap != nil { self.applyLED() }
        }
        t.resume()
        timer = t
    }

    func disable() {
        guard enabled else { return }
        enabled = false
        timer?.cancel()
        timer = nil
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        setRemap(false)
        // LED を OS の CapsLock 状態に戻す
        setLED(CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift))
        if let hid { IOHIDManagerClose(hid, IOOptionBits(kIOHIDOptionsTypeNone)) }
        hid = nil
    }

    private func startTap() {
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                Unmanaged<CapsLockKey>.fromOpaque(refcon!).takeUnretainedValue().handle(type, event)
            },
            userInfo: me
        ) else { return }
        eventTap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [
            kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
            kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard,
        ] as CFDictionary)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        hid = m

        setRemap(true)
        applyLED()
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard event.getIntegerValueField(.keyboardEventKeycode) == kVK_F18 else {
            return Unmanaged.passUnretained(event)
        }
        if type == .keyDown { DispatchQueue.main.async { self.onPress() } }
        return nil
    }

    private func applyLED() {
        if enabled && eventTap != nil { setLED(ledOn) }
    }

    private func setLED(_ on: Bool) {
        guard let hid, let devices = IOHIDManagerCopyDevices(hid) as? Set<IOHIDDevice> else { return }
        for device in devices {
            guard let elements = IOHIDDeviceCopyMatchingElements(device, [
                kIOHIDElementUsagePageKey: kHIDPage_LEDs,
                kIOHIDElementUsageKey: kHIDUsage_LED_CapsLock,
            ] as CFDictionary, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement],
                  let element = elements.first else { continue }
            IOHIDDeviceSetValue(device, element, IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, element, 0, on ? 1 : 0))
        }
    }

    private func setRemap(_ on: Bool) {
        var mappings = readMappings().filter { $0["HIDKeyboardModifierMappingSrc"] != capsLockSrc }
        if on { mappings.append(["HIDKeyboardModifierMappingSrc": capsLockSrc, "HIDKeyboardModifierMappingDst": f18Dst]) }
        guard let data = try? JSONSerialization.data(withJSONObject: ["UserKeyMapping": mappings]),
              let json = String(data: data, encoding: .utf8) else { return }
        _ = run("/usr/bin/hidutil", ["property", "--set", json])
    }

    private func readMappings() -> [[String: Int]] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        p.arguments = ["property", "--get", "UserKeyMapping"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let array = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [[String: Any]] else { return [] }
        return array.compactMap {
            guard let s = $0["HIDKeyboardModifierMappingSrc"] as? Int, let d = $0["HIDKeyboardModifierMappingDst"] as? Int else { return nil }
            return ["HIDKeyboardModifierMappingSrc": s, "HIDKeyboardModifierMappingDst": d]
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let awake = Awake()
    private let lid = Lid()
    private let capsLock = CapsLockKey()
    private var statusItem: NSStatusItem!
    private let toggleItem = NSMenuItem(title: "Enable", action: #selector(toggle), keyEquivalent: "")
    private let capsLockItem = NSMenuItem(title: "Use CapsLock to Toggle", action: #selector(toggleCapsLock), keyEquivalent: "")
    private let permissionItem = NSMenuItem(title: "⚠ Grant Accessibility Permission…", action: #selector(openAccessibility), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        for item in [toggleItem, capsLockItem, permissionItem, loginItem] { item.target = self }
        menu.addItem(toggleItem)
        menu.addItem(.separator())
        menu.addItem(capsLockItem)
        menu.addItem(permissionItem)
        menu.addItem(.separator())
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu

        capsLock.onPress = { [weak self] in self?.toggle() }
        if UserDefaults.standard.bool(forKey: "capsLockToggle") { capsLock.enable() }

        // 前回落ちて disablesleep が残っていても、保存した状態に揃える
        awake.set(UserDefaults.standard.bool(forKey: "enabled"))
        lid.start()
        refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        lid.stop()
        awake.set(false)
        capsLock.disable()
    }

    func menuNeedsUpdate(_ menu: NSMenu) { refresh() }

    @objc private func toggle() {
        let on = !awake.isOn
        if awake.set(on) { UserDefaults.standard.set(on, forKey: "enabled") }
        refresh()
    }

    @objc private func toggleCapsLock() {
        capsLock.enabled ? capsLock.disable() : capsLock.enable()
        UserDefaults.standard.set(capsLock.enabled, forKey: "capsLockToggle")
        refresh()
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func toggleLogin() {
        let s = SMAppService.mainApp
        try? s.status == .enabled ? s.unregister() : s.register()
        refresh()
    }

    private func refresh() {
        let on = awake.isOn
        toggleItem.title = on ? "Disable" : "Enable"
        let image = NSImage(systemSymbolName: on ? "eye.fill" : "eye", accessibilityDescription: "Dimwake")
        image?.isTemplate = true
        statusItem.button?.image = image
        capsLock.ledOn = on
        capsLockItem.state = capsLock.enabled ? .on : .off
        permissionItem.isHidden = !capsLock.needsPermission
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
