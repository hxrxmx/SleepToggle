import AppKit
import Carbon
import ServiceManagement

struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    var keyLabel: String
    static let standard = Shortcut(keyCode: UInt32(kVK_ANSI_N),
                                   modifiers: UInt32(controlKey | optionKey | cmdKey), keyLabel: "N")
    var label: String {
        var value = ""
        if modifiers & UInt32(controlKey) != 0 { value += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { value += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { value += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { value += "⌘" }
        return value + keyLabel
    }
    static func capture(_ event: NSEvent) -> Shortcut? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !flags.intersection([.command, .control, .option]).isEmpty else { return nil }
        var carbon: UInt32 = 0
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.option) { carbon |= UInt32(optionKey) }
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        let label = event.keyCode == UInt16(kVK_Space) ? "Space" :
            (event.charactersIgnoringModifiers?.uppercased() ?? "Key \(event.keyCode)")
        guard !label.isEmpty else { return nil }
        return Shortcut(keyCode: UInt32(event.keyCode), modifiers: carbon, keyLabel: label)
    }
}

struct HelperStatus {
    let sequence: UInt64
    let enabled: Bool
    let result: Int
    init?(_ text: String) {
        let fields = text.split(whereSeparator: \.isWhitespace)
        guard fields.count == 3, let sequence = UInt64(fields[0]),
              let state = Int(fields[1]), (0...1).contains(state), let result = Int(fields[2]) else { return nil }
        self.sequence = sequence; self.enabled = state == 1; self.result = result
    }
}

func parsePowerState(_ text: String) -> Bool? {
    guard text.contains("System-wide power settings:") else { return nil }
    for line in text.components(separatedBy: .newlines) {
        let fields = line.split(whereSeparator: \.isWhitespace)
        if fields.first == "SleepDisabled" {
            guard fields.count >= 2, fields[1] == "0" || fields[1] == "1" else { return nil }
            return fields[1] == "1"
        }
    }
    return false
}

func shellQuote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
func appleScriptQuote(_ text: String) -> String {
    "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

func run(_ executable: String, _ arguments: [String]) throws -> (Int32, String) {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = pipe; process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

enum PowerError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let message) = self { return message }; return nil }
}

