import Foundation
import Observation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The "Reviews" entry under "Needs you": how many reviews wait in GitKittie Tasks, and a way into them.
///
/// Tasks writes `{"count": 3, "updated_at": 1766000000}` into an App Group both apps belong to (the number and a time,
/// nothing else) whenever its count changes, and Terminal reads it without network. Clicking the entry opens
/// `gitkittie-tasks://reviews`. When nothing takes that link, Tasks is not installed and the entry is hidden. The count
/// is as fresh as Tasks' last look; with Tasks closed it is the last value, and the file's time says how old that is.
/// Decision: `docs/Decisions.md`, "Reviews under Needs you".
@MainActor @Observable final class TerminalReviewsModel {
    static let url = URL(string: "gitkittie-tasks://reviews")!
    static let fileName = "reviews-waiting.json"
    #if os(macOS)
    /// Team-prefixed: macOS accepts it without a provisioning profile.
    static let groupID = "38MGF83L2L.app.hakobs.gitkittie.shared"
    #else
    static let groupID = "group.app.hakobs.gitkittie.shared"
    #endif

    /// What Tasks last published, nil when it never did (or this build is not in the group).
    private(set) var count: Int?
    /// Something on this device opens `gitkittie-tasks://reviews`.
    private(set) var tasksInstalled = false

    struct Published: Decodable {
        let count: Int
        let updated_at: Int?
    }

    /// The count in a published file, nil when it cannot be read or is negative.
    nonisolated static func count(in data: Data) -> Int? {
        guard let published = try? JSONDecoder().decode(Published.self, from: data), published.count >= 0 else { return nil }
        return published.count
    }

    /// Reads the file and asks whether Tasks is there. Cheap, so it runs with every inventory refresh and on
    /// activation; it assigns only what changed, so an unchanged look redraws nothing.
    func reload() {
        let installed = Self.tasksIsInstalled
        if installed != tasksInstalled { tasksInstalled = installed }
        let published = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.groupID)
            .flatMap { try? Data(contentsOf: $0.appendingPathComponent(Self.fileName)) }
            .flatMap(Self.count(in:))
        if published != count { count = published }
    }

    private static var tasksIsInstalled: Bool {
        #if os(macOS)
        NSWorkspace.shared.urlForApplication(toOpen: url) != nil
        #else
        // Needs `gitkittie-tasks` in LSApplicationQueriesSchemes (project.yml).
        UIApplication.shared.canOpenURL(url)
        #endif
    }

    func open() {
        #if os(macOS)
        if !NSWorkspace.shared.open(Self.url) { tasksInstalled = false }
        #else
        UIApplication.shared.open(Self.url) { [weak self] opened in
            if !opened { Task { @MainActor in self?.tasksInstalled = false } }
        }
        #endif
    }
}
