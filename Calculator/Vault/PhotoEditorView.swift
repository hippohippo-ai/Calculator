import SwiftUI
import UIKit
import ImageIO
import CoreImage
import UniformTypeIdentifiers

/// Non-destructive photo editor: 90° rotation and freeform corner-handle cropping.
/// Saving stores a new encrypted edited copy; the original encrypted blob stays untouched.
struct PhotoEditorView: View {
    @EnvironmentObject private var appModel: AppModel
    @Environment(\.dismiss) private var dismiss

    let item: VaultItem

    @State private var sourceImage: UIImage?
    /// Downscaled upright copy used only for on-screen cropping/rotation preview.
    @State private var displaySource: UIImage?
    @State private var rotatedPreview: UIImage?
    @State private var quarterTurns = 0
    @State private var cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var rotateGeneration = 0
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var repository: VaultRepository { appModel.repository }

    private let fullCropRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    private var hasChanges: Bool {
        quarterTurns != 0 || cropRect != fullCropRect
    }

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            if let preview = rotatedPreview {
                VStack(spacing: 0) {
                    topBar
                    editorCanvas(preview)
                    bottomBar
                }
            } else if isLoading {
                VStack(spacing: 14) {
                    ProgressView()
                        .tint(.white)
                    Text("正在解密并准备预览…")
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.72))
                }
            } else {
                loadFailureView
            }

            if isSaving {
                Color.black.opacity(0.55)
                    .ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView()
                        .tint(.white)
                    Text("正在加密保存修改后的版本…")
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.85))
                }
                .padding(20)
                .background(Color.black.opacity(0.6))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
        .statusBarHidden(true)
        .task(id: item.id) {
            await loadImage()
        }
        .alert(
            "无法完成操作",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Subviews

    private var topBar: some View {
        HStack(spacing: 12) {
            Button("取消") {
                dismiss()
            }
            .font(.system(size: 15, weight: .medium))
            .foregroundColor(.white.opacity(0.85))
            .disabled(isSaving)

            Spacer(minLength: 8)

            Text("编辑照片")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white)

            Spacer(minLength: 8)

            Button {
                save()
            } label: {
                Text("保存")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(hasChanges ? AppTheme.accent : Color.white.opacity(0.16))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!hasChanges || isSaving)
            .opacity(hasChanges ? 1.0 : 0.6)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    private func editorCanvas(_ preview: UIImage) -> some View {
        GeometryReader { geo in
            let available = CGSize(width: max(geo.size.width - 28, 1), height: max(geo.size.height - 20, 1))
            let fitted = PhotoEditRenderer.aspectFit(size: preview.size, in: available)
            let fitSize = fitted.size
            ZStack {
                Image(uiImage: preview)
                    .resizable()
                    .frame(width: fitSize.width, height: fitSize.height)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                CropOverlay(cropRect: $cropRect)
                    .frame(width: fitSize.width, height: fitSize.height)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if item.isLivePhoto {
                Text("保存编辑后将暂时隐藏实况播放，可在菜单中“恢复原图”重新播放")
                    .font(.system(size: 11))
                    .foregroundColor(AppTheme.warning.opacity(0.9))
                    .multilineTextAlignment(.center)
            }
            Text("拖动四角裁剪 · 点击旋转按钮旋转 90°")
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.55))

            HStack(spacing: 12) {
                toolButton(title: "向左旋转", systemImage: "rotate.left") {
                    rotate(by: -1)
                }
                .disabled(isSaving)

                toolButton(title: "向右旋转", systemImage: "rotate.right") {
                    rotate(by: 1)
                }
                .disabled(isSaving)

                toolButton(title: "重置", systemImage: "arrow.counterclockwise") {
                    resetAdjustments()
                }
                .disabled(isSaving || !hasChanges)
                .opacity(hasChanges ? 1.0 : 0.5)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 16)
    }

    private func toolButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.14))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var loadFailureView: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 40, weight: .regular))
                .foregroundColor(.white.opacity(0.55))
            Text("无法编辑这张照片")
                .font(.headline)
                .foregroundColor(.white)
            Text(errorMessage ?? "照片解密失败或文件已损坏。")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.62))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
            Button("返回图库") {
                dismiss()
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(Color.white.opacity(0.14))
            .foregroundColor(.white)
            .clipShape(Capsule())
        }
    }

    // MARK: - Loading & actions

    private func loadImage() async {
        isLoading = true
        errorMessage = nil
        let image = await repository.loadPhotoAsync(for: item)
        guard !Task.isCancelled else { return }
        guard let image = image else {
            errorMessage = "照片解密失败或文件已损坏。"
            isLoading = false
            return
        }
        sourceImage = image
        // Building the preview bitmap is done off the main thread; full-resolution data is
        // kept only for the final render so a large imported photo cannot freeze the UI.
        DispatchQueue.global(qos: .userInitiated).async {
            let preview = PhotoEditRenderer.downscaled(image, maxPixelSize: 2048)
            DispatchQueue.main.async {
                displaySource = preview
                rotatedPreview = preview
                isLoading = false
            }
        }
    }

    private func rotate(by turns: Int) {
        guard let previewSource = displaySource, !isSaving else { return }
        let step = ((turns % 4) + 4) % 4
        let normalized = ((quarterTurns + turns) % 4 + 4) % 4
        quarterTurns = normalized
        // Keep the crop region anchored to the same part of the picture while rotating.
        cropRect = PhotoEditRenderer.rotateUnitRect(cropRect, clockwiseQuarterTurns: step)
        rotateGeneration += 1
        let generation = rotateGeneration
        DispatchQueue.global(qos: .userInitiated).async {
            let rotated = PhotoEditRenderer.rotated(previewSource, quarterTurns: normalized)
            DispatchQueue.main.async {
                guard generation == rotateGeneration else { return }
                rotatedPreview = rotated
            }
        }
    }

    private func resetAdjustments() {
        guard let previewSource = displaySource, !isSaving else { return }
        quarterTurns = 0
        cropRect = fullCropRect
        rotateGeneration += 1
        rotatedPreview = previewSource
    }

    private func save() {
        guard let source = sourceImage, hasChanges, !isSaving else { return }
        isSaving = true
        let turns = quarterTurns
        let crop = cropRect
        let originalExtension = (item.originalName as NSString).pathExtension.lowercased()
        let itemID = item.id
        // Full-resolution rotation, cropping and encoding run off the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            let payload: (data: Data, fileExtension: String)? = autoreleasepool { () -> (data: Data, fileExtension: String)? in
                let rendered = PhotoEditRenderer.render(image: source, quarterTurns: turns, unitCropRect: crop)
                switch originalExtension {
                case "tif", "tiff":
                    guard let data = PhotoEditRenderer.tiffData(from: rendered) else { return nil }
                    return (data, "tiff")
                case "png":
                    // Keep PNG lossless with its alpha channel intact.
                    guard let data = rendered.pngData() else { return nil }
                    return (data, "png")
                case "heic", "heif":
                    if let data = PhotoEditRenderer.heicData(from: rendered, quality: 0.92) {
                        return (data, "heic")
                    }
                    guard let fallback = rendered.jpegData(compressionQuality: 0.95) else { return nil }
                    return (fallback, "jpg")
                default:
                    guard let data = rendered.jpegData(compressionQuality: 0.95) else { return nil }
                    return (data, "jpg")
                }
            }
            DispatchQueue.main.async {
                guard let payload = payload else {
                    isSaving = false
                    errorMessage = "无法生成编辑后的图片数据，请重试。"
                    return
                }
                repository.saveEditedPhoto(
                    itemID: itemID,
                    imageData: payload.data,
                    fileExtension: payload.fileExtension
                ) { result in
                    isSaving = false
                    switch result {
                    case .success:
                        dismiss()
                    case .failure(let error):
                        errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    }
                }
            }
        }
    }
}

