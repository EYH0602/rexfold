import AppKit
import Foundation
#if GHOSTTY_MODULE_libghostty
import libghostty
#else
import GhosttyKit
#endif

// Minimal standalone macOS AppKit spike verifying GhosttyKit (libghostty-internal)
// embedding on macOS with two split terminal surfaces.

// MARK: - Nonisolated C Callbacks (Swift 6 Strict Concurrency)
//
// Ghostty invokes runtime callbacks (notably wakeup_cb and action_cb) from
// background IO/render threads. Declaring them as closures inside a @MainActor
// type causes Swift 6 to emit `_swift_task_checkIsolatedSwift` traps at runtime
// (SIGTRAP / _dispatch_assert_queue_fail). Keeping them as top-level free
// functions avoids implicit @MainActor isolation.

private final class HostBox: @unchecked Sendable {
    var host: GhosttyHost?
}

private func ghosttyWakeupCallback(_ userdata: UnsafeMutableRawPointer?) {
    guard let userdata else { return }
    let raw = UInt(bitPattern: userdata)
    DispatchQueue.main.async {
        guard let ptr = UnsafeMutableRawPointer(bitPattern: raw) else { return }
        let box = Unmanaged<HostBox>.fromOpaque(ptr).takeUnretainedValue()
        MainActor.assumeIsolated {
            if let app = box.host?.app {
                ghostty_app_tick(app)
            }
        }
    }
}

private func ghosttyActionCallback(
    _ app: ghostty_app_t,
    _ target: ghostty_target_s,
    _ action: ghostty_action_s
) -> Bool {
    switch action.tag {
    case GHOSTTY_ACTION_RENDER,
         GHOSTTY_ACTION_CELL_SIZE,
         GHOSTTY_ACTION_SCROLLBAR,
         GHOSTTY_ACTION_MOUSE_SHAPE,
         GHOSTTY_ACTION_MOUSE_VISIBILITY,
         GHOSTTY_ACTION_COLOR_CHANGE,
         GHOSTTY_ACTION_PWD,
         GHOSTTY_ACTION_SET_TITLE,
         GHOSTTY_ACTION_SET_TAB_TITLE:
        return true
    case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
        let code = action.action.child_exited.exit_code
        let surfacePtr = target.tag == GHOSTTY_TARGET_SURFACE ? UInt(bitPattern: target.target.surface) : 0
        DispatchQueue.main.async {
            if let surface = UnsafeMutableRawPointer(bitPattern: surfacePtr),
               let ud = ghostty_surface_userdata(surface) {
                MainActor.assumeIsolated {
                    let view = Unmanaged<TerminalSurfaceView>.fromOpaque(ud).takeUnretainedValue()
                    NSLog("[GhosttySpike] Child exited on %@ (code=%u)", view.paneLabel, code)
                }
            }
        }
        return true
    default:
        return false
    }
}

private func ghosttyReadClipboardCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ location: ghostty_clipboard_e,
    _ state: UnsafeMutableRawPointer,
    _ mimes: UnsafePointer<UnsafePointer<CChar>>,
    _ mimesLen: Int,
    _ list: Bool
) -> ghostty_clipboard_read_result_e {
    guard let userdata else { return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED }
    let wantsPlain = mimesLen == 0 || (0..<mimesLen).contains { i in
        String(cString: mimes[i]) == "text/plain"
    }
    guard wantsPlain else { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }
    let udAddr = UInt(bitPattern: userdata)
    let stateAddr = UInt(bitPattern: state)
    return MainActor.assumeIsolated {
        guard let udPtr = UnsafeMutableRawPointer(bitPattern: udAddr),
              let statePtr = UnsafeMutableRawPointer(bitPattern: stateAddr) else {
            return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
        }
        let view = Unmanaged<TerminalSurfaceView>.fromOpaque(udPtr).takeUnretainedValue()
        guard let surface = view.surface else { return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED }
        guard let str = NSPasteboard.general.string(forType: .string), !str.isEmpty else {
            return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE
        }
        let data = Data(str.utf8)
        "text/plain".withCString { mimePtr in
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                var item = ghostty_clipboard_content_s(mime: mimePtr, data: base, len: data.count)
                withUnsafePointer(to: &item) { itemPtr in
                    var complete = ghostty_clipboard_complete_s(
                        contents: itemPtr,
                        contents_len: 1,
                        available: nil,
                        available_len: 0,
                        confirmed: false,
                        remember: false
                    )
                    ghostty_surface_complete_clipboard_request(surface, &complete, statePtr)
                }
            }
        }
        return GHOSTTY_CLIPBOARD_READ_STARTED
    }
}

private func ghosttyConfirmReadClipboardCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ confirm: UnsafePointer<ghostty_clipboard_confirm_s>,
    _ state: UnsafeMutableRawPointer,
    _ request: ghostty_clipboard_request_e
) {
    guard let userdata else { return }
    let udAddr = UInt(bitPattern: userdata)
    let stateAddr = UInt(bitPattern: state)
    MainActor.assumeIsolated {
        guard let udPtr = UnsafeMutableRawPointer(bitPattern: udAddr),
              let statePtr = UnsafeMutableRawPointer(bitPattern: stateAddr) else { return }
        let view = Unmanaged<TerminalSurfaceView>.fromOpaque(udPtr).takeUnretainedValue()
        if let surface = view.surface {
            ghostty_surface_deny_clipboard_request(surface, statePtr)
        }
    }
}

private func ghosttyWriteClipboardCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ location: ghostty_clipboard_e,
    _ content: UnsafePointer<ghostty_clipboard_content_s>,
    _ len: Int,
    _ confirm: Bool
) {
    guard len > 0 else { return }
    var copied: String?
    for i in 0..<len {
        let entry = content[i]
        if String(cString: entry.mime) == "text/plain" {
            let bytes = Data(bytes: entry.data, count: entry.len)
            copied = String(data: bytes, encoding: .utf8)
            break
        }
    }
    if let copied {
        DispatchQueue.main.async {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(copied, forType: .string)
        }
    }
}

private func ghosttyCloseSurfaceCallback(_ userdata: UnsafeMutableRawPointer?, _ processAlive: Bool) {
    guard let userdata else { return }
    let raw = UInt(bitPattern: userdata)
    DispatchQueue.main.async {
        guard let ptr = UnsafeMutableRawPointer(bitPattern: raw) else { return }
        MainActor.assumeIsolated {
            let view = Unmanaged<TerminalSurfaceView>.fromOpaque(ptr).takeUnretainedValue()
            NSLog("[GhosttySpike] close_surface_cb on %@ (processAlive=%d)", view.paneLabel, processAlive ? 1 : 0)
        }
    }
}

// MARK: - Ghostty Runtime Host

@MainActor
final class GhosttyHost {
    let config: ghostty_config_t
    let app: ghostty_app_t
    private let configFileURL: URL

    private init(config: ghostty_config_t, app: ghostty_app_t, configFileURL: URL) {
        self.config = config
        self.app = app
        self.configFileURL = configFileURL
    }

    static func create() -> GhosttyHost? {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("regroup-ghostty-spike-\(getpid())")
        try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let configFileURL = tmpDir.appendingPathComponent("config")

        let spikeConfig = """
        background = 131417
        foreground = d5dae2
        cursor-color = 8aa4c8
        selection-background = 283142
        selection-foreground = e8edf5
        font-size = 13
        window-padding-x = 16
        window-padding-y = 14
        window-padding-balance = true
        cursor-style = block
        cursor-style-blink = false
        shell-integration = none
        confirm-close-surface = false
        palette = 0=#1d2026
        palette = 1=#d06c70
        palette = 2=#7fae8b
        palette = 3=#d1b077
        palette = 4=#7c9ec7
        palette = 5=#a88ec2
        palette = 6=#6eaeb0
        palette = 7=#b8c0cc
        palette = 8=#565f6e
        palette = 9=#de8488
        palette = 10=#97c4a1
        palette = 11=#dfc28f
        palette = 12=#94b5db
        palette = 13=#be9fd6
        palette = 14=#86c5c7
        palette = 15=#e4e9f0
        """
        do {
            try spikeConfig.write(to: configFileURL, atomically: true, encoding: .utf8)
        } catch {
            NSLog("Failed to write spike config: \(error)")
            return nil
        }

        guard let cfg = ghostty_config_new() else {
            NSLog("ghostty_config_new failed")
            return nil
        }
        configFileURL.path.withCString { pathPtr in
            ghostty_config_load_file(cfg, pathPtr)
        }
        ghostty_config_finalize(cfg)

        let box = HostBox()
        let boxPtr = Unmanaged.passRetained(box).toOpaque()

        var runtime = ghostty_runtime_config_s(
            userdata: boxPtr,
            supports_selection_clipboard: false,
            wakeup_cb: ghosttyWakeupCallback,
            action_cb: ghosttyActionCallback,
            read_clipboard_cb: ghosttyReadClipboardCallback,
            confirm_read_clipboard_cb: ghosttyConfirmReadClipboardCallback,
            write_clipboard_cb: ghosttyWriteClipboardCallback,
            close_surface_cb: ghosttyCloseSurfaceCallback
        )

        guard let app = ghostty_app_new(&runtime, cfg) else {
            Unmanaged<HostBox>.fromOpaque(boxPtr).release()
            ghostty_config_free(cfg)
            NSLog("ghostty_app_new failed")
            return nil
        }

        let host = GhosttyHost(config: cfg, app: app, configFileURL: configFileURL)
        box.host = host
        ghostty_app_set_focus(app, NSApp.isActive)
        ghostty_app_set_color_scheme(app, GHOSTTY_COLOR_SCHEME_DARK)
        return host
    }
}

