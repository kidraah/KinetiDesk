// Optional shell hook: every interactive shell writes its absolute $PWD to
// `<reports dir>/<shell pid>` so KinetiDesk can learn terminal working directories without
// Accessibility or AppleScript. The generated scripts are silent, fast, safe to source twice,
// and never touch the user's rc files.
import Darwin
import Foundation
import KinetiModels

public struct ShellHookGenerator: ShellHookGenerating {
    private let reportsDirectory: URL
    private let configDirectory: URL

    public init() {
        self.init(reportsDirectory: KinetiPaths.shellReportsDirectory, configDirectory: KinetiPaths.configDirectory)
    }

    /// Test seam: relocate the report and script directories without touching the environment.
    init(reportsDirectory: URL, configDirectory: URL) {
        self.reportsDirectory = reportsDirectory
        self.configDirectory = configDirectory
    }

    // MARK: Script generation

    public func script(for shell: ShellKind) -> String {
        let dir = Self.singleQuoted(reportsDirectory.path)
        switch shell {
        case .zsh: return Self.zsh(dir: dir)
        case .bash: return Self.bash(dir: dir)
        case .fish: return Self.fish(dir: dir)
        }
    }

    /// POSIX/fish-safe single quoting: `it's` → `'it'\''s'`.
    static func singleQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func zsh(dir: String) -> String {
        """
        # KinetiDesk shell hook (zsh) — reports this shell's working directory to KinetiDesk.
        # Local only: one file per shell, named by PID, containing the absolute cwd.
        # Safe to source more than once. Silent. Remove this line from ~/.zshrc to disable.
        [[ -o interactive ]] || return 0
        typeset -g __kinetidesk_dir=\(dir)
        zmodload -F zsh/files b:zf_mv b:zf_rm 2>/dev/null

        __kinetidesk_report() {
          emulate -L zsh
          [[ -d $__kinetidesk_dir ]] || command mkdir -p -- "$__kinetidesk_dir" 2>/dev/null || return 0
          local tmp="$__kinetidesk_dir/.$$.tmp"
          print -r -- "$PWD" >| "$tmp" 2>/dev/null || return 0
          if (( $+builtins[zf_mv] )); then
            zf_mv -f "$tmp" "$__kinetidesk_dir/$$" 2>/dev/null
          else
            command mv -f -- "$tmp" "$__kinetidesk_dir/$$" 2>/dev/null
          fi
          return 0
        }

        __kinetidesk_cleanup() {
          emulate -L zsh
          if (( $+builtins[zf_rm] )); then
            zf_rm -f "$__kinetidesk_dir/$$" 2>/dev/null
          else
            command rm -f -- "$__kinetidesk_dir/$$" 2>/dev/null
          fi
          return 0
        }

        autoload -Uz add-zsh-hook 2>/dev/null || return 0
        add-zsh-hook chpwd __kinetidesk_report
        add-zsh-hook zshexit __kinetidesk_cleanup
        __kinetidesk_report

        """
    }

    private static func bash(dir: String) -> String {
        """
        # KinetiDesk shell hook (bash) — reports this shell's working directory to KinetiDesk.
        # Local only: one file per shell, named by PID, containing the absolute cwd.
        # Safe to source more than once. Silent. Remove this line from ~/.bashrc to disable.
        case $- in *i*) ;; *) return 0 2>/dev/null ;; esac
        __kinetidesk_dir=\(dir)
        __kinetidesk_last=

        __kinetidesk_report() {
          [ "$__kinetidesk_last" = "$PWD" ] && [ -e "$__kinetidesk_dir/$$" ] && return 0
          [ -d "$__kinetidesk_dir" ] || mkdir -p -- "$__kinetidesk_dir" 2>/dev/null || return 0
          printf '%s\\n' "$PWD" > "$__kinetidesk_dir/.$$.tmp" 2>/dev/null || return 0
          mv -f -- "$__kinetidesk_dir/.$$.tmp" "$__kinetidesk_dir/$$" 2>/dev/null
          __kinetidesk_last=$PWD
          return 0
        }

        __kinetidesk_cleanup() {
          rm -f -- "$__kinetidesk_dir/$$" 2>/dev/null
        }

        if [[ "$(declare -p PROMPT_COMMAND 2>/dev/null)" == "declare -a"* ]]; then
          __kinetidesk_has=0
          for __kinetidesk_c in "${PROMPT_COMMAND[@]}"; do
            [ "$__kinetidesk_c" = "__kinetidesk_report" ] && __kinetidesk_has=1
          done
          [ "$__kinetidesk_has" = 1 ] || PROMPT_COMMAND+=("__kinetidesk_report")
          unset __kinetidesk_has __kinetidesk_c
        else
          case ";${PROMPT_COMMAND:-};" in
            *";__kinetidesk_report;"*) ;;
            *) PROMPT_COMMAND="__kinetidesk_report${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ;;
          esac
        fi
        [ -n "$(trap -p EXIT)" ] || trap '__kinetidesk_cleanup' EXIT
        __kinetidesk_report

        """
    }