// MARK: - Image rendering

enum PhotoEditRenderer {
    private static let sharedCIContext = CIContext(options: [CIContextOption.cacheIntermediates: false])

    /// Returns an upright preview copy whose longest pixel edge is at most `maxPixelSize`.
    /// Used for on-screen display so rotating never allocates full-resolution bitmaps.
    static func downscaled(_ image: UIImage, maxPixelSize: CGFloat) -> UIImage {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        guard pixelWidth > 0, pixelHeight > 0, maxPixelSize > 0 else { return image }
        let longest = max(pixelWidth, pixelHeight)
        let ratio = min(1, maxPixelSize / longest)
        let targetSize = CGSize(
            width: max((pixelWidth * ratio).rounded(), 1),
            height: max((pixelHeight * ratio).rounded(), 1)
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    /// Returns an upright copy of `image` in its pixel dimensions (EXIF orientation applied).
    static func normalized(_ image: UIImage) -> UIImage {
        if image.imageOrientation == .up, image.scale == 1, let cgImage = image.cgImage,
           CGFloat(cgImage.width) == image.size.width, CGFloat(cgImage.height) == image.size.height {
            return image
        }
        let pixelSize = CGSize(
            width: max((image.size.width * image.scale).rounded(), 1),
            height: max((image.size.height * image.scale).rounded(), 1)
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: pixelSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: pixelSize))
        }
    }