// MARK: - Minimal Terminal Surface NSView

@MainActor
final class TerminalSurfaceView: NSView {
    let paneLabel: String
    private(set) var surface: ghostty_surface_t?
    private let host: GhosttyHost
    private let command: String
    private var isFocused = false

    override var acceptsFirstResponder: Bool { true }

    init(host: GhosttyHost, paneLabel: String, command: String, frame: NSRect) {
        self.host = host
        self.paneLabel = paneLabel
        self.command = command
        super.init(frame: frame)
        // NOTE: Do NOT set wantsLayer = true here. Ghostty's Metal renderer attaches
        // its own IOSurfaceLayer to `view.layer` before setting `view.wantsLayer = true`.
        createSurface()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func createSurface() {
        var cfg = ghostty_surface_config_new()
        cfg.platform_tag = GHOSTTY_PLATFORM_MACOS
        cfg.platform = ghostty_platform_u(
            macos: ghostty_platform_macos_s(nsview: Unmanaged.passUnretained(self).toOpaque())
        )
        cfg.userdata = Unmanaged.passUnretained(self).toOpaque()
        cfg.scale_factor = Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        cfg.font_size = 13.0
        cfg.wait_after_command = false
        cfg.context = GHOSTTY_SURFACE_CONTEXT_SPLIT

        let created: ghostty_surface_t? = command.withCString { cmdPtr in
            cfg.command = cmdPtr
            return ghostty_surface_new(host.app, &cfg)
        }
        self.surface = created
        if created == nil {
            NSLog("[GhosttySpike] Failed to create surface for %@", paneLabel)
        } else {
            updateSurfaceGeometry()
        }
    }

    func tearDown() {
        if let surface {
            ghostty_surface_free(surface)
            self.surface = nil
        }
    }

    func needsConfirmClose() -> Bool {
        guard let surface else { return false }
        return ghostty_surface_needs_confirm_quit(surface)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, let surface else { return }
        if let displayId = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            ghostty_surface_set_display_id(surface, displayId.uint32Value)
        }
        updateSurfaceGeometry()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let window {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = window.backingScaleFactor
            CATransaction.commit()
        }
        updateSurfaceGeometry()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateSurfaceGeometry()
    }

