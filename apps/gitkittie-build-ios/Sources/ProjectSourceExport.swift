import Foundation
import ZIPFoundation

enum ProjectSourceExport {
    static func makeArchive(files: [String: Data]) throws -> URL {
        let manager = FileManager.default
        let staging = manager.temporaryDirectory.appending(path: "gitkittie-export-" + UUID().uuidString, directoryHint: .isDirectory)
        let root = staging.appending(path: "Project", directoryHint: .isDirectory)
        let archive = staging.appending(path: "GitKittieProject.zip")
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            for (relative, contents) in files {
                let components = relative.split(separator: "/", omittingEmptySubsequences: false)
                guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }) else {
                    throw CocoaError(.fileWriteInvalidFileName)
                }
                let destination = root.appending(path: relative)
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try contents.write(to: destination, options: .atomic)
            }
            try manager.zipItem(at: root, to: archive)
            try manager.removeItem(at: root)
            return archive
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
    }
}
