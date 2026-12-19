import CoreGraphics
import Foundation

/// One serial worker bounds in-flight bitmap allocations while sharing completed fields across views.
actor IslandGradientCache {
    static let shared = IslandGradientCache()

    private struct Entry {
        let request: IslandGradient.Request
        let image: CGImage
        let cost: Int
    }

    // Four 1120 × 838 BGRA-sized fields fit with room for a few small peeks.
    private let byteLimit: Int
    private let entryLimit: Int
    private let render: @Sendable (IslandGradient.Request) -> CGImage?
    private var entries: [Entry] = []
    private(set) var retainedBytes = 0

    init(byteLimit: Int = 16 * 1024 * 1024, entryLimit: Int = 8,
         render: @escaping @Sendable (IslandGradient.Request) -> CGImage? = { IslandGradient.render($0) }) {
        self.byteLimit = max(0, byteLimit)
        self.entryLimit = max(0, entryLimit)
        self.render = render
    }

    /// Call from the task for this request. A superseded view task cancels queued work or the
    /// active render between rows, and must check cancellation again before presenting the result.
    func image(for request: IslandGradient.Request) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let index = entries.firstIndex(where: { $0.request == request }) {
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.image
        }
        guard let image = render(request), !Task.isCancelled else { return nil }
        let cost = image.bytesPerRow * image.height
        guard entryLimit > 0, cost <= byteLimit else { return image }
        while entries.count >= entryLimit || retainedBytes > byteLimit - cost {
            retainedBytes -= entries.removeFirst().cost
        }
        entries.append(Entry(request: request, image: image, cost: cost))
        retainedBytes += cost
        return image
    }
}