    /// Rotates clockwise by `quarterTurns * 90°`.
    static func rotated(_ image: UIImage, quarterTurns: Int) -> UIImage {
        let base = normalized(image)
        let turns = ((quarterTurns % 4) + 4) % 4
        guard turns != 0 else { return base }
        let baseSize = base.size
        let targetSize = turns % 2 == 1
            ? CGSize(width: baseSize.height, height: baseSize.width)
            : baseSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: targetSize, format: format).image { context in
            let cg = context.cgContext
            switch turns {
            case 1:
                cg.translateBy(x: targetSize.width, y: 0)
                cg.rotate(by: .pi / 2)
            case 2:
                cg.translateBy(x: targetSize.width, y: targetSize.height)
                cg.rotate(by: .pi)
            case 3:
                cg.translateBy(x: 0, y: targetSize.height)
                cg.rotate(by: -.pi / 2)
            default:
                break
            }
            base.draw(in: CGRect(origin: .zero, size: baseSize))
        }
    }

    /// Crops `image` using a unit rectangle (0...1, origin top-left) in the upright image.
    static func cropped(_ image: UIImage, unitRect: CGRect) -> UIImage {
        let base = normalized(image)
        guard let cgImage = base.cgImage else { return base }
        let pixelWidth = CGFloat(cgImage.width)
        let pixelHeight = CGFloat(cgImage.height)
        guard pixelWidth > 0, pixelHeight > 0 else { return base }
        let unit = unitRect.standardized
        let clampedUnit = CGRect(
            x: min(max(unit.minX, 0), 1),
            y: min(max(unit.minY, 0), 1),
            width: min(max(unit.width, 0), 1),
            height: min(max(unit.height, 0), 1)
        )
        let pixelRect = CGRect(
            x: (clampedUnit.minX * pixelWidth).rounded(.down),
            y: (clampedUnit.minY * pixelHeight).rounded(.down),
            width: max((clampedUnit.width * pixelWidth).rounded(.toNearestOrAwayFromZero), 1),
            height: max((clampedUnit.height * pixelHeight).rounded(.toNearestOrAwayFromZero), 1)
        ).intersection(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        guard !pixelRect.isNull, pixelRect.width >= 1, pixelRect.height >= 1,
              let croppedImage = cgImage.cropping(to: pixelRect) else {
            return base
        }
        return UIImage(cgImage: croppedImage, scale: 1, orientation: .up)
    }

    /// Renders the rotated + cropped result with a lazy Core Image chain and only one
    /// final bitmap allocation at the target size. This avoids several full-resolution
    /// RGBA copies when saving 48MP photos.
    static func render(image: UIImage, quarterTurns: Int, unitCropRect: CGRect) -> UIImage {
        if let rendered = renderMemorySafe(image: image, quarterTurns: quarterTurns, unitCropRect: unitCropRect) {
            return rendered
        }
        let rotatedImage = rotated(image, quarterTurns: quarterTurns)
        return cropped(rotatedImage, unitRect: unitCropRect)
    }

    static func renderMemorySafe(image: UIImage, quarterTurns: Int, unitCropRect: CGRect) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        let source = CIImage(cgImage: cgImage)
        let upright = source.oriented(forExifOrientation: exifOrientation(for: image.imageOrientation))
        let steps = ((quarterTurns % 4) + 4) % 4
        let rotateExif: Int32
        switch steps {
        case 1: rotateExif = 6
        case 2: rotateExif = 3
        case 3: rotateExif = 8
        default: rotateExif = 1
        }
        var working = upright.oriented(forExifOrientation: rotateExif)
        let origin = working.extent.origin
        if origin != .zero {
            working = working.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        }
        let extent = working.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let unit = unitCropRect.standardized
        let minX = min(max(unit.minX, 0), 1)
        let minY = min(max(unit.minY, 0), 1)
        let maxX = min(max(unit.maxX, 0), 1)
        let maxY = min(max(unit.maxY, 0), 1)
        guard maxX > minX, maxY > minY else { return nil }
        // CIImage uses a bottom-left origin; the unit crop rectangle uses top-left.
        let pixelWidth = extent.width
        let pixelHeight = extent.height
        let cropRect = CGRect(
            x: extent.minX + (minX * pixelWidth).rounded(.down),
            y: extent.minY + ((1 - maxY) * pixelHeight).rounded(.down),
            width: max(((maxX - minX) * pixelWidth).rounded(.toNearestOrAwayFromZero), 1),
            height: max(((maxY - minY) * pixelHeight).rounded(.toNearestOrAwayFromZero), 1)
        ).intersection(extent)
        guard !cropRect.isNull, cropRect.width >= 1, cropRect.height >= 1 else { return nil }
        let cropped = working.cropped(to: cropRect)
        guard let output = Self.sharedCIContext.createCGImage(cropped, from: cropRect) else { return nil }
        return UIImage(cgImage: output, scale: 1, orientation: .up)
    }

    private static func exifOrientation(for orientation: UIImage.Orientation) -> Int32 {
        switch orientation {
        case .up: return 1
        case .upMirrored: return 2
        case .down: return 3
        case .downMirrored: return 4
        case .leftMirrored: return 5
        case .right: return 6
        case .rightMirrored: return 7
        case .left: return 8
        @unknown default: return 1
        }
    }

    static func aspectFit(size: CGSize, in bounds: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else {
            return .zero
        }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(
            x: (bounds.width - fitted.width) / 2,
            y: (bounds.height - fitted.height) / 2,
            width: fitted.width,
            height: fitted.height
        )
    }

    /// Maps a unit crop rectangle (origin top-left) through the same clockwise 90-degree
    /// rotation applied to the image so the crop stays on the same part of the picture.
    static func rotateUnitRect(_ rect: CGRect, clockwiseQuarterTurns turns: Int) -> CGRect {
        var r = rect.standardized
        let steps = ((turns % 4) + 4) % 4
        for _ in 0..<steps {
            let minX = 1.0 - r.maxY
            let minY = r.minX
            r = CGRect(x: minX, y: minY, width: r.height, height: r.width)
        }
        return r
    }

    static func heicData(from image: UIImage, quality: Double = 0.92) -> Data? {
        let base = normalized(image)
        guard let cgImage = base.cgImage else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.heic.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    static func tiffData(from image: UIImage) -> Data? {
        let base = normalized(image)
        guard let cgImage = base.cgImage else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.tiff.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

// MARK: - Crop overlay

private struct CropOverlay: View {
    @Binding var cropRect: CGRect

    @State private var activeHandle: CropHandle?
    @State private var dragStartRect: CGRect?

    private enum CropHandle: String, CaseIterable, Hashable {
        case topLeft
        case topRight
        case bottomLeft
        case bottomRight
    }

    private let minimumSize: CGFloat = 0.12

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let cropFrame = CGRect(
                x: cropRect.minX * size.width,
                y: cropRect.minY * size.height,
                width: cropRect.width * size.width,
                height: cropRect.height * size.height
            )
            ZStack(alignment: .topLeading) {
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size))
                    path.addRect(cropFrame)
                }
                .fill(Color.black.opacity(0.58), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)

                Rectangle()
                    .stroke(Color.white.opacity(0.95), lineWidth: 1.2)
                    .frame(width: cropFrame.width, height: cropFrame.height)
                    .position(x: cropFrame.midX, y: cropFrame.midY)
                    .allowsHitTesting(false)

                ForEach(CropHandle.allCases, id: \.self) { handle in
                    handleView(handle, canvasSize: size, cropFrame: cropFrame)
                }
            }
            .frame(width: size.width, height: size.height)
        }
    }

    private func handleView(_ handle: CropHandle, canvasSize: CGSize, cropFrame: CGRect) -> some View {
        let point = handlePoint(handle, in: cropFrame)
        return ZStack {
            Circle()
                .fill(Color.white)
                .frame(width: 14, height: 14)
                .overlay(Circle().strokeBorder(Color.black.opacity(0.35), lineWidth: 1))
                .shadow(color: Color.black.opacity(0.4), radius: 2, y: 1)
            Image(systemName: handleSymbol(handle))
                .font(.system(size: 7, weight: .bold))
                .foregroundColor(.black.opacity(0.6))
        }
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .position(x: point.x, y: point.y)
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    if activeHandle != handle {
                        activeHandle = handle
                        dragStartRect = cropRect
                    }
                    guard let start = dragStartRect else { return }
                    updateCrop(handle: handle, start: start, translation: value.translation, canvasSize: canvasSize)
                }
                .onEnded { _ in
                    activeHandle = nil
                    dragStartRect = nil
                }
        )
    }

    private func handlePoint(_ handle: CropHandle, in frame: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: frame.minX, y: frame.minY)
        case .topRight: return CGPoint(x: frame.maxX, y: frame.minY)
        case .bottomLeft: return CGPoint(x: frame.minX, y: frame.maxY)
        case .bottomRight: return CGPoint(x: frame.maxX, y: frame.maxY)
        }
    }

    private func handleSymbol(_ handle: CropHandle) -> String {
        switch handle {
        case .topLeft: return "arrow.up.left"
        case .topRight: return "arrow.up.right"
        case .bottomLeft: return "arrow.down.left"
        case .bottomRight: return "arrow.down.right"
        }
    }

    private func updateCrop(handle: CropHandle, start: CGRect, translation: CGSize, canvasSize: CGSize) {
        guard canvasSize.width > 0, canvasSize.height > 0 else { return }
        let dx = translation.width / canvasSize.width
        let dy = translation.height / canvasSize.height
        var minX = start.minX
        var maxX = start.maxX
        var minY = start.minY
        var maxY = start.maxY

        switch handle {
        case .topLeft:
            minX = min(max(start.minX + dx, 0), start.maxX - minimumSize)
            minY = min(max(start.minY + dy, 0), start.maxY - minimumSize)
        case .topRight:
            maxX = max(min(start.maxX + dx, 1), start.minX + minimumSize)
            minY = min(max(start.minY + dy, 0), start.maxY - minimumSize)
        case .bottomLeft:
            minX = min(max(start.minX + dx, 0), start.maxX - minimumSize)
            maxY = max(min(start.maxY + dy, 1), start.minY + minimumSize)
        case .bottomRight:
            maxX = max(min(start.maxX + dx, 1), start.minX + minimumSize)
            maxY = max(min(start.maxY + dy, 1), start.minY + minimumSize)
        }

        let width = max(maxX - minX, minimumSize)
        let height = max(maxY - minY, minimumSize)
        cropRect = CGRect(
            x: min(max(minX, 0), 1 - width),
            y: min(max(minY, 0), 1 - height),
            width: width,
            height: height
        )
    }
}
