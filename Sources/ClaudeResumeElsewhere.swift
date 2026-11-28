import AppKit
import Darwin
import Foundation

/// Claude Code's in-TUI `/resume` picker refuses sessions that were started in
/// another directory: it prints "This session is from a different directory"
/// and copies `cd <dir> && claude --resume <id>` to the clipboard.
///
/// cmux's bundled `pbcopy` shim (Resources/bin/pbcopy) forwards that exact
/// command to the app via `claude.resume_elsewhere`, and cmux asks the user
/// which directory to resume in, then quits that Claude process and relaunches
/// it in the chosen directory. The choice mirrors OpenAI Codex CLI's resume
/// working-directory prompt (codex-rs/tui/src/cwd_prompt.rs, Apache-2.0):
/// "Use session directory" vs "Use current directory".
struct ClaudeResumeElsewhereRequest: Equatable {
    let sessionDirectory: String
    let sessionId: String

    private static let resumeMarker = " && claude --resume "

    /// Parses `cd <path> && claude --resume <session-uuid>` (the hint Claude
    /// Code copies). `<path>` must be absolute; one layer of matching quotes is
    /// stripped and anything shell-like is rejected. cmux re-quotes the path
    /// itself before typing it, so nothing from the clipboard runs as-is.
    static func parse(_ raw: String) -> ClaudeResumeElsewhereRequest? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("cd "), !text.contains("\n"),
              let marker = text.range(of: resumeMarker, options: .backwards),
              text.index(text.startIndex, offsetBy: 3) <= marker.lowerBound else { return nil }
        let rawId = text[marker.upperBound...].trimmingCharacters(in: .whitespaces)
        var path = text[text.index(text.startIndex, offsetBy: 3)..<marker.lowerBound].trimmingCharacters(in: .whitespaces)
        if path.count >= 2, let quote = path.first, quote == "'" || quote == "\"", path.last == quote {
            path = String(path.dropFirst().dropLast())
        }
        guard UUID(uuidString: rawId) != nil, path.hasPrefix("/"),
              path.rangeOfCharacter(from: CharacterSet(charactersIn: "'\";|&$`<>\\")) == nil else { return nil }
        return ClaudeResumeElsewhereRequest(sessionDirectory: path, sessionId: rawId)
    }

    static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The shell line cmux types after the old Claude process exits.
    /// "Open in chat's directory" resumes there. "Move chat here" also resumes
    /// in the chat's directory (Claude's `/cd` is a no-op when already in the
    /// target), then passes `/cd <here>` as the initial command, which moves
    /// the session and re-files its transcript under this directory's project.
    /// The trailing `cd` returns the shell here after Claude exits.
    static func relaunchCommand(sessionDirectory: String, sessionId: String, moveTo destination: String?) -> String {
        let resume = "cd \(shellSingleQuoted(sessionDirectory)) && claude --resume \(sessionId)"
        guard let destination else { return resume + "\n" }
        let quotedDestination = shellSingleQuoted(destination)
        return "\(resume) \(shellSingleQuoted("/cd " + destination)); cd \(quotedDestination)\n"
    }
}

enum ClaudeResumeElsewhereProcess {
    /// Working directory of a live process, or nil.
    static func currentDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw -> String in
            let bytes = raw.bindMemory(to: CChar.self)
            return String(cString: bytes.baseAddress!)
        }
        return path.isEmpty ? nil : path
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// Claude Code's native installer runs `~/.local/share/claude/versions/<v>`;
    /// npm installs run a `claude` script under node. Accept either shape.
    static func looksLikeClaude(pid: pid_t) -> Bool {
        guard let path = executablePath(of: pid) else { return false }
        let lowered = path.lowercased()
        return lowered.contains("/claude/") || URL(fileURLWithPath: lowered).lastPathComponent == "claude"
            || URL(fileURLWithPath: lowered).lastPathComponent == "node"
    }

    static func isAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}

@MainActor
enum ClaudeResumeElsewherePrompt {
    enum Choice {
        case sessionDirectory
        case currentDirectory
    }

    private static var presentingPanelIds: Set<UUID> = []
    private static let exitPollInterval: TimeInterval = 0.05
    private static let exitTimeout: TimeInterval = 5

