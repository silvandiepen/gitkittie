import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ProjectFeedbackCapture: View {
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var photo: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var strokes: [[CGPoint]] = []
    @State private var drawing = false
    @State private var importsFile = false
    #if DEBUG
    @State private var exportsFixture = false
    @State private var fixtureDocument: FeedbackFixtureDocument?
    #endif
    @State private var error: String?
    @AppStorage("build.triageFeedbackWithCodex") private var automaticTriage = true
    let codexConnected: Bool
    let busy: Bool
    let save: (String, Data?, Bool) -> Bool

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section("App Preview") {
                        if let image {
                            GeometryReader { proxy in
                                ZStack {
                                    Image(uiImage: image).resizable().scaledToFit()
                                    Canvas { context, size in
                                        for stroke in strokes {
                                            let path = Self.path(stroke, size: size)
                                            context.stroke(path, with: .color(.red), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                                        }
                                    }
                                    .contentShape(Rectangle())
                                    .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                                        let point = CGPoint(x: min(max(value.location.x / proxy.size.width, 0), 1),
                                                            y: min(max(value.location.y / proxy.size.height, 0), 1))
                                        if drawing { strokes[strokes.count - 1].append(point) }
                                        else { strokes.append([point]); drawing = true }
                                    }.onEnded { _ in drawing = false })
                                }
                            }
                            .aspectRatio(image.size.width / image.size.height, contentMode: .fit)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("App screenshot")
                            .accessibilityValue(strokes.isEmpty ? "No marks" : strokes.count == 1 ? "1 mark" : "\(strokes.count) marks")
                            .accessibilityIdentifier("build.feedback.screenshot")
                            .accessibilityHint("Describe the areas you want to change in the feedback field.")
                            .accessibilityAddTraits(.isImage)
                            Button("Undo Mark", systemImage: "arrow.uturn.backward") {
                                if !strokes.isEmpty { strokes.removeLast() }
                            }.disabled(strokes.isEmpty)
                        }
                        PhotosPicker(selection: $photo, matching: .images) {
                            Label(image == nil ? "Choose App Screenshot" : "Replace Screenshot", systemImage: "photo.on.rectangle")
                        }
                        Button("Import Screenshot from Files", systemImage: "folder") { importsFile = true }
                        #if DEBUG
                        if BuildOnboardingDraftScope.verificationID != nil,
                           ProcessInfo.processInfo.environment["GITKITTIE_BUILD_FEEDBACK_FILE_FIXTURE"] == "1" {
                            Button("Export Test Screenshot", systemImage: "square.and.arrow.up") {
                                do {
                                    fixtureDocument = FeedbackFixtureDocument(data: try Data(contentsOf: URL.documentsDirectory.appending(path: "FeedbackAcceptanceScreenshot.png")))
                                    exportsFixture = true
                                } catch { self.error = error.localizedDescription }
                            }
                        }
                        #endif
                    }
                    Section("Feedback") {
                        TextField("Describe what you want to change", text: $note, axis: .vertical).lineLimit(4...12)
                            .accessibilityLabel("Feedback description")
                            .accessibilityIdentifier("build.feedback.description")
                        DictationButton(text: $note, identifier: "dictateFeedback", appName: "GitKittie Build", title: "Dictate Feedback")
                        Toggle("Create Follow-Up Tickets with Codex", isOn: $automaticTriage).disabled(!codexConnected)
                        if !codexConnected { Text("Connect ChatGPT to have Codex draft follow-up tickets.").font(.footnote) }
                        if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
                    }
                }.themedRows()
            }
            .themedList()
            .navigationTitle("Capture Feedback")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
                        let description = text.isEmpty ? "Review the changes marked on this app screenshot." : text
                        let attachment = image.flatMap { Self.annotated($0, strokes: strokes) }
                        if image != nil && attachment == nil { error = "The screenshot could not be saved."; return }
                        if save(description, attachment, automaticTriage && codexConnected) { dismiss() }
                        else { error = "Could not save your feedback. Try again." }
                    }.disabled(busy || (note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && strokes.isEmpty))
                }
            }
            #if DEBUG
            .fileExporter(isPresented: $exportsFixture, document: fixtureDocument, contentType: .png,
                          defaultFilename: "FeedbackAcceptanceScreenshot") { result in
                if case .failure(let error) = result { self.error = error.localizedDescription }
            }
            .onAppear {
                guard BuildOnboardingDraftScope.verificationID != nil,
                      ProcessInfo.processInfo.environment["GITKITTIE_BUILD_FEEDBACK_SCREENSHOT_FIXTURE"] == "1",
                      image == nil else { return }
                do {
                    let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                               appropriateFor: nil, create: false)
                    loadImage(try Data(contentsOf: documents.appending(path: "FeedbackAcceptanceScreenshot.png")))
                } catch { self.error = error.localizedDescription }
            }
            #endif
            .onChange(of: photo) { _, selected in
                guard let selected else { return }
                Task {
                    do {
                        guard let data = try await selected.loadTransferable(type: Data.self) else { return }
                        loadImage(data)
                    } catch { self.error = error.localizedDescription }
                }
            }
            .fileImporter(isPresented: $importsFile, allowedContentTypes: [.image]) { result in
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    loadImage(try Data(contentsOf: url))
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    private func loadImage(_ data: Data) {
        guard let source = UIImage(data: data), source.size.width > 0, source.size.height > 0 else {
            error = "Choose a valid screenshot."
            return
        }
        let scale = min(1, 1800 / max(source.size.width, source.size.height))
        let size = CGSize(width: source.size.width * scale, height: source.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            source.draw(in: CGRect(origin: .zero, size: size))
        }
        strokes = []
        drawing = false
        error = nil
    }

    static func annotated(_ image: UIImage, strokes: [[CGPoint]]) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: format).jpegData(withCompressionQuality: 0.88) { context in
            image.draw(in: CGRect(origin: .zero, size: image.size))
            context.cgContext.setStrokeColor(UIColor.red.cgColor)
            context.cgContext.setLineWidth(max(5, image.size.width * 0.012))
            context.cgContext.setLineCap(.round)
            context.cgContext.setLineJoin(.round)
            for stroke in strokes {
                context.cgContext.addPath(Self.path(stroke, size: image.size).cgPath)
                context.cgContext.strokePath()
            }
        }
    }

    private static func path(_ stroke: [CGPoint], size: CGSize) -> Path {
        Path { path in
            guard let first = stroke.first else { return }
            path.move(to: CGPoint(x: first.x * size.width, y: first.y * size.height))
            if stroke.count == 1 {
                path.addLine(to: CGPoint(x: first.x * size.width + 0.1, y: first.y * size.height + 0.1))
            }
            for point in stroke.dropFirst() { path.addLine(to: CGPoint(x: point.x * size.width, y: point.y * size.height)) }
        }
    }
}

#if DEBUG
private struct FeedbackFixtureDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.png]
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
#endif
