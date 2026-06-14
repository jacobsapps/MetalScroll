import MetalKit
import Photos

/// All photo-library logic lives in this file: fetch the most recent
/// assets, decode square thumbnails one at a time, and pack them into a
/// single big texture — an atlas — that `grid_fragment` samples per cell.
final class PhotoAtlas {
    let itemCount: Int // grid items requested (the grid repeats the library if it's smaller)
    let slotCount: Int // unique thumbnails = min(itemCount, photos in the library)
    let thumb: Int     // thumbnail side, px — sized so the atlas fits a memory budget
    let texture: MTLTexture
    private(set) var loadedCount = 0 // slots 0..<loadedCount are ready to sample
    var onLoad: (() -> Void)?        // fired per thumbnail, on the main thread

    private let assets: PHFetchResult<PHAsset>
    private let slotsPerRow: Int

    /// Asks for photo-library access, fetches the newest `itemCount` assets,
    /// and starts streaming thumbnails. Nil if access is denied or the
    /// library is empty.
    static func request(itemCount: Int, device: MTLDevice) async -> PhotoAtlas? {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }

        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = itemCount
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        guard assets.count > 0 else { return nil }
        return PhotoAtlas(itemCount: itemCount, assets: assets, device: device)
    }

    private init(itemCount: Int, assets: PHFetchResult<PHAsset>, device: MTLDevice) {
        self.itemCount = itemCount
        self.assets = assets
        slotCount = assets.count
        thumb = Self.thumbSide(for: slotCount)
        slotsPerRow = Int(ceil(Double(slotCount).squareRoot()))
        let rows = (slotCount + slotsPerRow - 1) / slotsPerRow

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: slotsPerRow * thumb,
            height: rows * thumb,
            mipmapped: false
        )
        texture = device.makeTexture(descriptor: descriptor)!
        loadNext(0)
    }

    /// The thumbnail side that keeps the whole atlas around a quarter of a
    /// gigabyte regardless of count: 256 px for a handful of photos down to
    /// 64 px for 20,000 (which at 128 px would be a 1.3 GB texture).
    private static func thumbSide(for count: Int) -> Int {
        let side = (Double(256 << 20) / Double(4 * count)).squareRoot()
        return min(256, max(64, Int(side) / 32 * 32))
    }

    /// Must match `AtlasUniforms` in Shaders.metal.
    struct AtlasUniforms {
        var loadedCount: UInt32
        var slotCount: UInt32
        var slotsPerRow: UInt32
        var slotUV: Float // thumbnail side ÷ atlas width, in texture coordinates
    }

    var uniforms: AtlasUniforms {
        AtlasUniforms(loadedCount: UInt32(loadedCount),
                      slotCount: UInt32(slotCount),
                      slotsPerRow: UInt32(slotsPerRow),
                      slotUV: Float(thumb) / Float(texture.width))
    }

    // MARK: Loading

    /// Decode and upload happen here, never on the main thread: a single
    /// image decode costs more than a 120 Hz frame budget, and the user is
    /// scrolling the grid while thumbnails stream in. Utility QoS keeps a
    /// 20,000-photo load from competing with the UI for performance cores.
    private let loadQueue = DispatchQueue(label: "PhotoAtlas.load", qos: .utility)

    /// Loads thumbnails one at a time, in grid order, so photos fill the
    /// grid top to bottom as they arrive. Only the `loadedCount` bump —
    /// which triggers a repaint via `onLoad` — touches the main thread.
    private nonisolated func loadNext(_ slot: Int) {
        guard slot < slotCount else { return }
        let side = CGFloat(thumb)
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true // fetch iCloud-only originals
        options.isSynchronous = true // deliver on loadQueue, not the main thread

        loadQueue.async { [weak self] in
            guard let self else { return }
            PHImageManager.default().requestImage(
                for: assets.object(at: slot),
                targetSize: CGSize(width: side, height: side),
                contentMode: .aspectFill,
                options: options
            ) { image, _ in
                self.upload(image?.cgImage, to: slot)
            }
            DispatchQueue.main.async {
                self.loadedCount = slot + 1
                self.onLoad?()
            }
            loadNext(slot + 1)
        }
    }

    /// Draws the thumbnail into a square BGRA buffer and copies it into the
    /// atlas. A nil image (rare: an unfetchable asset) writes black.
    private nonisolated func upload(_ image: CGImage?, to slot: Int) {
        var bytes = [UInt8](repeating: 0, count: thumb * thumb * 4)
        if let image {
            let context = CGContext(
                data: &bytes, width: thumb, height: thumb,
                bitsPerComponent: 8, bytesPerRow: thumb * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
            )!
            // Aspect-fill into the square slot.
            let scale = max(CGFloat(thumb) / CGFloat(image.width),
                            CGFloat(thumb) / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale,
                              height: CGFloat(image.height) * scale)
            context.draw(image, in: CGRect(x: (CGFloat(thumb) - size.width) / 2,
                                           y: (CGFloat(thumb) - size.height) / 2,
                                           width: size.width, height: size.height))
        }
        texture.replace(
            region: MTLRegionMake2D((slot % slotsPerRow) * thumb,
                                    (slot / slotsPerRow) * thumb, thumb, thumb),
            mipmapLevel: 0, withBytes: bytes, bytesPerRow: thumb * 4
        )
    }
}
