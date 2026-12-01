import AppKit
import ImageIO
import Observation
import WatchWallClient
import WatchWallVideo

@MainActor
@Observable
public final class ThumbnailCache {
    private static let capacity = 120
    private static let maxImageBytes = 4 * 1024 * 1024
    private static let maxConcurrentFetches = 6
    private var images: [String: NSImage] = [:]
    @ObservationIgnored private var recency: [String] = []
    @ObservationIgnored private var fetches: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeFetchCount = 0
    @ObservationIgnored private var fetchWaiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func image(for key: String) -> NSImage? {
        guard let image = images[key] else { return nil }
        touch(key)
        return image
    }

    public func loadRelativeImage(path: String, client: HubRESTClient) async {
        guard image(for: path) == nil else { return }
        if let existing = fetches[path] {
            await existing.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.acquireFetchSlot()
            defer { self.releaseFetchSlot() }
            guard !Task.isCancelled else { return }
            let data = try? await client.fetchRelativeImage(path: path)
            guard !Task.isCancelled else { return }
            self.fetches[path] = nil
            if let data, self.images[path] == nil { self.store(imageData: data, for: path) }
        }
        fetches[path] = task
        await task.value
    }

    public func loadMockThumbnail(key: String, cameraName: String, subtitle: String) {
        guard image(for: key) == nil else { return }
        store(imageData: MockCatalog.makeSyntheticSnapshotJPEG(
            cameraName: cameraName, subtitle: subtitle, width: 320, height: 180
        ), for: key)
    }

    public func store(imageData: Data, for key: String) {
        guard imageData.count <= Self.maxImageBytes,
              let source = CGImageSourceCreateWithData(
                  imageData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 320,
              ] as CFDictionary) else { return }
        let representation = NSBitmapImageRep(cgImage: thumbnail)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        images[key] = image
        touch(key)
        if recency.count > Self.capacity {
            images.removeValue(forKey: recency.removeFirst())
        }
    }

    private func acquireFetchSlot() async {
        if activeFetchCount < Self.maxConcurrentFetches {
            activeFetchCount += 1
        } else {
            await withCheckedContinuation { fetchWaiters.append($0) }
        }
    }

    private func releaseFetchSlot() {
        if fetchWaiters.isEmpty {
            activeFetchCount -= 1
        } else {
            fetchWaiters.removeFirst().resume()
        }
    }

    public func clear() {
        for task in fetches.values { task.cancel() }
        fetches.removeAll()
        recency.removeAll()
        images.removeAll()
    }

    private func touch(_ key: String) {
        if let index = recency.firstIndex(of: key) { recency.remove(at: index) }
        recency.append(key)
    }
}