    static func present(
        request: ClaudeResumeElsewhereRequest,
        currentDirectory: String,
        agentPID: pid_t,
        panel: TerminalPanel
    ) {
        let panelId = panel.id
        guard !presentingPanelIds.contains(panelId) else { return }
        presentingPanelIds.insert(panelId)
        weak var weakPanel = panel
        let finish: (Choice?) -> Void = { choice in
            presentingPanelIds.remove(panelId)
            guard let panel = weakPanel else { return }
            panel.focus()
            guard let choice else { return }
            perform(
                choice: choice,
                request: request,
                currentDirectory: currentDirectory,
                agentPID: agentPID,
                panel: panel
            )
        }

        let host = panel.hostedView
        guard host.window != nil else {
            finish(nil) // tab not on screen; nothing to draw into
            return
        }
        let renderedFont = panel.surface.surface.flatMap { cmuxCurrentSurfaceFont($0) }
        let picker = ClaudeResumeChoiceView(
            sessionDirectory: request.sessionDirectory,
            currentDirectory: currentDirectory,
            terminalFont: renderedFont,
            onFinish: finish
        )
        picker.mount(in: host)
    }

    static func perform(
        choice: Choice,
        request: ClaudeResumeElsewhereRequest,
        currentDirectory: String,
        agentPID: pid_t,
        panel: TerminalPanel
    ) {
        let command = ClaudeResumeElsewhereRequest.relaunchCommand(
            sessionDirectory: request.sessionDirectory,
            sessionId: request.sessionId,
            moveTo: choice == .currentDirectory ? currentDirectory : nil
        )
        guard ClaudeResumeElsewhereProcess.isAlive(agentPID) else {
            panel.sendInput(command)
            return
        }
        // Claude Code exits cleanly on SIGTERM (~0.5s); the parent shell then
        // reclaims the TTY and reads the relaunch line we type.
        kill(agentPID, SIGTERM)
        waitForExit(pid: agentPID, deadline: Date().addingTimeInterval(exitTimeout)) { [weak panel] exited in
            guard let panel else { return }
            guard exited else {
                NSLog("claude.resume_elsewhere: Claude pid %d did not exit after SIGTERM", agentPID)
                NSSound.beep()
                return
            }
            panel.sendInput(command)
        }
    }

    private static func waitForExit(pid: pid_t, deadline: Date, completion: @escaping @MainActor (Bool) -> Void) {
        if !ClaudeResumeElsewhereProcess.isAlive(pid) {
            // Give the shell a beat to print its prompt before we type.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                MainActor.assumeIsolated { completion(true) }
            }
            return
        }
        guard Date() < deadline else {
            completion(false)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + exitPollInterval) {
            MainActor.assumeIsolated { waitForExit(pid: pid, deadline: deadline, completion: completion) }
        }
    }
}

