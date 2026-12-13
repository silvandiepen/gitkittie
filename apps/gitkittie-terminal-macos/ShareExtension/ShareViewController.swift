import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let contents = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        let provider = contents.flatMap { $0.attachments ?? [] }
            .first { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        let controller = UIHostingController(rootView: ScreenshotSharePicker(provider: provider) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        })
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        controller.didMove(toParent: self)
    }
}

private struct ScreenshotSharePicker: View {
    let provider: NSItemProvider?
    let close: () -> Void
    @State private var targets: [TerminalScreenshotTarget] = []
    @State private var selected: TerminalScreenshotTarget?
    @State private var issue: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            List {
                if let issue { Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange) }
                if targets.isEmpty {
                    ContentUnavailableView("No Sessions Available", systemImage: "terminal",
                                           description: Text("Open Terminal and connect to a host with input access."))
                } else {
                    ForEach(targets) { target in
                        Button {
                            selected = target
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(target.sessionName).fontWeight(.medium)
                                    Text(target.hostName).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selected == target { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    Text("Terminal inserts the screenshot path when you open the selected session and have input.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if busy { ProgressView("Preparing screenshot…") }
            }
            .navigationTitle("Share to Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close).disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Queue") { submit() }.disabled(selected == nil || busy || provider == nil)
                }
            }
        }
        .task {
            do { targets = try TerminalScreenshotInbox.targets() }
            catch { issue = error.localizedDescription }
        }
    }

    private func submit() {
        guard let provider, let target = selected, !busy else { return }
        busy = true
        issue = nil
        Task {
            defer { busy = false }
            do {
                let png = try await loadImage(from: provider)
                try TerminalScreenshotInbox.enqueue(TerminalSharedScreenshot(target: target, png: png))
                close()
            } catch { issue = error.localizedDescription }
        }
    }

    private func loadImage(from provider: NSItemProvider) async throws -> Data {
        let types = [UTType.png.identifier, UTType.jpeg.identifier, UTType.image.identifier]
            + provider.registeredTypeIdentifiers.filter { UTType($0)?.conforms(to: .image) == true }
        var attempted: Set<String> = []
        for type in types where attempted.insert(type).inserted && provider.hasItemConformingToTypeIdentifier(type) {
            if let image = await loadImageData(from: provider, type: type) {
                return try Self.pngData(for: image)
            }
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let image: UIImage? = await withCheckedContinuation { resume in
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url = item as? URL
                    let image = url.flatMap { $0.isFileURL ? UIImage(contentsOfFile: $0.path) : nil }
                    resume.resume(returning: image)
                }
            }
            if let image { return try Self.pngData(for: image) }
        }

        if provider.canLoadObject(ofClass: UIImage.self) {
            return try await withCheckedThrowingContinuation { resume in
                provider.loadObject(ofClass: UIImage.self) { item, error in
                    do {
                        guard let image = item as? UIImage else { throw error ?? CocoaError(.fileReadCorruptFile) }
                        resume.resume(returning: try Self.pngData(for: image))
                    } catch { resume.resume(throwing: error) }
                }
            }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    private func loadImageData(from provider: NSItemProvider, type: String) async -> UIImage? {
        await withCheckedContinuation { resume in
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                resume.resume(returning: data.flatMap { UIImage(data: $0) })
            }
        }
    }

    private static func pngData(for image: UIImage) throws -> Data {
        let limit = 8 * 1024 * 1024
        let size = image.size
        let largest = max(size.width, size.height)
        guard largest.isFinite, largest > 0 else { throw CocoaError(.fileReadCorruptFile) }
        if largest * image.scale <= 2048, let data = image.pngData(), data.count <= limit { return data }
        let ratio = min(1, 2048 / largest)
        let target = CGSize(width: max(1, size.width * ratio), height: max(1, size.height * ratio))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: target, format: format).pngData { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        guard data.count <= limit else { throw TerminalScreenshotInbox.Failure.imageTooLarge }
        return data
    }

}