final class PowerSession {
    let directory: URL
    private var sequence: UInt64 = 0
    private var ready = false
    private var failed = false
    private(set) var hasAuthorizedHelper = false
    var isReady: Bool { ready }
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("SleepToggle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
    }
    private func readStatus() -> HelperStatus? {
        guard let text = try? String(contentsOf: directory.appendingPathComponent("status"), encoding: .utf8) else { return nil }
        return HelperStatus(text)
    }
    private func waitForStatus(_ wanted: UInt64) throws -> HelperStatus {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let status = readStatus(), status.sequence == wanted {
                guard status.result == 0 else { throw PowerError.message("macOS could not apply the sleep setting (code \(status.result)).") }
                return status
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        ready = false; failed = true
        throw PowerError.message("The power helper did not respond. Quit SleepToggle and reopen it. The watchdog restores normal sleep when the app exits.")
    }
    private func authorizeIfNeeded() throws {
        guard !failed else { throw PowerError.message("The power helper is unavailable. Quit SleepToggle and reopen it.") }
        if ready { return }
        guard let binary = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("power-helper"),
              FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw PowerError.message("The power helper is missing. Rebuild or reinstall the complete app.")
        }
        let rootDirectory = "/private/var/run/sleeptoggle-\(getuid())-\(UUID().uuidString)"
        let rootBinary = rootDirectory + "/power-helper"
        let invocation = [rootBinary, "--session", String(ProcessInfo.processInfo.processIdentifier), String(getuid()), directory.path]
            .map(shellQuote).joined(separator: " ")
        // Execute only a root-owned temporary copy. No sudoers rules, permanent
        // root service, stored passwords, or user-supplied power commands.
        let command = "set -eu; umask 077; " +
            "/bin/mkdir " + shellQuote(rootDirectory) + "; " +
            "/usr/bin/install -o root -g wheel -m 700 " + shellQuote(binary.path) + " " + shellQuote(rootBinary) + "; " +
            "(trap '' HUP; if " + invocation + "; then :; else /usr/bin/pmset -a disablesleep 0 || :; fi; " +
            "/bin/rm -f " + shellQuote(rootBinary) + "; /bin/rmdir " + shellQuote(rootDirectory) +
            ") </dev/null >/dev/null 2>&1 &"
        let script = "do shell script " + appleScriptQuote(command) + " with administrator privileges"
        let (code, output) = try run("/usr/bin/osascript", ["-e", script])
        guard code == 0 else {
            if output.contains("-128") { throw PowerError.message("Authorization canceled. Sleep prevention was not enabled.") }
            throw PowerError.message("Could not obtain authorization from macOS. " + output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        hasAuthorizedHelper = true
        do {
            let status = try waitForStatus(0)
            guard !status.enabled else { throw PowerError.message("Could not restore normal sleep before starting the session.") }
            ready = true
        } catch {
            ready = false; failed = true
            throw error
        }
    }
    func setEnabled(_ enabled: Bool) throws -> Bool {
        try authorizeIfNeeded()
        sequence += 1
        let request = "\(sequence) \(enabled ? 1 : 0)\n"
        let url = directory.appendingPathComponent("request")
        try request.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let status = try waitForStatus(sequence)
        guard status.enabled == enabled else { throw PowerError.message("The sleep setting does not match the requested state.") }
        return status.enabled
    }
    func removeTemporaryFiles() { try? FileManager.default.removeItem(at: directory) }
}

final class ShortcutRecorder: NSButton {
    var recording = false
    var current = Shortcut.standard
    var onCapture: ((Shortcut) -> Bool)?
    var onRecordingChange: ((Bool) -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) {
        recording = true; onRecordingChange?(true)
        title = "Press shortcut… (Esc to cancel)"
        window?.makeFirstResponder(self)
    }
    override func keyDown(with event: NSEvent) {
        guard recording else { super.keyDown(with: event); return }
        if event.keyCode == UInt16(kVK_Escape) { stopRecording(); return }
        guard let shortcut = Shortcut.capture(event) else { NSSound.beep(); return }
        if onCapture?(shortcut) == true { current = shortcut }
        stopRecording()
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if recording { keyDown(with: event); return true }
        return super.performKeyEquivalent(with: event)
    }
    private func stopRecording() {
        let wasRecording = recording
        recording = false; title = current.label
        if wasRecording { onRecordingChange?(false) }
    }
    override func resignFirstResponder() -> Bool { stopRecording(); return super.resignFirstResponder() }
}

enum StatusIcon {
    static let awake = make(crossedOut: false)
    static let normalSleep = make(crossedOut: true)
    static let switching = NSImage(systemSymbolName: "hourglass", accessibilityDescription: "Switching")?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))

