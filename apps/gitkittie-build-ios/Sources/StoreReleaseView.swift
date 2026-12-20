import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct StoreReleaseView: View {
    private enum ImportKind { case icon, screenshots }

    let package: StoreReleasePackage
    var draftWithCodex: ((StoreListingDraft, @escaping (StoreListingDraft?) -> Void) -> Void)? = nil
    @State private var drafting = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var draft = StoreListingDraft()
    @State private var iconExists = false
    @State private var screenshots: [URL] = []
    @State private var importKind = ImportKind.icon
    @State private var picking = false
    @State private var reviewed = false
    @State private var loaded = false
    @State private var archive: URL?
    @State private var exporting = false
    @State private var error: String?

    var body: some View {
        Form {
            Group {
            Section("Store Listing") {
                if let draftWithCodex {
                    Button("Draft Store Listing with Codex", systemImage: "sparkles") {
                        drafting = true
                        error = nil
                        draftWithCodex(draft) { proposal in
                            drafting = false
                            guard let proposal else { error = "Codex could not draft the listing. Try again."; return }
                            draft = proposal
                            invalidateReview()
                        }
                    }.disabled(drafting)
                    if drafting { ProgressView("Drafting store copy and privacy details…") }
                }
                TextField("App Store name", text: Binding(get: { draft.storeName ?? package.title }, set: { draft.storeName = $0 }))
                Picker("Listing language", selection: Binding(get: { draft.listingLocale }, set: { draft.locale = $0 })) {
                    ForEach(["en-US", "en-GB", "nl-NL", "de-DE", "fr-FR", "es-ES", "it-IT", "pt-PT", "pt-BR"], id: \.self) { Text(Locale.current.localizedString(forIdentifier: $0) ?? $0).tag($0) }
                }
                TextField("Subtitle", text: $draft.subtitle)
                TextField("Keywords", text: $draft.keywords)
                TextField("Description", text: $draft.description, axis: .vertical)
                    .lineLimit(4...12)
            }
            Section("Privacy and Review") {
                TextField("Support URL", text: Binding(get: { draft.supportURL ?? "" }, set: { draft.supportURL = $0 }))
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Privacy policy URL", text: $draft.privacyPolicyURL)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Data collected, how it’s used, and third-party services", text: $draft.privacyNotes, axis: .vertical)
                    .lineLimit(3...9)
                TextField("App Review notes", text: $draft.reviewNotes, axis: .vertical)
                    .lineLimit(3...9)
                Link("App Privacy in App Store Connect",
                     destination: URL(string: "https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy/")!)
            }
            Section("App Icon and Screenshots") {
                if let data = package.iconData, let icon = UIImage(data: data) {
                    Image(uiImage: icon).resizable().scaledToFit().frame(width: 92, height: 92)
                        .clipShape(RoundedRectangle(cornerRadius: 20)).accessibilityLabel("App icon preview")
                }
                Button(iconExists ? "Replace App Icon" : "Import App Icon", systemImage: "app.dashed") {
                    importKind = .icon
                    picking = true
                }
                PhotosPicker(selection: $photos, maxSelectionCount: 10, matching: .images) {
                    Label("Choose App Screenshots", systemImage: "photo.on.rectangle")
                }
                Button("Import Screenshots from Files", systemImage: "folder") {
                    importKind = .screenshots
                    picking = true
                }
                ForEach(Array(screenshots.enumerated()), id: \.element) { index, image in
                    if let preview = UIImage(contentsOfFile: image.path) {
                        Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 220)
                            .frame(maxWidth: .infinity).accessibilityLabel("Screenshot \(index + 1)")
                    }
                    LabeledContent("Screenshot \(index + 1)") {
                        Button("Remove Screenshot \(index + 1)", systemImage: "trash", role: .destructive) {
                            update { try package.removeScreenshot(image) }
                        }
                        .labelStyle(.iconOnly)
                    }
                }
                Link("Apple Screenshot Sizes",
                     destination: URL(string: "https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/")!)
            }
            Section {
                Toggle("I’ve reviewed the listing, privacy details, and images", isOn: $reviewed)
                Button("Prepare Review Package", systemImage: "archivebox", action: prepare)
                    .disabled(!canExport || exporting)
                if exporting { ProgressView("Preparing review package") }
                if let archive {
                    ShareLink(item: archive) { Label("Share Review Package", systemImage: "square.and.arrow.up") }
                }
            } header: {
                Text("Review Package")
            } footer: {
                Text("Prepare a ZIP of the reviewed materials, including Fastlane metadata and screenshots for your App Store Connect submission.")
            }
            if let error { Section { Text(error) } }
            }.themedRows()
        }
        .navigationTitle("App Store Materials")
        .themedList()
        .disabled(exporting || drafting)
        .onChange(of: photos) { _, selected in
            guard !selected.isEmpty else { return }
            Task {
                do {
                    var data: [Data] = []
                    for photo in selected {
                        guard let contents = try await photo.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadCorruptFile) }
                        data.append(contents)
                    }
                    update { try package.importScreenshotData(data) }
                    photos = []
                } catch { self.error = error.localizedDescription }
            }
        }
        .task {
            do {
                draft = try package.draft
                screenshots = try package.screenshots()
                iconExists = package.iconExists
                loaded = true
            } catch { self.error = error.localizedDescription }
        }
        .onChange(of: draft) {
            guard loaded else { return }
            invalidateReview()
            do {
                try package.save(draft)
                error = nil
            } catch { self.error = error.localizedDescription }
        }
        .onChange(of: reviewed) {
            if !reviewed { archive = nil }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: importKind == .icon ? [.image] : [.png, .jpeg],
                      allowsMultipleSelection: importKind == .screenshots) { result in
            update {
                let files = try result.get()
                switch importKind {
                case .icon:
                    if let file = files.first { try package.importIcon(file) }
                case .screenshots:
                    try package.importScreenshots(files)
                }
            }
        }
    }

    private var canExport: Bool {
        let privacyURL = URL(string: draft.privacyPolicyURL)
        let supportURL = URL(string: draft.supportURL ?? "")
        let name = (draft.storeName ?? package.title).trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name.count <= 30 && ["http", "https"].contains(supportURL?.scheme ?? "") && supportURL?.host != nil && reviewed && iconExists && !screenshots.isEmpty && draft.validProposal &&
            !draft.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !draft.privacyNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            ["http", "https"].contains(privacyURL?.scheme ?? "") && privacyURL?.host != nil
    }

    private func prepare() {
        let listing = draft
        exporting = true
        Task {
            defer { exporting = false }
            do {
                try package.save(listing)
                archive = try await Task.detached(priority: .userInitiated) { try package.export() }.value
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }

    private func invalidateReview() {
        reviewed = false
        archive = nil
    }

    private func update(_ change: () throws -> Void) {
        do {
            try change()
            screenshots = try package.screenshots()
            iconExists = package.iconExists
            invalidateReview()
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