extension TerminalController {
    /// `claude.resume_elsewhere` — sent by the bundled `pbcopy` shim when a
    /// Claude Code process in a cmux terminal copies its cross-directory resume
    /// hint. Params: `workspace_id`, `surface_id`, `agent_pid`, `command_b64`.
    /// Returns immediately; the prompt is shown async.
    func v2ClaudeResumeElsewhere(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let commandB64 = v2String(params, "command_b64"),
              let commandData = Data(base64Encoded: commandB64),
              let command = String(data: commandData, encoding: .utf8) else {
            return .err(code: "invalid_params", message: "Missing or invalid command_b64", data: nil)
        }
        guard let request = ClaudeResumeElsewhereRequest.parse(command) else {
            return .ok(["shown": false, "reason": "not_a_resume_hint"])
        }
        guard let rawPid = v2Int(params, "agent_pid"), rawPid > 1, rawPid <= Int(Int32.max) else {
            return .err(code: "invalid_params", message: "Missing or invalid agent_pid", data: nil)
        }
        let agentPID = pid_t(rawPid)
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid surface_id", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to show prompt", data: nil)
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            guard let panel = ws.terminalPanel(for: surfaceId) else {
                result = .err(code: "not_found", message: "Terminal surface not found", data: ["surface_id": surfaceId.uuidString])
                return
            }
            // Only ever signal a process cmux knows is this tab's Claude, or
            // one that at least is a Claude Code executable.
            let trackedPIDs = Set(ws.agentRuntimeState(forPanelId: surfaceId)?.agentPIDs.values.map { $0 } ?? [])
            guard trackedPIDs.contains(agentPID) || ClaudeResumeElsewhereProcess.looksLikeClaude(pid: agentPID) else {
                result = .err(code: "invalid_params", message: "agent_pid is not a Claude process for this surface", data: nil)
                return
            }
            let currentDirectory = ClaudeResumeElsewhereProcess.currentDirectory(of: agentPID)
                ?? (panel.directory.isEmpty ? nil : panel.directory)
            guard let currentDirectory else {
                result = .err(code: "unavailable", message: "Could not determine current directory", data: nil)
                return
            }
            let sameDirectory = URL(fileURLWithPath: currentDirectory).resolvingSymlinksInPath().standardizedFileURL.path
                == URL(fileURLWithPath: request.sessionDirectory).resolvingSymlinksInPath().standardizedFileURL.path
            guard !sameDirectory else {
                result = .ok(["shown": false, "reason": "same_directory"])
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    ClaudeResumeElsewherePrompt.present(
                        request: request,
                        currentDirectory: currentDirectory,
                        agentPID: agentPID,
                        panel: panel
                    )
                }
            }
            result = .ok(["shown": true, "session_id": request.sessionId])
        }
        return result
    }
}


/// The exact font (family, size, runtime zoom) a terminal surface renders with.
func cmuxCurrentSurfaceFont(_ surface: ghostty_surface_t) -> NSFont? {
    guard cmuxSurfacePointerAppearsLive(surface), let raw = ghostty_surface_quicklook_font(surface) else { return nil }
    let ctFont = Unmanaged<CTFont>.fromOpaque(raw).takeUnretainedValue()
    return ctFont as NSFont
}

/// In-terminal picker styled like Claude Code's own selectors: the tab's
/// rendered font and colors, an accent title and rule, a `❯` marker, number
/// keys, Enter/Esc. Pinned to the bottom of the tab's terminal; Claude keeps
/// running underneath, so Cancel is instant. Keys are taken with a window
/// key monitor (only while open, only while this tab has focus) because cmux
/// keeps returning first-responder status to the terminal surface.
@MainActor
final class ClaudeResumeChoiceView: NSView {
    private let options: [(ClaudeResumeElsewherePrompt.Choice?, String)]
    private let onFinish: (ClaudeResumeElsewherePrompt.Choice?) -> Void
    private var selectedIndex = 0
    private var optionLabels: [NSTextField] = []
    private let font: NSFont
    private let foreground: NSColor
    private let background: NSColor
    private let accent = NSColor(srgbRed: 0.34, green: 0.41, blue: 0.97, alpha: 1) // Claude Code's selection blue
    private var finished = false
    private var keyMonitor: Any?

    init(
        sessionDirectory: String,
        currentDirectory: String,
        terminalFont: NSFont?,
        onFinish: @escaping (ClaudeResumeElsewherePrompt.Choice?) -> Void
    ) {
        let config = GhosttyConfig.load()
        font = terminalFont
            ?? NSFont(name: config.fontFamily, size: config.fontSize)
            ?? .monospacedSystemFont(ofSize: config.fontSize, weight: .regular)
        foreground = GhosttyApp.shared.defaultForegroundColor
        background = GhosttyApp.shared.defaultBackgroundColor.withAlphaComponent(1)
        options = [
            (.sessionDirectory, String(localized: "claudeResumeElsewhere.useSessionDirectory", defaultValue: "Open in Chat's Directory")),
            (.currentDirectory, String(localized: "claudeResumeElsewhere.useCurrentDirectory", defaultValue: "Move Chat Here")),
            (nil, String(localized: "common.cancel", defaultValue: "Cancel")),
        ]
        self.onFinish = onFinish
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = background.cgColor
        translatesAutoresizingMaskIntoConstraints = false
        build(sessionDirectory: sessionDirectory, currentDirectory: currentDirectory)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func mount(in host: NSView) {
        host.addSubview(self, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: host.leadingAnchor),
            trailingAnchor.constraint(equalTo: host.trailingAnchor),
            bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.finished, self.ownsKeyEvent(event) else { return event }
            self.handleKey(event)
            return nil
        }
    }

