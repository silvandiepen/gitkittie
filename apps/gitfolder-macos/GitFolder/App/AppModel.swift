import AppKit
import Foundation
import GitKittieKit
import Observation

@MainActor
@Observable
final class AppModel {
    var config: GitFolderConfig = .empty
    var isSyncing = false {
        didSet {
            guard isSyncing != oldValue else { return }
            // While git works the app is never napped, quit to save memory, or ended at logout
            // in the middle of a commit, merge or push (GITKIT-164).
            if isSyncing {
                syncActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled, .automaticTerminationDisabled],
                    reason: "Syncing folders with Git")
            } else if let syncActivity {
                ProcessInfo.processInfo.endActivity(syncActivity)
                self.syncActivity = nil
            }
        }
    }
    @ObservationIgnored private var syncActivity: NSObjectProtocol?
    var lastMessage = "Ready"
    var isShowingAddFolderSheet = false
    var focusedFolderID: UUID?
    var hasGitHubToken = false
    var gitHubLogin: String?
    var isRunningStorage = false
    var storageMessage: String?
    var cloudflareAccounts: [CloudflareAccount] = []
    var cloudflareBuckets: [CloudflareBucket] = []
    var selectedCloudflareAccountID: String?

    @ObservationIgnored private let configStore: ConfigStore
    @ObservationIgnored private let syncEngine: GitSyncEngine
    @ObservationIgnored private let keychainService: KeychainService
    @ObservationIgnored private let gitHubOAuthService: GitHubOAuthService
    @ObservationIgnored private let loginItemService: LoginItemManaging
    @ObservationIgnored private let bucketStorageEngine: BucketStorageEngine
    @ObservationIgnored private let cloudflareStorageConnectionService: CloudflareStorageConnectionService
    @ObservationIgnored private var cloudflareAccessToken: String?
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private var scheduler: Timer?
    @ObservationIgnored private var didLoad = false
    @ObservationIgnored private let launchAtLoginPromptKey = "hasAskedLaunchAtLogin"

    init(
        configStore: ConfigStore = ConfigStore(),
        syncEngine: GitSyncEngine = GitSyncEngine(),
        keychainService: KeychainService = KeychainService(
            service: Bundle.main.bundleIdentifier ?? "app.hakobs.gitfolder"
        ),
        gitHubOAuthService: GitHubOAuthService = GitHubOAuthService(
            clientID: "Ov23li24tWFt7qLuLqCe",
            userAgent: "GitFolder"
        ),
        loginItemService: LoginItemManaging = LoginItemService(),
        bucketStorageEngine: BucketStorageEngine = BucketStorageEngine(),
        cloudflareStorageConnectionService: CloudflareStorageConnectionService? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        self.configStore = configStore
        self.syncEngine = syncEngine
        self.keychainService = keychainService
        self.gitHubOAuthService = gitHubOAuthService
        self.loginItemService = loginItemService
        self.bucketStorageEngine = bucketStorageEngine
        self.cloudflareStorageConnectionService = cloudflareStorageConnectionService ?? CloudflareStorageConnectionService()
        self.userDefaults = userDefaults
    }

    func invalidateScheduler() {
        scheduler?.invalidate()
        scheduler = nil
    }

    func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        load()
    }

    func load() {
        do {
            config = try configStore.load()
            normalizeRepositoryAuthentication()
            syncLaunchAtLoginStateFromSystem()
            hasGitHubToken = (try? keychainService.load())?.nilIfEmpty != nil
            lastMessage = "Ready"
            startScheduler()
            syncDueFolders()
            refreshGitHubLogin()
        } catch {
            config = .empty
            syncLaunchAtLoginStateFromSystem()
            hasGitHubToken = (try? keychainService.load())?.nilIfEmpty != nil
            lastMessage = "Config reset: \(error.localizedDescription)"
            startScheduler()
            refreshGitHubLogin()
        }
    }

    func save(message: String = "Saved") {
        do {
            try configStore.save(config)
            lastMessage = message
        } catch {
            lastMessage = "Could not save config: \(error.localizedDescription)"
        }
    }

    func showAddFolderSheet() {
        isShowingAddFolderSheet = true
        focusedFolderID = nil
    }

    func focusFolder(id: UUID) {
        focusedFolderID = id
    }

    @discardableResult
    func addFolder(localURL: URL, repoUrl: String, authMode: AuthMode = .githubToken, branch: String, syncIntervalMinutes: Int) throws -> UUID {
        let service = FolderAccessService()
        let bookmark = try service.bookmarkData(for: localURL)
        let folder = SyncedFolder.create(
            name: localURL.lastPathComponent,
            localPath: localURL.path,
            bookmarkData: bookmark,
            repoUrl: repoUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            authMode: authMode,
            branch: normalizedBranch(branch),
            syncIntervalMinutes: normalizedInterval(syncIntervalMinutes)
        )
        config.folders.append(folder)
        save(message: "Added \(folder.name)")
        return folder.id
    }

    func updateFolder(_ folder: SyncedFolder) {
        guard let index = config.folders.firstIndex(where: { $0.id == folder.id }) else { return }
        var copy = folder
        copy.repoUrl = copy.repoUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.authMode = authMode(forRepositoryURL: copy.repoUrl).rawValue
        copy.branch = normalizedBranch(copy.branch)
        copy.syncIntervalMinutes = normalizedInterval(copy.syncIntervalMinutes)
        copy.updatedAt = Date()
        config.folders[index] = copy
        save(message: "Updated \(copy.name)")
    }

    func authMode(forRepositoryURL repoURL: String) -> AuthMode {
        let value = repoURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("ssh://") || (value.contains("@") && value.contains(":")) {
            return .ssh
        }
        return .githubToken
    }

    private func normalizeRepositoryAuthentication() {
        var changed = false
        for index in config.folders.indices {
            let inferred = authMode(forRepositoryURL: config.folders[index].repoUrl).rawValue
            if config.folders[index].authMode != inferred {
                config.folders[index].authMode = inferred
                changed = true
            }
        }
        if changed {
            try? configStore.save(config)
        }
    }

    func hasStorageCredentials(folderID: UUID) -> Bool {
        let stores = storageCredentialStores(folderID: folderID)
        return (try? stores.accessKey.load())?.nilIfEmpty != nil
            && (try? stores.secretKey.load())?.nilIfEmpty != nil
    }

    func saveBucketStorage(
        folderID: UUID,
        settings: BucketStorageSettings,
        accessKey: String,
        secretKey: String
    ) {
        guard let index = config.folders.firstIndex(where: { $0.id == folderID }) else { return }
        do {
            let stores = storageCredentialStores(folderID: folderID)
            if !accessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try stores.accessKey.save(accessKey)
            }
            if !secretKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try stores.secretKey.save(secretKey)
            }

            config.folders[index].storage = settings
            config.folders[index].updatedAt = Date()
            try configStore.save(config)
            try writeRepositoryStorageConfig(for: config.folders[index], settings: settings)
            lastMessage = settings.enabled ? "Bucket configuration saved" : "Bucket storage disabled"
        } catch {
            lastMessage = "Could not save bucket configuration: \(error.localizedDescription)"
        }
    }

    func clearBucketCredentials(folderID: UUID) {
        do {
            let stores = storageCredentialStores(folderID: folderID)
            try stores.accessKey.delete()
            try stores.secretKey.delete()
            lastMessage = "Bucket credentials removed"
        } catch {
            lastMessage = "Could not remove bucket credentials: \(error.localizedDescription)"
        }
    }

    func testBucketConnection(folderID: UUID) {
        guard !isRunningStorage, let folder = config.folders.first(where: { $0.id == folderID }) else { return }
        isRunningStorage = true
        storageMessage = "Connecting to \(folder.storage?.bucket ?? "bucket")…"
        Task {
            defer { isRunningStorage = false }
            do {
                let credentials = try storageCredentials(folderID: folderID)
                try await bucketStorageEngine.testConnection(folder: folder, credentials: credentials)
                storageMessage = "Bucket connection verified"
                lastMessage = storageMessage ?? "Bucket connected"
            } catch {
                storageMessage = "Connection failed: \(error.localizedDescription)"
                lastMessage = storageMessage ?? "Bucket connection failed"
            }
        }
    }

    func connectCloudflare() {
        guard !isRunningStorage else { return }
        let clientID = (Bundle.main.object(forInfoDictionaryKey: "CloudflareOAuthClientID") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !clientID.isEmpty, !clientID.contains("$(") else {
            storageMessage = "Cloudflare login needs the publisher OAuth client ID. Manual connection remains available."
            if let url = URL(string: "https://dash.cloudflare.com/?to=/:account/oauth-clients") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        isRunningStorage = true
        storageMessage = "Opening Cloudflare…"
        Task {
            defer { isRunningStorage = false }
            do {
                let connection = try await cloudflareStorageConnectionService.connect(clientID: clientID)
                cloudflareAccessToken = connection.accessToken
                cloudflareAccounts = connection.accounts
                selectedCloudflareAccountID = connection.accounts.first?.id
                if let accountID = selectedCloudflareAccountID {
                    cloudflareBuckets = try await cloudflareStorageConnectionService.buckets(accountID: accountID, token: connection.accessToken)
                }
                storageMessage = "Connected to Cloudflare. Choose or create an R2 bucket."
            } catch {
                storageMessage = "Cloudflare connection failed: \(error.localizedDescription)"
            }
        }
    }

    func selectCloudflareAccount(_ accountID: String) {
        selectedCloudflareAccountID = accountID
        guard let token = cloudflareAccessToken else { return }
        isRunningStorage = true
        Task {
            defer { isRunningStorage = false }
            do {
                cloudflareBuckets = try await cloudflareStorageConnectionService.buckets(accountID: accountID, token: token)
            } catch {
                storageMessage = "Could not load R2 buckets: \(error.localizedDescription)"
            }
        }
    }

    func useCloudflareBucket(_ bucket: CloudflareBucket, folderID: UUID) {
        guard let token = cloudflareAccessToken, let accountID = selectedCloudflareAccountID else { return }
        isRunningStorage = true
        storageMessage = "Securing access to \(bucket.name)…"
        Task {
            defer { isRunningStorage = false }
            do {
                let credentials = try await cloudflareStorageConnectionService.provisionCredentials(
                    bucket: bucket,
                    accountID: accountID,
                    token: token
                )
                let stores = storageCredentialStores(folderID: folderID)
                try stores.accessKey.save(credentials.accessKeyID)
                try stores.secretKey.save(credentials.secretAccessKey)
                guard let index = config.folders.firstIndex(where: { $0.id == folderID }) else { return }
                var settings = config.folders[index].storage ?? .defaults
                settings.provider = .cloudflare
                settings.enabled = true
                settings.bucket = bucket.name
                settings.region = bucket.jurisdiction == "default" || bucket.jurisdiction == nil ? "auto" : bucket.jurisdiction!
                let jurisdiction = bucket.jurisdiction.flatMap { $0 == "default" ? nil : $0 }
                settings.endpoint = "https://\(accountID)\(jurisdiction.map { ".\($0)" } ?? "").r2.cloudflarestorage.com"
                config.folders[index].storage = settings
                try configStore.save(config)
                try writeRepositoryStorageConfig(for: config.folders[index], settings: settings)
                storageMessage = "Connected to Cloudflare R2 bucket \(bucket.name)"
            } catch {
                storageMessage = "Could not connect R2 bucket: \(error.localizedDescription)"
            }
        }
    }

    func createCloudflareBucket(name: String, folderID: UUID) {
        let bucketName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard bucketName.count >= 3,
              let token = cloudflareAccessToken,
              let accountID = selectedCloudflareAccountID else {
            storageMessage = "Enter a bucket name with at least three characters."
            return
        }
        isRunningStorage = true
        storageMessage = "Creating \(bucketName)…"
        Task {
            defer { isRunningStorage = false }
            do {
                let bucket = try await cloudflareStorageConnectionService.createBucket(
                    name: bucketName,
                    accountID: accountID,
                    token: token
                )
                cloudflareBuckets = try await cloudflareStorageConnectionService.buckets(accountID: accountID, token: token)
                useCloudflareBucket(bucket, folderID: folderID)
            } catch {
                storageMessage = "Could not create R2 bucket: \(error.localizedDescription)"
            }
        }
    }

    func uploadBucketFiles(folderID: UUID) {
        guard !isRunningStorage, let folder = config.folders.first(where: { $0.id == folderID }) else { return }
        isRunningStorage = true
        storageMessage = "Scanning \(folder.name) for eligible assets…"
        Task {
            defer { isRunningStorage = false }
            do {
                let credentials = try storageCredentials(folderID: folderID)
                let outcome = try await bucketStorageEngine.uploadEligibleFiles(folder: folder, credentials: credentials)
                let bytes = ByteCountFormatter.string(fromByteCount: outcome.uploadedBytes, countStyle: .file)
                storageMessage = outcome.uploadedCount == 0
                    ? "All eligible assets are already uploaded"
                    : "Uploaded \(outcome.uploadedCount) asset\(outcome.uploadedCount == 1 ? "" : "s") (\(bytes))"
                lastMessage = storageMessage ?? "Storage upload complete"
                syncNow(folderID: folderID)
            } catch {
                storageMessage = "Upload failed: \(error.localizedDescription)"
                lastMessage = storageMessage ?? "Storage upload failed"
            }
        }
    }

    func restoreBucketFile(relativePath: String, folderID: UUID) {
        guard !isRunningStorage, let folder = config.folders.first(where: { $0.id == folderID }) else { return }
        isRunningStorage = true
        storageMessage = "Restoring \(relativePath)…"
        Task {
            defer { isRunningStorage = false }
            do {
                let credentials = try storageCredentials(folderID: folderID)
                try await bucketStorageEngine.restore(relativePath: relativePath, folder: folder, credentials: credentials)
                storageMessage = "Restored \(relativePath)"
                lastMessage = storageMessage ?? "Restore complete"
            } catch {
                storageMessage = "Restore failed: \(error.localizedDescription)"
                lastMessage = storageMessage ?? "Restore failed"
            }
        }
    }

    func removeFolder(id: UUID) {
        guard let folder = config.folders.first(where: { $0.id == id }) else { return }
        config.folders.removeAll { $0.id == id }
        save(message: "Removed \(folder.name)")
    }

    func toggleFolder(id: UUID) {
        guard let index = config.folders.firstIndex(where: { $0.id == id }) else { return }
        config.folders[index].enabled.toggle()
        config.folders[index].lastStatus = config.folders[index].enabled ? .idle : .paused
        config.folders[index].updatedAt = Date()
        save(message: config.folders[index].enabled ? "Resumed \(config.folders[index].name)" : "Paused \(config.folders[index].name)")
    }

    func saveGitHubToken(_ token: String) {
        do {
            try keychainService.save(token)
            hasGitHubToken = token.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty != nil
            gitHubLogin = nil
            lastMessage = hasGitHubToken ? "GitHub token saved" : "GitHub token cleared"
            refreshGitHubLogin()
        } catch {
            lastMessage = "Could not save GitHub token: \(error.localizedDescription)"
        }
    }

    func clearGitHubToken() {
        do {
            try keychainService.delete()
            hasGitHubToken = false
            gitHubLogin = nil
            lastMessage = "GitHub token cleared"
        } catch {
            lastMessage = "Could not clear GitHub token: \(error.localizedDescription)"
        }
    }

    func requestGitHubConnectionCode() async throws -> GitHubDeviceAuthorization {
        let authorization = try await gitHubOAuthService.requestDeviceAuthorization()
        lastMessage = "Enter code \(authorization.userCode) on GitHub"
        return authorization
    }

    func finishGitHubConnection(_ authorization: GitHubDeviceAuthorization) async -> Bool {
        do {
            let token = try await gitHubOAuthService.waitForAccessToken(authorization: authorization)
            try keychainService.save(token)
            hasGitHubToken = true
            gitHubLogin = try? await gitHubOAuthService.loadViewerLogin(token: token)
            lastMessage = gitHubLogin.map { "GitHub connected as \($0)" } ?? "GitHub connected"
            return true
        } catch {
            lastMessage = "GitHub connection failed: \(error.localizedDescription)"
            return false
        }
    }

    func refreshGitHubLogin() {
        guard hasGitHubToken else {
            gitHubLogin = nil
            return
        }

        Task {
            do {
                guard let token = try keychainService.load()?.nilIfEmpty else { return }
                let login = try await gitHubOAuthService.loadViewerLogin(token: token)
                gitHubLogin = login
            } catch {
                gitHubLogin = nil
            }
        }
    }

    func testGitHubAccess(repoUrl: String, authMode: AuthMode = .githubToken, tokenOverride: String? = nil) async -> Bool {
        do {
            let token: String?
            if let override = tokenOverride?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                token = override
            } else {
                token = try keychainService.load()
            }
            try await syncEngine.testGitHubAccess(repoUrl: repoUrl, authMode: authMode, options: syncOptions(githubToken: token))
            lastMessage = "GitHub access verified"
            return true
        } catch {
            lastMessage = "GitHub access failed: \(error.localizedDescription)"
            return false
        }
    }

    func loadRemoteBranches(repoUrl: String, authMode: AuthMode = .githubToken) async -> [String] {
        do {
            let token = try keychainService.load()
            let branches = try await syncEngine.listRemoteBranches(repoUrl: repoUrl, authMode: authMode, options: syncOptions(githubToken: token))
            lastMessage = branches.isEmpty ? "No remote branches found" : "Loaded \(branches.count) branches"
            return branches
        } catch {
            lastMessage = "Could not load branches: \(error.localizedDescription)"
            return []
        }
    }

    private func storageCredentialStores(folderID: UUID) -> (accessKey: KeychainService, secretKey: KeychainService) {
        let service = Bundle.main.bundleIdentifier ?? "app.hakobs.gitfolder"
        return (
            KeychainService(service: service, account: "bucket-access-key-\(folderID.uuidString)"),
            KeychainService(service: service, account: "bucket-secret-key-\(folderID.uuidString)")
        )
    }

    private func storageCredentials(folderID: UUID) throws -> S3Credentials {
        let stores = storageCredentialStores(folderID: folderID)
        guard let accessKey = try stores.accessKey.load()?.nilIfEmpty,
              let secretKey = try stores.secretKey.load()?.nilIfEmpty else {
            throw S3StorageError.missingCredentials
        }
        return S3Credentials(accessKeyID: accessKey, secretAccessKey: secretKey)
    }

    private func writeRepositoryStorageConfig(for folder: SyncedFolder, settings: BucketStorageSettings) throws {
        let folderAccess = FolderAccessService()
        try folderAccess.withSecurityScopedAccess(for: folder) { folderURL in
            let yaml = """
            version: 1
            storage:
              enabled: \(settings.enabled ? "true" : "false")
              provider: (settings.provider.rawValue)
              endpoint: \(yamlQuoted(settings.endpoint))
              bucket: \(yamlQuoted(settings.bucket))
              region: \(yamlQuoted(settings.region))
              publicBaseURL: \(yamlQuoted(settings.publicBaseURL))
              mode: tiered
              offload:
                minSizeMB: \(max(1, settings.minimumFileSizeMB))
                extensions:\(yamlList(settings.offloadExtensions, indentation: 8))
              keepDownloaded:\(yamlList(settings.keepDownloadedPatterns, indentation: 4))
            """
            try (yaml + "\n").write(
                to: folderURL.appending(path: ".gitfolder.yml"),
                atomically: true,
                encoding: .utf8
            )
        }
    }

    private func yamlQuoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func yamlList(_ values: [String], indentation: Int) -> String {
        guard !values.isEmpty else { return " []" }
        let spaces = String(repeating: " ", count: indentation)
        return values.map { "\n\(spaces)- \(yamlQuoted($0))" }.joined()
    }

    func pauseAllSyncing() {
        config.app.pauseAllSyncing.toggle()
        save(message: config.app.pauseAllSyncing ? "Syncing paused" : "Syncing resumed")
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try loginItemService.setEnabled(enabled)
            config.app.launchAtLogin = loginItemService.isEnabled
            userDefaults.set(true, forKey: launchAtLoginPromptKey)
            save(message: config.app.launchAtLogin ? "GitKittie Folder will open at login" : "GitKittie Folder will not open at login")
        } catch {
            config.app.launchAtLogin = loginItemService.isEnabled
            lastMessage = "Could not update login item: \(error.localizedDescription)"
        }
    }

    func requestLaunchAtLoginIfNeeded() {
        guard !userDefaults.bool(forKey: launchAtLoginPromptKey), !loginItemService.isEnabled else {
            return
        }

        let alert = NSAlert()
        alert.messageText = "Open GitKittie Folder when you log in?"
        alert.informativeText = "GitKittie Folder can start automatically with macOS so folder syncing begins without opening it manually."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open at Login")
        alert.addButton(withTitle: "Not Now")

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        userDefaults.set(true, forKey: launchAtLoginPromptKey)

        if response == .alertFirstButtonReturn {
            setLaunchAtLogin(true)
        } else {
            config.app.launchAtLogin = false
            save(message: "Launch at login skipped")
        }
    }

    func chooseSSHPrivateKey() {
        let service = FolderAccessService()
        guard let url = service.pickPrivateKey() else { return }
        do {
            config.app.sshPrivateKeyBookmarkData = try service.bookmarkData(for: url)
            config.app.sshPrivateKeyPath = url.path
            save(message: "SSH key selected")
        } catch {
            lastMessage = "Could not save SSH key access: \(error.localizedDescription)"
        }
    }

    func clearSSHPrivateKey() {
        config.app.sshPrivateKeyBookmarkData = nil
        config.app.sshPrivateKeyPath = nil
        save(message: "SSH key cleared")
    }

    func syncNow(folderID: UUID? = nil) {
        guard !isSyncing else {
            lastMessage = "Sync already running"
            return
        }

        let folders: [SyncedFolder]
        if let folderID {
            folders = config.folders.filter { $0.id == folderID }
        } else {
            folders = config.folders
        }

        guard !folders.isEmpty else {
            lastMessage = "Add a folder first"
            return
        }

        isSyncing = true
        Task {
            await sync(folders: folders, manual: true)
        }
    }

    func repairAndSync(folderID: UUID) {
        guard !isSyncing, let folder = config.folders.first(where: { $0.id == folderID }) else {
            lastMessage = isSyncing ? "Sync already running" : "Folder not found"
            return
        }

        isSyncing = true
        lastMessage = "Repairing \(folder.name)…"
        Task {
            do {
                let repaired = try await syncEngine.repair(folder)
                apply(repaired)
                save(message: "Repaired \(repaired.name); syncing…")
                await sync(folders: [repaired], manual: true)
            } catch {
                markFolderFailed(id: folderID, error: error)
                isSyncing = false
                save(message: lastMessage)
            }
        }
    }

    func excludeAndSync(paths: [String], folderID: UUID) {
        guard !isSyncing, let folder = config.folders.first(where: { $0.id == folderID }) else {
            lastMessage = isSyncing ? "Sync already running" : "Folder not found"
            return
        }

        isSyncing = true
        lastMessage = "Excluding oversized files from \(folder.name)…"
        Task {
            do {
                let updated = try await syncEngine.ignore(paths, for: folder)
                apply(updated)
                save(message: "Updated .gitignore; syncing \(updated.name)…")
                await sync(folders: [updated], manual: true)
            } catch {
                markFolderFailed(id: folderID, error: error)
                isSyncing = false
                save(message: lastMessage)
            }
        }
    }

    func syncDueFolders() {
        guard !config.app.pauseAllSyncing, !isSyncing else { return }
        let dueFolders = config.folders.filter { folder in
            guard folder.enabled else { return false }
            guard !folder.repoUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            guard let lastSuccessfulSyncAt = folder.lastSuccessfulSyncAt else { return true }
            return Date().timeIntervalSince(lastSuccessfulSyncAt) >= TimeInterval(folder.syncIntervalMinutes * 60)
        }
        guard !dueFolders.isEmpty else { return }

        isSyncing = true
        Task {
            await sync(folders: dueFolders, manual: false)
        }
    }

    private func sync(folders: [SyncedFolder], manual: Bool) async {
        defer { isSyncing = false }

        if config.app.pauseAllSyncing && !manual {
            return
        }

        var successCount = 0
        var failureCount = 0
        var changedCount = 0

        for folder in folders {
            guard let index = config.folders.firstIndex(where: { $0.id == folder.id }) else { continue }
            guard config.folders[index].enabled else { continue }

            config.folders[index].lastStatus = .syncing
            config.folders[index].lastSyncAt = Date()
            config.folders[index].lastError = nil
            lastMessage = "Syncing \(config.folders[index].name)…"
            save(message: lastMessage)

            do {
                let outcome = try await syncEngine.sync(config.folders[index], options: syncOptions())
                apply(outcome.folder)
                if let renewedKey = outcome.renewedSSHKeyBookmark {
                    config.app.sshPrivateKeyBookmarkData = renewedKey
                }
                successCount += 1
                if outcome.changed { changedCount += 1 }
                lastMessage = "\(outcome.folder.name): \(outcome.message)"
                save(message: lastMessage)
            } catch {
                failureCount += 1
                markFolderFailed(id: folder.id, error: error)
                save(message: lastMessage)
            }
        }

        if failureCount > 0 {
            lastMessage = "Synced \(successCount), failed \(failureCount)"
        } else if successCount == 0 {
            lastMessage = manual ? "No enabled folders to sync" : "No folders due"
        } else if changedCount == 0 {
            lastMessage = "All folders up to date"
        } else {
            lastMessage = "Synced \(changedCount) changed folder\(changedCount == 1 ? "" : "s")"
        }
        save(message: lastMessage)
    }

    private func apply(_ folder: SyncedFolder) {
        guard let index = config.folders.firstIndex(where: { $0.id == folder.id }) else { return }
        config.folders[index] = folder
    }

    private func markFolderFailed(id: UUID, error: Error) {
        guard let index = config.folders.firstIndex(where: { $0.id == id }) else { return }
        NSLog("GitFolder sync failed [%@]: %@", String(describing: type(of: error)), String(reflecting: error))
        let userError: UserFacingError
        if let syncError = error as? GitSyncError {
            userError = syncError.userFacingError()
        } else {
            userError = UserFacingError(
                code: "sync_failed",
                title: "Sync failed",
                message: error.localizedDescription,
                recoverySuggestion: "Check folder permissions, Git configuration, and GitHub SSH access.",
                technicalDetailsLogId: nil
            )
        }

        switch userError.code {
        case "interrupted_operation", "repository_locked", "large_files_blocked":
            config.folders[index].lastStatus = .needsAttention
        case "merge_failed":
            config.folders[index].lastStatus = .conflict
        default:
            config.folders[index].lastStatus = .error
        }
        config.folders[index].lastError = userError
        config.folders[index].lastCheckedAt = Date()
        config.folders[index].updatedAt = Date()
        lastMessage = "\(config.folders[index].name): \(userError.message)"
    }

    private func startScheduler() {
        scheduler?.invalidate()
        scheduler = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncDueFolders()
            }
        }
    }

    private func syncLaunchAtLoginStateFromSystem() {
        let isEnabled = loginItemService.isEnabled
        if config.app.launchAtLogin != isEnabled {
            config.app.launchAtLogin = isEnabled
            try? configStore.save(config)
        }
    }

    private func syncOptions(githubToken: String? = nil) -> GitSyncOptions {
        let token = githubToken ?? (try? keychainService.load())
        return GitSyncOptions(
            gitAuthorName: config.app.gitAuthorName,
            gitAuthorEmail: config.app.gitAuthorEmail,
            githubToken: token,
            sshPrivateKeyPath: config.app.sshPrivateKeyPath,
            sshPrivateKeyBookmarkData: config.app.sshPrivateKeyBookmarkData
        )
    }

    private func normalizedBranch(_ branch: String) -> String {
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? config.app.defaultBranch : trimmed
    }

    private func normalizedInterval(_ value: Int) -> Int {
        let allowed = [5, 15, 30, 60]
        return allowed.contains(value) ? value : config.app.defaultSyncIntervalMinutes
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
