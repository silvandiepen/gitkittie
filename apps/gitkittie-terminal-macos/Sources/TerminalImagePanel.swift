import SwiftUI
#if os(iOS)
import PhotosUI
#endif

struct TerminalImagePanel: View {
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var issue: String?
    #if os(iOS)
    @State private var photo: PhotosPickerItem?
    #endif
    let choose: (TerminalImage) -> Void

    var body: some View {
        TerminalSheet(title: "Add Image") {
            VStack(alignment: .leading, spacing: 18) {
                #if os(iOS)
                PhotosPicker(selection: $photo, matching: .images) {
                    Label("Choose Photo", systemImage: "photo")
                }
                #endif
                Button("Choose Image File", systemImage: "folder") { importing = true }
                PasteButton(payloadType: TerminalImage.self) { images in
                    if let first = images.first { accept(first) }
                }
                .accessibilityIdentifier("terminal-paste-image")
                Text("Uploads the image to the host and inserts its path at the cursor.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                }
            }
            .padding(24)
        } secondary: {
            Button("Cancel") { dismiss() }
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
        } primary: {
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            do {
                let url = try result.get()
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                accept(try TerminalImage.read(url))
            } catch { issue = error.localizedDescription }
        }
        #if os(iOS)
        .task(id: photo) {
            guard let photo else { return }
            do {
                guard let data = try await photo.loadTransferable(type: Data.self) else {
                    throw TerminalHostError.detail("This photo couldn’t be opened.")
                }
                if !Task.isCancelled { accept(TerminalImage(data: data)) }
            } catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
        #endif
        #if os(macOS)
        .frame(width: 380, height: 250)
        #endif
    }

    private func accept(_ image: TerminalImage) {
        choose(image)
        dismiss()
    }
}