    private func updateSurfaceGeometry() {
        guard let surface, bounds.width > 1, bounds.height > 1 else { return }
        let fb = convertToBacking(bounds)
        let xScale = Double(fb.width / bounds.width)
        let yScale = Double(fb.height / bounds.height)
        ghostty_surface_set_content_scale(surface, xScale, yScale)
        ghostty_surface_set_size(surface, UInt32(max(1, fb.width.rounded())), UInt32(max(1, fb.height.rounded())))
        ghostty_surface_refresh(surface)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let surface {
            isFocused = true
            ghostty_surface_set_focus(surface, true)
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok, let surface {
            isFocused = false
            ghostty_surface_set_focus(surface, false)
        }
        return ok
    }

    private func ghosttyMods(from flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var raw: UInt32 = GHOSTTY_MODS_NONE.rawValue
        if flags.contains(.shift) { raw |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { raw |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { raw |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { raw |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { raw |= GHOSTTY_MODS_CAPS.rawValue }
        return ghostty_input_mods_e(raw)
    }

    override func keyDown(with event: NSEvent) {
        guard let surface else { return }
        let action: ghostty_input_action_e = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        let text = event.characters ?? ""
        text.withCString { ptr in
            let key = ghostty_input_key_s(
                action: action,
                mods: ghosttyMods(from: event.modifierFlags),
                consumed_mods: GHOSTTY_MODS_NONE,
                keycode: UInt32(event.keyCode),
                text: text.isEmpty ? nil : ptr,
                unshifted_codepoint: event.charactersIgnoringModifiers?.unicodeScalars.first?.value ?? 0,
                composing: false
            )
            _ = ghostty_surface_key(surface, key)
        }
    }

    override func keyUp(with event: NSEvent) {
        guard let surface else { return }
        let key = ghostty_input_key_s(
            action: GHOSTTY_ACTION_RELEASE,
            mods: ghosttyMods(from: event.modifierFlags),
            consumed_mods: GHOSTTY_MODS_NONE,
            keycode: UInt32(event.keyCode),
            text: nil,
            unshifted_codepoint: 0,
            composing: false
        )
        _ = ghostty_surface_key(surface, key)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let surface else { return }
        let pt = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, pt.x, bounds.height - pt.y, ghosttyMods(from: event.modifierFlags))
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, ghosttyMods(from: event.modifierFlags))
    }

    override func mouseUp(with event: NSEvent) {
        guard let surface else { return }
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, ghosttyMods(from: event.modifierFlags))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        let mods: ghostty_input_scroll_mods_t = event.hasPreciseScrollingDeltas ? 1 : 0
        ghostty_surface_mouse_scroll(surface, event.scrollingDeltaX, event.scrollingDeltaY, mods)
    }
}

// MARK: - Hairline Split View

@MainActor
final class CalmSplitView: NSSplitView {
    override var dividerThickness: CGFloat { 1.0 }
    override var dividerColor: NSColor {
        NSColor(srgbRed: 0x23 / 255.0, green: 0x26 / 255.0, blue: 0x2c / 255.0, alpha: 1.0)
    }
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var host: GhosttyHost?
    private var window: NSWindow?
    private var leftPane: TerminalSurfaceView?
    private var rightPane: TerminalSurfaceView?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let info = ghostty_info()
        let versionStr = String(bytes: Data(bytes: info.version, count: Int(info.version_len)), encoding: .utf8) ?? "unknown"
        NSLog("[GhosttySpike] ghostty_info version=%@ build_mode=%d", versionStr, info.build_mode.rawValue)

        guard let host = GhosttyHost.create() else {
            NSLog("[GhosttySpike] Host creation failed; exiting.")
            NSApp.terminate(nil)
            return
        }
        self.host = host

        let windowRect = NSRect(x: 0, y: 0, width: 1080, height: 640)
        let window = NSWindow(
            contentRect: windowRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "ReGroup — GhosttyKit Split Spike"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 0x13 / 255.0, green: 0x14 / 255.0, blue: 0x17 / 255.0, alpha: 1.0)
        window.isReleasedWhenClosed = false
        window.delegate = self

        let split = CalmSplitView(frame: NSRect(x: 0, y: 0, width: 1080, height: 604))
        split.isVertical = true
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false

        let scriptDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("regroup-ghostty-spike-\(getpid())")
        try? FileManager.default.createDirectory(at: scriptDir, withIntermediateDirectories: true)

        let leftScriptURL = scriptDir.appendingPathComponent("left.sh")
        let rightScriptURL = scriptDir.appendingPathComponent("right.sh")

        let leftScript = """
        #!/bin/sh
        clear
        printf '\\033[1;38;2;228;233;240mReGroup · Gate 0 Experiment A\\033[0m\\n'
        printf '\\033[38;2;124;134;150mPane 1 — GhosttyKit Metal + CoreText surface\\033[0m\\n\\n'
        printf '  ghostty     %s\\n' "\(versionStr)"
        printf '  tty         %s\\n' "$(tty)"
        printf '  pid         %s\\n' "$$"
        printf '  term        %s\\n' "$TERM"
        printf '  size        %s\\n\\n' "$(stty size 2>/dev/null || echo 'unknown')"
        printf '  palette     '
        for c in 1 2 3 4 5 6; do printf '\\033[4%sm   \\033[0m ' "$c"; done
        printf '\\n\\n'
        printf '\\033[38;2;124;134;150m  $ \\033[0m\\033[38;2;213;218;226mecho "Swift 6 strict concurrency OK"\\033[0m\\n'
        printf '  Swift 6 strict concurrency OK\\n\\n'
        exec /bin/zsh -f -i
        """

        let rightScript = """
        #!/bin/sh
        clear
        printf '\\033[1;38;2;228;233;240mSplit Surface · Independent PTY\\033[0m\\n'
        printf '\\033[38;2;124;134;150mPane 2 — Separate ghostty_surface_t\\033[0m\\n\\n'
        printf '  tty         %s\\n' "$(tty)"
        printf '  pid         %s\\n' "$$"
        printf '  size        %s\\n' "$(stty size 2>/dev/null || echo 'unknown')"
        printf '  backend     exec (no custom IO in ghostty.h)\\n'
        printf '  api         libghostty-internal\\n\\n'
        printf '  \\033[38;2;127;174;139m●\\033[0m Metal IOSurfaceLayer attached by Ghostty\\n'
        printf '  \\033[38;2;209;176;119m●\\033[0m opts.command forces wait-after-command=true\\n'
        printf '  \\033[38;2;124;158;199m●\\033[0m C callbacks must be nonisolated free functions\\n\\n'
        exec /bin/zsh -f -i
        """

        try? leftScript.write(to: leftScriptURL, atomically: true, encoding: .utf8)
        try? rightScript.write(to: rightScriptURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: leftScriptURL.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rightScriptURL.path)

        let leftPane = TerminalSurfaceView(host: host, paneLabel: "left", command: "/bin/sh '\(leftScriptURL.path)'", frame: NSRect(x: 0, y: 0, width: 540, height: 604))
        let rightPane = TerminalSurfaceView(host: host, paneLabel: "right", command: "/bin/sh '\(rightScriptURL.path)'", frame: NSRect(x: 0, y: 0, width: 540, height: 604))
        split.addArrangedSubview(leftPane)
        split.addArrangedSubview(rightPane)

        let root = NSView(frame: windowRect)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(srgbRed: 0x13 / 255.0, green: 0x14 / 255.0, blue: 0x17 / 255.0, alpha: 1.0).cgColor

        let header = NSTextField(labelWithString: "REGROUP  ·  GHOSTTYKIT SPLIT SPIKE")
        header.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        header.textColor = NSColor(srgbRed: 0x7c / 255.0, green: 0x86 / 255.0, blue: 0x96 / 255.0, alpha: 1.0)
        header.translatesAutoresizingMaskIntoConstraints = false

        let headerRule = NSView()
        headerRule.wantsLayer = true
        headerRule.layer?.backgroundColor = NSColor(srgbRed: 0x23 / 255.0, green: 0x26 / 255.0, blue: 0x2c / 255.0, alpha: 1.0).cgColor
        headerRule.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(header)
        root.addSubview(headerRule)
        root.addSubview(split)

        NSLayoutConstraint.activate([
            header.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            headerRule.topAnchor.constraint(equalTo: root.topAnchor, constant: 34),
            headerRule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerRule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            headerRule.heightAnchor.constraint(equalToConstant: 1),
            split.topAnchor.constraint(equalTo: headerRule.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        window.contentView = root
        window.center()
        split.setPosition(540, ofDividerAt: 0)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(leftPane)
        NSApp.activate(ignoringOtherApps: true)

        self.window = window
        self.leftPane = leftPane
        self.rightPane = rightPane
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if let app = host?.app {
            ghostty_app_set_focus(app, true)
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        if let app = host?.app {
            ghostty_app_set_focus(app, false)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func windowWillClose(_ notification: Notification) {
        leftPane?.tearDown()
        rightPane?.tearDown()
        leftPane = nil
        rightPane = nil
    }
}

@main
@MainActor
enum ReGroupGhosttySpikeMain {
    static func main() {
        let initResult = ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv)
        guard initResult == GHOSTTY_SUCCESS else {
            NSLog("ghostty_init failed with code %d", initResult)
            exit(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
