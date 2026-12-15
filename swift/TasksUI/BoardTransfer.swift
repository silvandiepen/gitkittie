import GitKanbanKit
import GitKittieKit
import SwiftUI
import UniformTypeIdentifiers

/// A JSON export being saved.
struct BoardExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

/// Export and import of boards as JSON (GKT-018): the File menu on the Mac, the board menu on
/// the iPhone and iPad. Import shows what it would do first and writes nothing until asked.
struct BoardTransferModifier: ViewModifier {
    @Environment(AppModel.self) private var model
    @State private var document: BoardExportDocument?
    @State private var fileName = "Tasks.json"
    @State private var isExporting = false
    @State private var isImporting = false
    @State private var pending: PendingImport?
    @State private var message: String?
    #if os(iOS)
    @State private var shared: URL?
    #endif

    struct PendingImport: Identifiable {
        let id = UUID()
        var file: BoardExportFile
        var plan: ImportPlan
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: model.transferRequest) { _, request in
                guard let request else { return }
                model.transferRequest = nil
                Task { await handle(request) }
            }
            #if os(macOS)
            .fileExporter(isPresented: $isExporting, document: document, contentType: .json, defaultFilename: fileName) { result in
                if case .failure(let error) = result { message = "Could not save the export: \(error.localizedDescription)" }
            }
            #else
            .sheet(item: Binding(get: { shared.map(SharedFile.init) }, set: { if $0 == nil { shared = nil } })) { file in
                ShareSheet(items: [file.url])
            }
            #endif
            .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json]) { result in
                Task { await read(result) }
            }
            .sheet(item: $pending) { item in
                ImportSummarySheet(pending: item) { replacing in
                    pending = nil
                    Task {
                        let result = await model.performImport(item.plan, replacing: replacing)
                        message = result.summary
                    }
                } cancel: { pending = nil }
            }
            .alert("Tasks", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            } message: { Text(message ?? "") }
    }

    #if os(iOS)
    private struct SharedFile: Identifiable { let url: URL; var id: URL { url } }
    #endif

    private func handle(_ request: BoardTransferRequest) async {
        switch request {
        case .importFile: isImporting = true
        case .exportOpenBoard:
            guard let file = await model.exportOpenBoard() else { message = "Open a board to export it."; return }
            present(file, name: model.exportFileName(all: false))
        case .exportAll:
            present(await model.exportAllBoards(), name: model.exportFileName(all: true))
        }
    }

    private func present(_ file: BoardExportFile, name: String) {
        guard let data = try? file.encoded() else { message = "Could not make the export."; return }
        fileName = name
        #if os(macOS)
        document = BoardExportDocument(data: data)
        isExporting = true
        #else
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do { try data.write(to: url, options: .atomic); shared = url }
        catch { message = "Could not make the export: \(error.localizedDescription)" }
        #endif
    }

    private func read(_ result: Result<URL, Error>) async {
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let file = try BoardExportFile.decode(Data(contentsOf: url))
            let plan = await model.importPlan(for: file)
            pending = PendingImport(file: file, plan: plan)
        } catch {
            message = error.localizedDescription
        }
    }
}

extension View {
    /// Export and import of boards as JSON, asked for through `AppModel.transferRequest`.
    func boardTransfer() -> some View { modifier(BoardTransferModifier()) }
}

/// What an import would do, before it does anything.
private struct ImportSummarySheet: View {
    let pending: BoardTransferModifier.PendingImport
    let run: (Bool) -> Void
    let cancel: () -> Void
    @State private var replacing = false

    var body: some View {
        let plan = pending.plan
        VStack(alignment: .leading, spacing: 14) {
            Text("Import Tasks").font(.title3.weight(.semibold))
            Text("\(pending.file.cardCount) tasks in the file, exported \(pending.file.exportedAt).").font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                summaryRow("plus.circle", "\(plan.creating) new", "added to their lanes")
                summaryRow("equal.circle", "\(plan.identical) unchanged", "already on the board, the same")
                summaryRow("exclamationmark.triangle", "\(plan.differing) differ", replacing ? "will be replaced by the file's version" : "kept as they are")
                if plan.skipped > 0 { summaryRow("minus.circle", "\(plan.skipped) skipped", "no matching lane, or the file name is taken") }
                if !plan.unmatchedBoards.isEmpty { summaryRow("questionmark.circle", "Not added here", plan.unmatchedBoards.joined(separator: ", ")) }
            }
            if plan.differing > 0 {
                Toggle("Replace the \(plan.differing) that differ", isOn: $replacing).toggleStyle(.switch)
            }
            Text("Changes go through the normal queue and are committed together.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(plan.toWrite(replacing: replacing).isEmpty ? "Nothing to Import" : "Import \(plan.toWrite(replacing: replacing).count)") { run(replacing) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(plan.toWrite(replacing: replacing).isEmpty)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 440)
        #endif
        .presentationDetents([.medium])
    }

    private func summaryRow(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).frame(width: 20).foregroundStyle(.secondary)
            Text(title).font(.callout.weight(.semibold))
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
    }
}
