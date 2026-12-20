import AppKit
import Darwin
import Foundation
#if GHOSTTY_MODULE_libghostty
import libghostty
#else
import GhosttyKit
#endif

// MARK: - Nonisolated C Callbacks (Swift 6 Strict Concurrency)
//
// Ghostty calls runtime callbacks (notably wakeup_cb & action_cb) on background
// IO/render threads. Closures created inside @MainActor types trap with SIGTRAP
// (_swift_task_checkIsolatedSwift). Keep all C callbacks as top-level free functions.

private final class GhosttyHostBox: @unchecked Sendable {
    var host: GhosttyHost?
}

private func rgWakeupCallback(_ userdata: UnsafeMutableRawPointer?) {
    guard let userdata else { return }
    let raw = UInt(bitPattern: userdata)
    DispatchQueue.main.async {
        guard let ptr = UnsafeMutableRawPointer(bitPattern: raw) else { return }
        let box = Unmanaged<GhosttyHostBox>.fromOpaque(ptr).takeUnretainedValue()
        MainActor.assumeIsolated {
            if let app = box.host?.app {
                ghostty_app_tick(app)
            }
        }
    }
}

private func rgActionCallback(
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
        let surfaceAddr = target.tag == GHOSTTY_TARGET_SURFACE ? UInt(bitPattern: target.target.surface) : 0
        DispatchQueue.main.async {
            guard let surface = UnsafeMutableRawPointer(bitPattern: surfaceAddr),
                  let ud = ghostty_surface_userdata(surface) else { return }
            MainActor.assumeIsolated {
                let view = Unmanaged<GhosttyTerminalView>.fromOpaque(ud).takeUnretainedValue()
                view.handleChildExited(exitCode: code)
            }
        }
        return true
    default:
        return false
    }
}

private func rgReadClipboardCallback(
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
        let view = Unmanaged<GhosttyTerminalView>.fromOpaque(udPtr).takeUnretainedValue()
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

private func rgConfirmReadClipboardCallback(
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
        let view = Unmanaged<GhosttyTerminalView>.fromOpaque(udPtr).takeUnretainedValue()
        if let surface = view.surface {
            ghostty_surface_deny_clipboard_request(surface, statePtr)
        }
    }
}

