import Foundation
import Observation
import os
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

    private static let log = Logger(subsystem: "app.hakobs.gitkittie.terminal", category: "reviews")
    #if os(macOS)
    /// Tasks announces its count as a distributed notification (the count as the object string) whenever it changes,
    /// and answers `askName`. The group file is the fallback for when Tasks is closed.
    static let countName = Notification.Name("app.hakobs.gitkittie.reviews.count")
    static let askName = Notification.Name("app.hakobs.gitkittie.reviews.ask")
    /// The last count Tasks announced while this app ran; wins over the file, which may be older or unreadable.
    private var announced: Int?
    @ObservationIgnored private var listening = false

    /// Listens for Tasks' announcements and asks it for the current count. Once.
    func listen() {
        guard !listening else { return }
        listening = true
        DistributedNotificationCenter.default().addObserver(forName: Self.countName, object: nil, queue: .main) { [weak self] note in
            let value = (note.object as? String).flatMap(Int.init)
            MainActor.assumeIsolated {
                guard let self, let value, value >= 0 else { return }
                self.announced = value
                if self.count != value { self.count = value }
            }
        }
        DistributedNotificationCenter.default().postNotificationName(Self.askName, object: nil, userInfo: nil, deliverImmediately: true)
    }
    #endif

    /// One log line per launch for a group or file that cannot be read, not one per refresh.
    @ObservationIgnored private var loggedFailure = false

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
        #if os(macOS)
        listen()
        if let announced {
            if announced != count { count = announced }
            return
        }
        #endif
        guard let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.groupID) else {
            if !loggedFailure { loggedFailure = true; Self.log.error("No container for App Group \(Self.groupID, privacy: .public)") }
            return
        }
        let published: Int?
        do {
            published = Self.count(in: try Data(contentsOf: directory.appendingPathComponent(Self.fileName)))
        } catch {
            if !loggedFailure { loggedFailure = true; Self.log.error("Could not read the reviews count: \(error.localizedDescription, privacy: .public)") }
            published = nil
        }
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