    private static func fish(dir: String) -> String {
        """
        # KinetiDesk shell hook (fish) — reports this shell's working directory to KinetiDesk.
        # Local only: one file per shell, named by PID, containing the absolute cwd.
        # Safe to source more than once. Silent. Remove this line from config.fish to disable.
        status is-interactive; or return 0
        set -g __kinetidesk_dir \(dir)

        function __kinetidesk_report --on-variable PWD
            test -d $__kinetidesk_dir; or command mkdir -p -- $__kinetidesk_dir 2>/dev/null; or return 0
            printf '%s\\n' $PWD >$__kinetidesk_dir/.$fish_pid.tmp 2>/dev/null; or return 0
            command mv -f -- $__kinetidesk_dir/.$fish_pid.tmp $__kinetidesk_dir/$fish_pid 2>/dev/null
            return 0
        end

        function __kinetidesk_cleanup --on-event fish_exit
            command rm -f -- $__kinetidesk_dir/$fish_pid 2>/dev/null
        end

        __kinetidesk_report

        """
    }

    // MARK: Install

    public func install(for shell: ShellKind) throws -> (scriptURL: URL, sourceLine: String) {
        try KinetiPaths.ensureDirectory(configDirectory)
        let url = configDirectory.appendingPathComponent("shell-hook.\(shell.rawValue)")
        try script(for: shell).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let quoted: String
        if url.path.hasPrefix(home + "/") {
            // Keep it portable across home directories: "$HOME/.config/…"
            let rest = String(url.path.dropFirst(home.count))
            let escaped = rest.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "$", with: "\\$").replacingOccurrences(of: "`", with: "\\`")
            quoted = "\"$HOME\(escaped)\""
        } else {
            quoted = Self.singleQuoted(url.path)
        }
        return (url, "[ -r \(quoted) ] && source \(quoted)")
    }

    // MARK: Reports

    struct ReportEntry: Sendable, Hashable {
        var pid: Int32
        var path: String
        var modified: Date
    }

    /// Reports of live shells, newest first. Files of dead PIDs (and malformed files) are deleted.
    func reportEntries() -> [ReportEntry] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: reportsDirectory.path) else { return [] }
        var entries: [ReportEntry] = []
        for name in names {
            let file = reportsDirectory.appendingPathComponent(name)
            if name.hasPrefix(".") {
                // Leftover temp file of a dead shell (".<pid>.tmp").
                let digits = name.dropFirst().prefix { $0.isNumber }
                if let pid = Int32(digits), !Self.isAlive(pid) { try? fm.removeItem(at: file) }
                continue
            }
            guard let pid = Int32(name), pid > 0 else { continue }
            guard Self.isAlive(pid) else {
                try? fm.removeItem(at: file)
                continue
            }
            guard let raw = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let line = raw.split(whereSeparator: \.isNewline).first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard line.hasPrefix("/") else { continue }
            let modified = (try? fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .distantPast
            entries.append(ReportEntry(pid: pid, path: line, modified: modified))
        }
        return entries.sorted { $0.modified > $1.modified }
    }

    public func reportedDirectories() -> [Int32: String] {
        Dictionary(reportEntries().map { ($0.pid, $0.path) }, uniquingKeysWith: { first, _ in first })
    }

    static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}
