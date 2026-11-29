import SwiftUI
import UIKit

/// A native crop surface: drag inside the frame to move it and drag a corner to resize.
struct ImageCropSheet: View {
    @Environment(\.dismiss) private var dismiss
    let image: UIImage
    let onCrop: (CGRect) -> Void
    @State private var crop = CGRect(x: 0.08, y: 0.08, width: 0.84, height: 0.84)
    @State private var dragStartCrop = CGRect(x: 0.08, y: 0.08, width: 0.84, height: 0.84)
    @State private var hasStartedDrag = false

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let imageRect = fittedImageRect(in: geometry.size)
                ZStack(alignment: .topLeading) {
                    Image(uiImage: image)
                        .resizable().scaledToFit()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                    Rectangle()
                        .stroke(.white, lineWidth: 2)
                        .background(.white.opacity(0.06))
                        .frame(width: crop.width * imageRect.width, height: crop.height * imageRect.height)
                        .position(x: imageRect.minX + (crop.midX * imageRect.width),
                                  y: imageRect.minY + (crop.midY * imageRect.height))
                        .contentShape(Rectangle())
                        .gesture(DragGesture().onChanged { value in
                            if !hasStartedDrag { dragStartCrop = crop; hasStartedDrag = true }
                            let dx = value.translation.width / imageRect.width
                            let dy = value.translation.height / imageRect.height
                            crop.origin.x = min(max(dragStartCrop.origin.x + dx, 0), 1 - dragStartCrop.width)
                            crop.origin.y = min(max(dragStartCrop.origin.y + dy, 0), 1 - dragStartCrop.height)
                            crop.size = dragStartCrop.size
                        }.onEnded { _ in hasStartedDrag = false })
                    ForEach(CropCorner.allCases, id: \.self) { corner in
                        Circle().fill(.white).frame(width: 24, height: 24)
                            .overlay(Circle().stroke(.black.opacity(0.55), lineWidth: 1))
                            .position(cornerPosition(corner, imageRect: imageRect))
                            .gesture(DragGesture().onChanged { value in
                                if !hasStartedDrag { dragStartCrop = crop; hasStartedDrag = true }
                                resize(corner, translation: value.translation, imageRect: imageRect)
                            }.onEnded { _ in hasStartedDrag = false })
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            }
            .navigationTitle("Crop Image")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Crop") { onCrop(crop); dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text("Drag the frame to move it. Drag a corner to resize.")
                    .font(.footnote).foregroundStyle(.white.opacity(0.8)).padding()
            }
            .background(.black)
        }
        .preferredColorScheme(.dark)
    }

    private func fittedImageRect(in size: CGSize) -> CGRect {
        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0 else { return CGRect(origin: .zero, size: size) }
        let scale = min(size.width / imageSize.width, size.height / imageSize.height)
        let fitted = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2,
                      width: fitted.width, height: fitted.height)
    }

    private func cornerPosition(_ corner: CropCorner, imageRect: CGRect) -> CGPoint {
        let x = imageRect.minX + (corner.isRight ? crop.maxX : crop.minX) * imageRect.width
        let y = imageRect.minY + (corner.isBottom ? crop.maxY : crop.minY) * imageRect.height
        return CGPoint(x: x, y: y)
    }

    private func resize(_ corner: CropCorner, translation: CGSize, imageRect: CGRect) {
        let dx = translation.width / imageRect.width
        let dy = translation.height / imageRect.height
        let minSide: CGFloat = 0.12
        if corner.isRight {
            crop.origin.x = dragStartCrop.minX
            crop.size.width = min(max(dragStartCrop.width + dx, minSide), 1 - dragStartCrop.minX)
        } else {
            let newX = min(max(dragStartCrop.minX + dx, 0), dragStartCrop.maxX - minSide)
            crop.size.width = dragStartCrop.maxX - newX
            crop.origin.x = newX
        }
        if corner.isBottom {
            crop.origin.y = dragStartCrop.minY
            crop.size.height = min(max(dragStartCrop.height + dy, minSide), 1 - dragStartCrop.minY)
        } else {
            let newY = min(max(dragStartCrop.minY + dy, 0), dragStartCrop.maxY - minSide)
            crop.size.height = dragStartCrop.maxY - newY
            crop.origin.y = newY
        }
    }
}

private enum CropCorner: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    var isRight: Bool { self == .topRight || self == .bottomRight }
    var isBottom: Bool { self == .bottomLeft || self == .bottomRight }
}