    private static func make(crossedOut: Bool) -> NSImage? {
        guard let cup = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)) else { return nil }
        let image = NSImage(size: cup.size, flipped: false) { bounds in
            cup.draw(in: bounds)
            if crossedOut {
                let halfLength = (min(bounds.width, bounds.height) - 1) / 2
                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: bounds.midX - halfLength, y: bounds.midY + halfLength))
                slash.line(to: NSPoint(x: bounds.midX + halfLength, y: bounds.midY - halfLength))
                slash.lineCapStyle = .round
                // A transparent gap keeps the slash legible in both menu bar themes.
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .clear
                slash.lineWidth = 3
                slash.stroke()
                NSGraphicsContext.restoreGraphicsState()
                NSColor.black.setStroke()
                slash.lineWidth = 1.2
                slash.stroke()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var item: NSStatusItem!
    private var power: PowerSession?
    private var enabled = false
    private var busy = false
    private var quitting = false
    private var powerGeneration: UInt64 = 0
    private var queryInFlight = false
    private var startupChecked = false
    private var shortcut = Shortcut.standard
    private var hotKey: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var timer: Timer?
    private var settings: NSWindow?
    private var recorder: ShortcutRecorder?
    private var loginCheckbox: NSButton?
    private var soundsCheckbox: NSButton?
    private var toggleSound: NSSound?
    private let defaults = UserDefaults.standard

    func applicationDidFinishLaunching(_ notification: Notification) {
        // One GUI instance owns one power session.
        let siblings = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.ivan.SleepToggle")
        if siblings.contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            NSApp.terminate(nil); return
        }
        defaults.register(defaults: ["launchAtLoginWanted": true, "playToggleSounds": true])
        if let data = defaults.data(forKey: "shortcut"), let value = try? JSONDecoder().decode(Shortcut.self, from: data) { shortcut = value }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self; item.button?.action = #selector(statusClick(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateIcon()
        installHotKeyHandler()
        if !registerHotKey(shortcut) { alert("The shortcut \(shortcut.label) is already in use. Choose another in Settings.") }
        do { power = try PowerSession() } catch { alert(error.localizedDescription) }
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.refreshPowerState() }
        refreshPowerState()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke),
            name: NSWorkspace.didWakeNotification, object: nil)
        if defaults.bool(forKey: "launchAtLoginWanted"), !defaults.bool(forKey: "loginSetupAttempted"), installedInApplications {
            configureLogin(wanted: true, showErrors: false)
        }
    }

    private var installedInApplications: Bool {
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        return path.hasPrefix("/Applications/") || path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.path + "/Applications/")
    }
    private func updateIcon() {
        item.button?.image = busy
            ? StatusIcon.switching
            : (enabled ? StatusIcon.awake : StatusIcon.normalSleep)
        item.button?.image?.isTemplate = true
        let status = busy ? "Switching…" : (enabled ? "Keep Awake: On" : "Keep Awake: Off — normal sleep")
        item.button?.toolTip = "SleepToggle — \(status) · \(shortcut.label)\nClick to toggle; right-click for settings"
        item.button?.setAccessibilityLabel("SleepToggle — " + status)
    }
    @objc private func statusClick(_ sender: Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp { showMenu() } else { toggle() }
    }
    @objc func toggle() {
        changeMode(to: !enabled, playSound: true)
    }
    private func changeMode(to desired: Bool, playSound: Bool = false) {
        guard !busy, !quitting, let power = power else { return }
        let previous = enabled
        powerGeneration += 1
        busy = true; updateIcon()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try power.setEnabled(desired) }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.busy = false
                switch result {
                case .success(let state):
                    self.enabled = state
                    if playSound && state != previous { self.playToggleSound(enabled: state) }
                case .failure(let error): self.alert(error.localizedDescription)
                }
                self.updateIcon(); self.refreshPowerState()
            }
        }
    }
    private func playToggleSound(enabled: Bool) {
        guard defaults.bool(forKey: "playToggleSounds") else { return }
        toggleSound?.stop()
        toggleSound = NSSound(named: NSSound.Name(enabled ? "Tink" : "Pop"))
        toggleSound?.volume = 0.6
        toggleSound?.play()
    }
    @objc private func toggleSounds() {
        let wanted = !defaults.bool(forKey: "playToggleSounds")
        defaults.set(wanted, forKey: "playToggleSounds")
        soundsCheckbox?.state = wanted ? .on : .off
        if !wanted { toggleSound?.stop() }
    }
    private func refreshPowerState() {
        guard !busy, !quitting, !queryInFlight else { return }
        queryInFlight = true
        let generation = powerGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let response = try? run("/usr/bin/pmset", ["-g"])
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.queryInFlight = false
                guard !self.busy, !self.quitting, self.powerGeneration == generation,
                      let (code, output) = response, code == 0, let state = parsePowerState(output) else { return }
                self.enabled = state; self.updateIcon()
                if !self.startupChecked {
                    self.startupChecked = true
                    // Recover a setting left by an older command or a power loss.
                    // Authorization is needed only when the actual flag is ON.
                    if state { self.changeMode(to: false) }
                }
            }
        }
    }
    @objc private func woke() { refreshPowerState() }
    private func showMenu() {
        let menu = NSMenu()
        let toggleItem = NSMenuItem(title: enabled ? "Disable Keep Awake" : "Enable Keep Awake", action: #selector(toggle), keyEquivalent: "")
        toggleItem.target = self; toggleItem.isEnabled = !busy; menu.addItem(toggleItem)
        menu.addItem(.separator())
        let preferences = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        preferences.target = self; menu.addItem(preferences)
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self; login.state = loginState; menu.addItem(login)
        let sounds = NSMenuItem(title: "Play Toggle Sounds", action: #selector(toggleSounds), keyEquivalent: "")
        sounds.target = self; sounds.state = defaults.bool(forKey: "playToggleSounds") ? .on : .off; menu.addItem(sounds)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit SleepToggle", action: #selector(quit), keyEquivalent: "q")
        quit.target = self; quit.isEnabled = !busy; menu.addItem(quit)
        if let button = item.button { menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button) }
    }

    private func installHotKeyHandler() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context = context else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { owner.toggle() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
    }
    private func registerHotKey(_ value: Shortcut) -> Bool {
        if value == shortcut && hotKey != nil { return true }
        var replacement: EventHotKeyRef?
        let identifier = EventHotKeyID(signature: 0x534C5457, id: 1)
        let result = RegisterEventHotKey(value.keyCode, value.modifiers, identifier, GetApplicationEventTarget(), 0, &replacement)
        guard result == noErr else { return false }
        if let old = hotKey { UnregisterEventHotKey(old) }
        hotKey = replacement; shortcut = value
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: "shortcut") }
        updateIcon(); return true
    }

    private var loginState: NSControl.StateValue {
        switch SMAppService.mainApp.status {
        case .enabled: return .on
        case .requiresApproval: return .mixed
        default: return .off
        }
    }
    private func configureLogin(wanted: Bool, showErrors: Bool) {
        if wanted && !installedInApplications {
            if showErrors { alert("To launch at login, move SleepToggle.app to Applications, open it from there, and enable this option again.") }
            return
        }
        do {
            if wanted {
                if SMAppService.mainApp.status == .notRegistered { try SMAppService.mainApp.register() }
                if SMAppService.mainApp.status == .requiresApproval && showErrors { SMAppService.openSystemSettingsLoginItems() }
            } else { try SMAppService.mainApp.unregister() }
            defaults.set(wanted, forKey: "launchAtLoginWanted")
            defaults.set(true, forKey: "loginSetupAttempted")
        } catch { if showErrors { alert("Could not update the login item: " + error.localizedDescription) } }
        loginCheckbox?.state = loginState
    }
    @objc private func toggleLogin() {
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems(); return }
        configureLogin(wanted: SMAppService.mainApp.status != .enabled, showErrors: true)
    }

    @objc private func showSettings() {
        if let settings = settings { NSApp.activate(ignoringOtherApps: true); settings.makeKeyAndOrderFront(nil); return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 340),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "SleepToggle"; window.isReleasedWhenClosed = false; window.delegate = self; window.center()
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 15
        stack.translatesAutoresizingMaskIntoConstraints = false
        let heading = NSTextField(labelWithString: "Keep your Mac awake")
        heading.font = NSFont.systemFont(ofSize: 17, weight: .semibold); stack.addArrangedSubview(heading)
        let explanation = NSTextField(wrappingLabelWithString: "Click the cup or press your shortcut to toggle Keep Awake. A plain cup means on; a crossed-out cup means off. Works on battery with the lid closed.")
        stack.addArrangedSubview(explanation)
        let shortcutRow = NSStackView(); shortcutRow.orientation = .horizontal; shortcutRow.spacing = 12
        shortcutRow.addArrangedSubview(NSTextField(labelWithString: "Keyboard shortcut:"))
        let record = ShortcutRecorder(); record.current = shortcut; record.title = shortcut.label; record.bezelStyle = .rounded
        record.widthAnchor.constraint(equalToConstant: 230).isActive = true
        record.cell?.lineBreakMode = .byTruncatingTail
        record.onRecordingChange = { [weak self] recording in
            guard let self = self else { return }
            if recording {
                if let key = self.hotKey { UnregisterEventHotKey(key); self.hotKey = nil }
            } else if !self.registerHotKey(self.shortcut) {
                self.alert("Could not restore the keyboard shortcut. Choose another combination.")
            }
        }
        record.onCapture = { [weak self] value in
            guard let self = self else { return false }
            let result = self.registerHotKey(value)
            if !result { self.alert("The shortcut \(value.label) is already in use. Your previous shortcut has been kept.") }
            return result
        }
        recorder = record; shortcutRow.addArrangedSubview(record); stack.addArrangedSubview(shortcutRow)
        let login = NSButton(checkboxWithTitle: "Launch at login", target: self, action: #selector(toggleLogin))
        login.state = loginState; loginCheckbox = login; stack.addArrangedSubview(login)
        let sounds = NSButton(checkboxWithTitle: "Play sounds when toggling", target: self, action: #selector(toggleSounds))
        sounds.state = defaults.bool(forKey: "playToggleSounds") ? .on : .off
        soundsCheckbox = sounds; stack.addArrangedSubview(sounds)
        let note = NSTextField(wrappingLabelWithString: "Starts with sleep prevention off. The first toggle asks for your administrator password once per app session. While enabled,  → Sleep may be unavailable.")
        note.font = NSFont.systemFont(ofSize: 11); note.textColor = .secondaryLabelColor; stack.addArrangedSubview(note)
        let content = window.contentView!; content.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 22)])
        settings = window; NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
    }
    private func alert(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = "SleepToggle"; alert.informativeText = message; alert.addButton(withTitle: "OK"); alert.runModal()
    }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if busy { NSSound.beep(); return .terminateCancel }
        guard let power = power, power.isReady else { return .terminateNow }
        quitting = true; busy = true; updateIcon()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try power.setEnabled(false) }
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .success: self.enabled = false; NSApp.reply(toApplicationShouldTerminate: true)
                case .failure(let error):
                    self.quitting = false; self.busy = false; self.updateIcon(); self.alert(error.localizedDescription)
                    NSApp.reply(toApplicationShouldTerminate: false)
                }
            }
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        if let hotKey = hotKey { UnregisterEventHotKey(hotKey) }
        if let eventHandler = eventHandler { RemoveEventHandler(eventHandler) }
        // The helper also notices GUI death through kqueue and resets power.
        // Its private IPC directory is deliberately left until that cleanup.
        if power?.hasAuthorizedHelper != true { power?.removeTemporaryFiles() }
    }
}

