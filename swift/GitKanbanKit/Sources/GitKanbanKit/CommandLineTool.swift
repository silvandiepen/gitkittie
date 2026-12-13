#if os(macOS)
import Foundation

/// The `tasks` command-line tool that ships inside Tasks.app (`Contents/Helpers/tasks`), and
/// putting it on the person's PATH: a small launcher script in a folder they choose (normally
/// `~/.local/bin`) that runs the copy inside the app, so the command is always the one of the
/// app that is installed.
///
/// Why a launcher and not a link: the tool inside an App Store app must be sandboxed, and a
/// sandboxed tool cannot open a file by its path (a review image on an external disk, a card
/// body next to the agent). The launcher runs as the person, opens every file the command line
/// names, and hands the open files to the tool, which the sandbox allows; the tool finds them
/// through `TASKS_OPEN_FILES` (see `OpenedFiles` in TasksCLIKit).
public enum CommandLineTool {
    public static let name = "tasks"

    /// The tool inside `bundle`, when this build has one.
    public static func bundled(in bundle: Bundle = .main) -> URL? {
        let url = bundle.bundleURL.appendingPathComponent("Contents/Helpers/\(name)")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// The person's home folder, also inside the sandbox (where `NSHomeDirectory` is the
    /// app's container).
    public static var home: URL {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Where it goes unless the person picks another folder.
    public static var suggestedFolder: URL { home.appendingPathComponent(".local/bin", isDirectory: true) }

    /// The folders a Mac's shells search without any setup.
    static let standardPathFolders = ["/usr/local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin"]

    public enum InstallError: LocalizedError, Equatable {
        case notBundled
        case occupied(String)

        public var errorDescription: String? {
            switch self {
            case .notBundled:
                "This copy of Tasks has no command-line tool inside it."
            case .occupied(let path):
                "\(path) already exists and is not a link to Tasks. Move it away, or choose another folder."
            }
        }
    }

    /// The first line after the shebang of every launcher; how an install recognises its own.
    static let launcherMarker = "# tasks launcher, installed by Tasks"

    /// The launcher for `tool`. bash (macOS's /bin/bash) rather than sh, for descriptors above 9.
    public static func launcherScript(for tool: URL) -> String {
        let quoted = "'" + tool.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return """
        #!/bin/bash
        \(launcherMarker) (Agent Access ▸ Install Command-Line Tool…).
        # The tasks tool inside the app runs sandboxed and cannot open a file by its path. This
        # launcher runs as you: it opens every file the command line names (an argument, or an
        # "image_path" in a JSON argument) and hands the open file to the tool, which finds it
        # through TASKS_OPEN_FILES (one "descriptor=argument" per line).
        # After moving Tasks, install the command again from Agent Access.
        TOOL=\(quoted)
        if [ ! -x "$TOOL" ]; then
          echo "tasks: $TOOL is not there. Open Tasks and install the command again (Agent Access)." >&2
          exit 127
        fi
        TASKS_OPEN_FILES=
        fd=3
        nl=$'\\n'
        open_file() {
          case $1 in ''|-|*"$nl"*) return ;; esac
          [ -f "$1" ] && [ -r "$1" ] || return
          [ "$fd" -le 200 ] || return
          eval "exec $fd<\\\"\\$1\\\"" 2>/dev/null || return
          TASKS_OPEN_FILES="$TASKS_OPEN_FILES$fd=$1$nl"
          fd=$((fd + 1))
        }
        for arg in "$@"; do
          case $arg in
            --*=*) open_file "${arg#*=}" ;;
            *'"image_path"'*)
              while IFS= read -r path; do open_file "$path"; done < <(printf '%s' "$arg" | grep -o '"image_path"[[:space:]]*:[[:space:]]*"[^"]*"' | sed 's/.*"\\([^"]*\\)"$/\\1/')
              ;;
            *) open_file "$arg" ;;
          esac
        done
        export TASKS_OPEN_FILES
        exec "$TOOL" "$@"

        """
    }

    /// Put the launcher for `tool` at `folder/tasks`. An earlier install (a link from an older
    /// version, or a launcher for another copy of the app) is replaced; any other file there is
    /// left alone and reported.
    @discardableResult
    public static func install(_ tool: URL, into folder: URL) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(name)
        if let attributes = try? manager.attributesOfItem(atPath: target.path) {
            let isLink = attributes[.type] as? FileAttributeType == .typeSymbolicLink
            guard isLink || isLauncher(at: target) else { throw InstallError.occupied(target.path) }
            try manager.removeItem(at: target)
        }
        try Data(launcherScript(for: tool).utf8).write(to: target, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        return target
    }

    static func isLauncher(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = String(decoding: (try? handle.read(upToCount: 256)) ?? Data(), as: UTF8.self)
        return head.split(separator: "\n").dropFirst().first.map { $0.hasPrefix(launcherMarker) } ?? false
    }

    /// The tool `folder/tasks` runs: the copy its launcher names, or where an older link points.
    public static func installedTarget(in folder: URL) -> URL? {
        let target = folder.appendingPathComponent(name)
        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: target.path) {
            return URL(fileURLWithPath: destination, relativeTo: folder).standardizedFileURL
        }
        guard isLauncher(at: target), let script = try? String(contentsOf: target, encoding: .utf8),
              let line = script.split(separator: "\n").first(where: { $0.hasPrefix("TOOL='") }) else { return nil }
        let quoted = line.dropFirst("TOOL='".count).dropLast()
        return URL(fileURLWithPath: quoted.replacingOccurrences(of: "'\\''", with: "'")).standardizedFileURL
    }

    /// The line to add to the shell's startup file so `folder` is searched, or nil when shells
    /// search it already. (The app cannot see the person's shell PATH, only its own.)
    public static func pathLine(for folder: URL) -> String? {
        let path = folder.standardizedFileURL.path
        if standardPathFolders.contains(path) { return nil }
        let homePath = home.standardizedFileURL.path
        let shown = path.hasPrefix(homePath + "/") ? "$HOME" + path.dropFirst(homePath.count) : path
        return "export PATH=\"\(shown):$PATH\""
    }
}
#endif