private func rgWriteClipboardCallback(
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
            copied = String(data: Data(bytes: entry.data, count: entry.len), encoding: .utf8)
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

private func rgCloseSurfaceCallback(_ userdata: UnsafeMutableRawPointer?, _ processAlive: Bool) {
    guard let userdata else { return }
    let raw = UInt(bitPattern: userdata)
    DispatchQueue.main.async {
        guard let ptr = UnsafeMutableRawPointer(bitPattern: raw) else { return }
        MainActor.assumeIsolated {
            let view = Unmanaged<GhosttyTerminalView>.fromOpaque(ptr).takeUnretainedValue()
            view.handleCloseSurfaceRequest(processAlive: processAlive)
        }
    }
}

// MARK: - Ghostty Runtime Host

@MainActor
final class GhosttyHost {
    let config: ghostty_config_t
    let app: ghostty_app_t
    let runtimeDir: URL

    private init(config: ghostty_config_t, app: ghostty_app_t, runtimeDir: URL) {
        self.config = config
        self.app = app
        self.runtimeDir = runtimeDir
    }

    static func create() -> GhosttyHost? {
        let runtimeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("regroup-ghostty-\(getpid())")
        try? FileManager.default.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        let configURL = runtimeDir.appendingPathComponent("config")

        // Calm palette tuned to docs/ui-spec.md surfaces (#121317 active pane)
        let configText = """
        background = 121317
        foreground = d5dae2
        cursor-color = 8aa4c8
        cursor-style = block
        cursor-style-blink = false
        selection-background = 283142
        selection-foreground = e8edf5
        font-size = 12.5
        window-padding-x = 14
        window-padding-y = 12
        window-padding-balance = false
        shell-integration = none
        confirm-close-surface = false
        copy-on-select = false
        palette = 0=#1d2026
        palette = 1=#c97b7b
        palette = 2=#75a98f
        palette = 3=#c9a462
        palette = 4=#7aa2d8
        palette = 5=#a88ec2
        palette = 6=#6eaeb0
        palette = 7=#b8c0cc
        palette = 8=#565f6e
        palette = 9=#d69191
        palette = 10=#8ec0a6
        palette = 11=#d8b77a
        palette = 12=#94b5db
        palette = 13=#be9fd6
        palette = 14=#86c5c7
        palette = 15=#e4e9f0
        """
        do {
            try configText.write(to: configURL, atomically: true, encoding: .utf8)
        } catch {
            NSLog("[ReGroup] Failed to write Ghostty config: %@", error.localizedDescription)
            return nil
        }

        guard let cfg = ghostty_config_new() else {
            NSLog("[ReGroup] ghostty_config_new failed")
            return nil
        }
        configURL.path.withCString { ghostty_config_load_file(cfg, $0) }
        ghostty_config_finalize(cfg)

        let box = GhosttyHostBox()
        let boxPtr = Unmanaged.passRetained(box).toOpaque()

        var runtime = ghostty_runtime_config_s(
            userdata: boxPtr,
            supports_selection_clipboard: false,
            wakeup_cb: rgWakeupCallback,
            action_cb: rgActionCallback,
            read_clipboard_cb: rgReadClipboardCallback,
            confirm_read_clipboard_cb: rgConfirmReadClipboardCallback,
            write_clipboard_cb: rgWriteClipboardCallback,
            close_surface_cb: rgCloseSurfaceCallback
        )

        guard let app = ghostty_app_new(&runtime, cfg) else {
            Unmanaged<GhosttyHostBox>.fromOpaque(boxPtr).release()
            ghostty_config_free(cfg)
            NSLog("[ReGroup] ghostty_app_new failed")
            return nil
        }

        let host = GhosttyHost(config: cfg, app: app, runtimeDir: runtimeDir)
        box.host = host
        ghostty_app_set_focus(app, NSApp.isActive)
        ghostty_app_set_color_scheme(app, GHOSTTY_COLOR_SCHEME_DARK)
        return host
    }

    func setActive(_ active: Bool) {
        ghostty_app_set_focus(app, active)
    }
}

// MARK: - Ghostty Terminal NSView

@MainActor
final class GhosttyTerminalView: NSView {
    let paneKey: String
    private(set) var surface: ghostty_surface_t?
    private let host: GhosttyHost
    private let command: String
    private let pidFileURL: URL
    private let errFileURL: URL
    private var isSurfaceTornDown = false
    private var markedText = NSMutableAttributedString()
    private var keyTextAccumulator: [String]?

    var onFocusRequested: (() -> Void)?
    var onChildExited: ((UInt32, String?) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    init(host: GhosttyHost, paneKey: String, command: String, frame: NSRect) {
        self.host = host
        self.paneKey = paneKey
        self.command = command
        let safeKey = paneKey.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        let nonce = UUID().uuidString.prefix(8)
        self.pidFileURL = host.runtimeDir.appendingPathComponent("bridge-\(safeKey)-\(nonce).pid")
        self.errFileURL = host.runtimeDir.appendingPathComponent("bridge-\(safeKey)-\(nonce).err")
        super.init(frame: frame)
        // NOTE: Do NOT set wantsLayer = true here. Ghostty attaches its own
        // IOSurfaceLayer before setting wantsLayer = true (src/renderer/Metal.zig:97-108).
        createSurface()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func createSurface() {
        // Write a tiny executable launcher script so Ghostty's shell wrapper never
        // mangles semicolons, quotes, or redirections. Record PID so tearDown()
        // sends SIGTERM cleanly to the bridge, and capture stderr for exit reasons.
        let launchURL = host.runtimeDir.appendingPathComponent(
            "launch-\(pidFileURL.deletingPathExtension().lastPathComponent).sh"
        )
        let escapedPid = pidFileURL.path.replacingOccurrences(of: "'", with: "'\\''")
        let escapedErr = errFileURL.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        echo $$ > '\(escapedPid)'
        exec \(command) 2>'\(escapedErr)'
        """
        do {
            try script.write(to: launchURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launchURL.path)
        } catch {
            NSLog("[ReGroup] Failed to write launcher script: %@", error.localizedDescription)
        }
        let wrappedCommand = "/bin/sh '\(launchURL.path.replacingOccurrences(of: "'", with: "'\\''"))'"
        NSLog("[ReGroup] Spawning surface %@: %@", paneKey, command)

        var cfg = ghostty_surface_config_new()
        cfg.platform_tag = GHOSTTY_PLATFORM_MACOS
        cfg.platform = ghostty_platform_u(
            macos: ghostty_platform_macos_s(nsview: Unmanaged.passUnretained(self).toOpaque())
        )
        cfg.userdata = Unmanaged.passUnretained(self).toOpaque()
        cfg.scale_factor = Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        cfg.font_size = 12.5
        cfg.wait_after_command = false
        cfg.context = GHOSTTY_SURFACE_CONTEXT_SPLIT

        if let termKey = strdup("TERM"), let termVal = strdup("xterm-256color") {
            var envVars = [ghostty_env_var_s(key: termKey, value: termVal)]
            defer {
                free(termKey)
                free(termVal)
            }
            let created: ghostty_surface_t? = envVars.withUnsafeMutableBufferPointer { envBuf in
                cfg.env_vars = envBuf.baseAddress
                cfg.env_var_count = envBuf.count
                return wrappedCommand.withCString { cmdPtr in
                    cfg.command = cmdPtr
                    return ghostty_surface_new(host.app, &cfg)
                }
            }
            self.surface = created
        } else {
            self.surface = wrappedCommand.withCString { cmdPtr in
                cfg.command = cmdPtr
                return ghostty_surface_new(host.app, &cfg)
            }
        }
        if surface != nil {
            updateSurfaceGeometry()
        }
    }

    func handleChildExited(exitCode: UInt32) {
        let reason = Self.parseReason(from: errFileURL)
        let rawErr = (try? String(contentsOf: errFileURL, encoding: .utf8)) ?? "<none>"
        NSLog("[ReGroup] handleChildExited %@ code=%u err=%@", paneKey, exitCode, rawErr)
        onChildExited?(exitCode, reason)
    }

    func handleCloseSurfaceRequest(processAlive: Bool) {
        if !processAlive {
            handleChildExited(exitCode: 0)
        }
    }

    private static func parseReason(from url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = text.split(whereSeparator: \.isNewline).reversed()
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let reason = obj["reason"] as? String {
                return reason
            }
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    func tearDown() {
        guard !isSurfaceTornDown else { return }
        isSurfaceTornDown = true

        // Send SIGTERM to the bridge process first so it emits `terminal.release`
        // before Ghostty tears down the PTY.
        if let pidStr = try? String(contentsOf: pidFileURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = Int32(pidStr), pid > 0 {
            Darwin.kill(pid, SIGTERM)
            usleep(60_000) // brief 60ms grace window for clean terminal.release
        }
        try? FileManager.default.removeItem(at: pidFileURL)
        try? FileManager.default.removeItem(at: errFileURL)

        if let surface {
            ghostty_surface_free(surface)
            self.surface = nil
        }
    }

    func setVisualFocus(_ focused: Bool) {
        if let surface {
            ghostty_surface_set_focus(surface, focused)
        }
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

    func updateSurfaceGeometry() {
        guard let surface, bounds.width > 1, bounds.height > 1 else { return }
        let fb = convertToBacking(bounds)
        let xScale = Double(fb.width / bounds.width)
        let yScale = Double(fb.height / bounds.height)
        ghostty_surface_set_content_scale(surface, xScale, yScale)
        ghostty_surface_set_size(
            surface,
            UInt32(max(1, fb.width.rounded())),
            UInt32(max(1, fb.height.rounded()))
        )
        ghostty_surface_refresh(surface)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            setVisualFocus(true)
            onFocusRequested?()
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            setVisualFocus(false)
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

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Let app shortcuts (⌘T, ⌘W, ⌘D, ⌘K, ⌘Q, ⌘C, ⌘V, ⌘1..9, ⌘⇧[]) bubble cleanly.
        if event.modifierFlags.contains(.command) {
            return false
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard let surface else { return }
        let action: ghostty_input_action_e = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        let mods = ghosttyMods(from: event.modifierFlags)
        let markedBefore = markedText.length > 0

        keyTextAccumulator = []
        defer { keyTextAccumulator = nil }
        interpretKeyEvents([event])

        let composing = markedText.length > 0 || markedBefore
        syncPreedit(clearIfNeeded: markedBefore)

        if let list = keyTextAccumulator, !list.isEmpty {
            for text in list {
                text.withCString { ptr in
                    let key = ghostty_input_key_s(
                        action: action,
                        mods: mods,
                        consumed_mods: GHOSTTY_MODS_NONE,
                        keycode: UInt32(event.keyCode),
                        text: ptr,
                        unshifted_codepoint: event.charactersIgnoringModifiers?.unicodeScalars.first?.value ?? 0,
                        composing: false
                    )
                    _ = ghostty_surface_key(surface, key)
                }
            }
            return
        }

        let text = event.characters ?? ""
        text.withCString { ptr in
            let key = ghostty_input_key_s(
                action: action,
                mods: mods,
                consumed_mods: GHOSTTY_MODS_NONE,
                keycode: UInt32(event.keyCode),
                text: text.isEmpty ? nil : ptr,
                unshifted_codepoint: event.charactersIgnoringModifiers?.unicodeScalars.first?.value ?? 0,
                composing: composing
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
        onFocusRequested?()
        guard let surface else { return }
        let pt = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, pt.x, bounds.height - pt.y, ghosttyMods(from: event.modifierFlags))
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, ghosttyMods(from: event.modifierFlags))
    }

    override func mouseUp(with event: NSEvent) {
        guard let surface else { return }
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, ghosttyMods(from: event.modifierFlags))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let surface else { return }
        let pt = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, pt.x, bounds.height - pt.y, ghosttyMods(from: event.modifierFlags))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        let mods: ghostty_input_scroll_mods_t = event.hasPreciseScrollingDeltas ? 1 : 0
        ghostty_surface_mouse_scroll(surface, event.scrollingDeltaX, event.scrollingDeltaY, mods)
    }

    @IBAction func copy(_ sender: Any?) {
        guard let surface else { return }
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return }
        defer { ghostty_surface_free_text(surface, &text) }
        if let ptr = text.text {
            let str = String(bytes: Data(bytes: ptr, count: Int(text.text_len)), encoding: .utf8) ?? ""
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(str, forType: .string)
        }
    }

    @IBAction func paste(_ sender: Any?) {
        guard let surface, let str = NSPasteboard.general.string(forType: .string), !str.isEmpty else { return }
        let utf8 = Array(str.utf8)
        utf8.withUnsafeBytes { raw in
            if let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) {
                ghostty_surface_paste_text(surface, base, UInt(utf8.count))
            }
        }
    }

    private func syncPreedit(clearIfNeeded: Bool) {
        guard let surface else { return }
        if markedText.length > 0 {
            let str = markedText.string
            let len = str.utf8.count
            str.withCString { ghostty_surface_preedit(surface, $0, UInt(len)) }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }
}

extension GhosttyTerminalView: @MainActor NSTextInputClient {
    func hasMarkedText() -> Bool { markedText.length > 0 }
    func markedRange() -> NSRange { markedText.length > 0 ? NSRange(location: 0, length: markedText.length) : NSRange(location: NSNotFound, length: 0) }
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let attr = string as? NSAttributedString {
            markedText = NSMutableAttributedString(attributedString: attr)
        } else if let str = string as? String {
            markedText = NSMutableAttributedString(string: str)
        }
        if keyTextAccumulator == nil {
            syncPreedit(clearIfNeeded: true)
        }
    }

    func unmarkText() {
        if markedText.length > 0 {
            markedText.mutableString.setString("")
            syncPreedit(clearIfNeeded: true)
        }
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { 0 }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface else { return .zero }
        var x = 0.0, y = 0.0, w = 8.0, h = 16.0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        let viewRect = NSRect(x: x, y: bounds.height - y, width: w, height: max(h, 14))
        let winRect = convert(viewRect, to: nil)
        return window?.convertToScreen(winRect) ?? winRect
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let chars: String
        if let attr = string as? NSAttributedString {
            chars = attr.string
        } else if let str = string as? String {
            chars = str
        } else {
            return
        }
        unmarkText()
        if var acc = keyTextAccumulator {
            acc.append(chars)
            keyTextAccumulator = acc
        } else if let surface, !chars.isEmpty {
            let utf8 = Array(chars.utf8)
            utf8.withUnsafeBytes { raw in
                if let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) {
                    ghostty_surface_text(surface, base, UInt(utf8.count))
                }
            }
        }
    }

    override func doCommand(by selector: Selector) {
        // Swallow NSBeep for unbound selectors; keyDown handles raw encoding.
    }
}