if CommandLine.arguments.contains("--self-test") {
    func check(_ condition: @autoclosure () -> Bool, _ label: String) {
        guard condition() else { fputs("FAIL: \(label)\n", stderr); exit(1) }
        print("PASS: " + label)
    }
    check(Shortcut.standard.label == "⌃⌥⌘N", "default shortcut")
    check(parsePowerState("System-wide power settings:\n SleepDisabled 1\n") == true, "enabled power output")
    check(parsePowerState("System-wide power settings:\n SleepDisabled 0\n") == false, "disabled power output")
    check(parsePowerState("System-wide power settings:\nCurrently in use:\n sleep 0\n") == false, "absent flag means normal sleep")
    check(parsePowerState("permission denied") == nil, "invalid output is not an enabled state")
    check(HelperStatus("12 1 0\n")?.enabled == true, "helper acknowledgment")
    check(HelperStatus("12 -1 0\n") == nil, "invalid helper state rejected")
    check(HelperStatus("12 1 0 arbitrary") == nil, "extra helper fields rejected")
    check(shellQuote("a'b") == "'a'\\''b'", "shell quoting")
    let encoded = try JSONEncoder().encode(Shortcut.standard)
    let decoded = try JSONDecoder().decode(Shortcut.self, from: encoded)
    check(decoded == Shortcut.standard, "shortcut persistence")
    exit(0)
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
