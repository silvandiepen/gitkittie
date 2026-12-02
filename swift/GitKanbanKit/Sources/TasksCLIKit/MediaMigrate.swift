import Foundation
import GitKanbanKit

extension TasksCommand {
    /// `tasks media migrate`: runs on the board folder itself, no app needed.
    func migrateMedia(_ request: MediaMigrationRequest, json: Bool) async throws {
        let path = (request.folder as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CLIError.usage("media migrate: \"\(request.folder)\" is not a folder. Give the board's checkout (the folder with review/ and attachments/).")
        }
        let report: MediaMigration.Report
        do {
            report = try await MediaMigration.run(
                folder: URL(fileURLWithPath: path, isDirectory: true),
                options: .init(dryRun: request.dryRun, keepOriginal: request.keepOriginal, limit: request.limit),
                progress: { [output] in if !json { output($0) } })
        } catch let error as MediaMigrationError {
            throw CLIError.tool(error.localizedDescription)
        }
        output(json ? Renderer.pretty(Self.mediaObject(report)) : Self.mediaText(report))
        if report.failure != nil { throw CLIError.tool("Stopped: \(report.failure ?? ""). What was done is written; run the command again to continue.") }
    }

    static func mediaObject(_ r: MediaMigration.Report) -> [String: Any] {
        var kinds: [String: Any] = [:]
        for (kind, tally) in r.candidates { kinds[kind] = ["files": tally.files, "bytes": tally.bytes, "saved_bytes": tally.savedBytes] }
        return ["dry_run": r.dryRun, "candidates": kinds, "migrated": r.migrated, "commits": r.commits, "uploaded_bytes": r.uploadedBytes,
                "original_bytes": r.originalBytes, "already_pointers": r.alreadyPointers, "small": r.small, "kept_in_repo": r.keptInRepo,
                "remaining": r.remaining, "failure": r.failure ?? NSNull()]
    }

    static func mediaText(_ r: MediaMigration.Report) -> String {
        var lines: [String] = []
        for kind in MediaMigration.folders {
            let t = r.candidates[kind] ?? MediaMigration.Tally()
            var line = "\(kind): \(t.files) file\(t.files == 1 ? "" : "s") to move, \(bytes(t.bytes))"
            if r.dryRun { line += ", compressing would save about \(bytes(t.savedBytes))" }
            lines.append(line)
        }
        lines.append("Skipped: \(r.alreadyPointers) already pointers, \(r.small) of 4 KB or less.")
        if r.dryRun {
            lines.append("Dry run: nothing was changed.")
        } else {
            lines.append("Moved \(r.migrated) file\(r.migrated == 1 ? "" : "s") in \(r.commits) batch\(r.commits == 1 ? "" : "es") (\(bytes(r.originalBytes)) in git, \(bytes(r.uploadedBytes)) stored).")
            if r.keptInRepo > 0 { lines.append("\(r.keptInRepo) small non-picture file\(r.keptInRepo == 1 ? "" : "s") stay in git.") }
            if r.remaining > 0 { lines.append("\(r.remaining) left: run the command again to continue.") }
            lines.append("The files are written in the folder; commit them in git.")
        }
        return lines.joined(separator: "\n")
    }

    static func bytes(_ count: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: Int64(count))
    }
}