    /// Only intercept keys typed into this tab, and never Cmd shortcuts.
    private func ownsKeyEvent(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, let host = superview else { return false }
        if event.modifierFlags.contains(.command) { return false }
        guard let responder = window.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: host)
    }

    private func label(_ text: String, color: NSColor, traits: NSFontTraitMask = []) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = traits.isEmpty ? font : NSFontManager.shared.convert(font, toHaveTrait: traits)
        field.textColor = color
        field.lineBreakMode = .byTruncatingMiddle
        field.maximumNumberOfLines = 1
        return field
    }

    private func build(sessionDirectory: String, currentDirectory: String) {
        let dim = foreground.withAlphaComponent(0.55)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let rule = NSBox()
        rule.boxType = .custom
        rule.borderWidth = 0
        rule.fillColor = accent
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.heightAnchor.constraint(equalToConstant: 2).isActive = true

        let title = label(String(localized: "claudeResumeElsewhere.title", defaultValue: "Resume Chat From Another Directory?"), color: accent, traits: .boldFontMask)
        let chatLine = label(String(localized: "claudeResumeElsewhere.chatDirectoryLabel", defaultValue: "Chat") + "  " + sessionDirectory, color: dim)
        let hereLine = label(String(localized: "claudeResumeElsewhere.currentDirectoryLabel", defaultValue: "Here") + "  " + currentDirectory, color: dim)
        optionLabels = options.map { _ in label("", color: foreground) }
        let hint = label(String(localized: "claudeResumeElsewhere.keyHint", defaultValue: "Enter to confirm · Esc to cancel"), color: dim, traits: .italicFontMask)

        let stack = NSStackView(views: [title, chatLine, hereLine] + optionLabels + [hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.setCustomSpacing(lineHeight * 0.5, after: title)
        stack.setCustomSpacing(lineHeight, after: hereLine)
        if let last = optionLabels.last { stack.setCustomSpacing(lineHeight, after: last) }
        let inset = font.maximumAdvancement.width * 2
        stack.edgeInsets = NSEdgeInsets(top: lineHeight * 0.5, left: inset, bottom: lineHeight * 0.5, right: inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rule)
        addSubview(stack)
        NSLayoutConstraint.activate([
            rule.topAnchor.constraint(equalTo: topAnchor),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: rule.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refreshOptions()
    }

    private func refreshOptions() {
        for (index, field) in optionLabels.enumerated() {
            let selected = index == selectedIndex
            field.stringValue = "\(selected ? "\u{276F}" : " ") \(index + 1). \(options[index].1)"
            field.textColor = selected ? accent : foreground
        }
    }

    private func move(_ delta: Int) {
        selectedIndex = (selectedIndex + delta + options.count) % options.count
        refreshOptions()
    }

    private func finish(_ choice: ClaudeResumeElsewherePrompt.Choice?) {
        guard !finished else { return }
        finished = true
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        removeFromSuperview()
        onFinish(choice)
    }

    private func handleKey(_ event: NSEvent) {
        switch event.keyCode {
        case 126: move(-1); return // up
        case 125: move(1); return // down
        case 36, 76: finish(options[selectedIndex].0); return // return, enter
        case 53: finish(nil); return // escape
        default: break
        }
        if event.modifierFlags.contains(.control), event.charactersIgnoringModifiers == "c" { finish(nil); return }
        switch event.charactersIgnoringModifiers {
        case "k": move(-1)
        case "j": move(1)
        case "1", "2", "3":
            if let n = Int(event.charactersIgnoringModifiers ?? ""), n >= 1, n <= options.count { finish(options[n - 1].0) }
        default: break // swallow other keys while the picker is open
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        for (index, field) in optionLabels.enumerated() where field.convert(field.bounds, to: self).contains(point) {
            finish(options[index].0)
            return
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Tab closed or moved away mid-choice: treat as cancel.
        if window == nil, !finished { finish(nil) }
    }
}
