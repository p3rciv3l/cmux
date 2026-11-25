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

    /// Parses `cd <path> && claude --resume <session-uuid>`.
    /// `<path>` may be bare, single-quoted, double-quoted, or backslash-escaped.
    /// Anything else (extra flags, pipes, multiple words) is rejected.
    static func parse(_ raw: String) -> ClaudeResumeElsewhereRequest? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("cd "), !text.contains("\n") else { return nil }
        guard let markerRange = text.range(of: resumeMarker, options: .backwards) else { return nil }
        let pathStart = text.index(text.startIndex, offsetBy: 3)
        guard pathStart <= markerRange.lowerBound else { return nil }
        let rawPath = text[pathStart..<markerRange.lowerBound].trimmingCharacters(in: .whitespaces)
        let rawId = text[markerRange.upperBound...].trimmingCharacters(in: .whitespaces)
        guard UUID(uuidString: rawId) != nil else { return nil }
        guard let path = shellUnquoteSingleWord(rawPath), path.hasPrefix("/") else { return nil }
        return ClaudeResumeElsewhereRequest(sessionDirectory: path, sessionId: rawId)
    }

    /// Minimal POSIX-shell unquoting for a single word. Returns nil for
    /// unquoted whitespace or shell metacharacters so we never reinterpret a
    /// command that is not the plain `cd` hint Claude Code prints.
    static func shellUnquoteSingleWord(_ word: String) -> String? {
        guard !word.isEmpty else { return nil }
        var result = ""
        let iterator = Array(word)
        var index = 0
        if iterator.first == "~" {
            let rest = iterator.dropFirst()
            if rest.isEmpty || rest.first == "/" {
                result = NSHomeDirectory()
                index = 1
            }
        }
        let metacharacters: Set<Character> = [";", "|", "&", "$", "`", "(", ")", "<", ">", "*", "?", "[", "]", "{", "}", "#", "!"]
        while index < iterator.count {
            let character = iterator[index]
            switch character {
            case "'":
                guard let close = iterator[(index + 1)...].firstIndex(of: "'") else { return nil }
                result.append(contentsOf: iterator[(index + 1)..<close])
                index = close + 1
            case "\"":
                index += 1
                var closed = false
                while index < iterator.count {
                    let inner = iterator[index]
                    if inner == "\"" {
                        closed = true
                        index += 1
                        break
                    }
                    if inner == "\\", index + 1 < iterator.count,
                       ["\\", "\"", "$", "`"].contains(iterator[index + 1]) {
                        result.append(iterator[index + 1])
                        index += 2
                        continue
                    }
                    if inner == "$" || inner == "`" { return nil }
                    result.append(inner)
                    index += 1
                }
                guard closed else { return nil }
            case "\\":
                guard index + 1 < iterator.count else { return nil }
                result.append(iterator[index + 1])
                index += 2
            default:
                if character.isWhitespace || metacharacters.contains(character) { return nil }
                result.append(character)
                index += 1
            }
        }
        return result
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
#if DEBUG
        cmuxDebugLog("claude.resume_elsewhere.present session=\(request.sessionId.prefix(8)) from=\(request.sessionDirectory) here=\(currentDirectory)")
#endif

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(
            localized: "claudeResumeElsewhere.title",
            defaultValue: "Resume Chat From Another Directory?"
        )
        let format = String(
            localized: "claudeResumeElsewhere.message",
            defaultValue: "This chat was started in:\n%@\n\nThis tab is in:\n%@"
        )
        alert.informativeText = String(format: format, request.sessionDirectory, currentDirectory)
        alert.addButton(withTitle: String(
            localized: "claudeResumeElsewhere.useSessionDirectory",
            defaultValue: "Open in Chat's Directory"
        ))
        alert.addButton(withTitle: String(
            localized: "claudeResumeElsewhere.useCurrentDirectory",
            defaultValue: "Move Chat Here"
        ))
        let cancel = alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        cancel.keyEquivalent = "\u{1b}"

        weak var weakPanel = panel
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            presentingPanelIds.remove(panelId)
            let choice: Choice
            switch response {
            case .alertFirstButtonReturn: choice = .sessionDirectory
            case .alertSecondButtonReturn: choice = .currentDirectory
            default: return
            }
            guard let panel = weakPanel else { return }
            perform(
                choice: choice,
                request: request,
                currentDirectory: currentDirectory,
                agentPID: agentPID,
                panel: panel
            )
        }

        // Never use runModal: it blocks the main thread, which also stalls every
        // socket command (v2MainSync). Portal-hosted terminals can report a nil
        // window, and a backgrounded app has no key/main window, so fall back to
        // any visible window that can host a sheet.
        let window = panel.hostedView.window
            ?? NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain && $0.attachedSheet == nil }
        guard let window else {
            presentingPanelIds.remove(panelId)
            NSLog("claude.resume_elsewhere: no window to present the prompt on")
            NSSound.beep()
            return
        }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
        alert.beginSheetModal(for: window, completionHandler: completion)
    }

    static func perform(
        choice: Choice,
        request: ClaudeResumeElsewhereRequest,
        currentDirectory: String,
        agentPID: pid_t,
        panel: TerminalPanel
    ) {
        let directory = choice == .sessionDirectory ? request.sessionDirectory : currentDirectory
        let command = ClaudeResumeElsewhereRequest.relaunchCommand(
            sessionDirectory: request.sessionDirectory,
            sessionId: request.sessionId,
            moveTo: choice == .currentDirectory ? currentDirectory : nil
        )
#if DEBUG
        cmuxDebugLog("claude.resume_elsewhere.perform choice=\(choice == .sessionDirectory ? "session" : "current") dir=\(directory) pid=\(agentPID)")
#endif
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
    /// hint. Params: `workspace_id`, `surface_id`, `agent_pid`, `command_b64`,
    /// optional `cwd_b64`. Returns immediately; the prompt is shown async.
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
        let shimCwd: String? = v2String(params, "cwd_b64")
            .flatMap { Data(base64Encoded: $0) }
            .flatMap { String(data: $0, encoding: .utf8) }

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
                ?? shimCwd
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
#if DEBUG
            // Test hook: drive the chosen action without the sheet.
            if let debugChoice = v2String(params, "debug_choice") {
                let choice: ClaudeResumeElsewherePrompt.Choice = debugChoice == "current" ? .currentDirectory : .sessionDirectory
                ClaudeResumeElsewherePrompt.perform(
                    choice: choice,
                    request: request,
                    currentDirectory: currentDirectory,
                    agentPID: agentPID,
                    panel: panel
                )
                result = .ok(["shown": false, "debug_choice": debugChoice, "session_id": request.sessionId])
                return
            }
#endif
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
