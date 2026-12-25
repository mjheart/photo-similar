import CoreGraphics
import Foundation
import os

/// Loads photos off the main thread, a few at a time, and caches them.
final class ImageLoader: @unchecked Sendable {
    private let library: Library
    private let queue = OperationQueue()
    private let cache = NSCache<NSString, CGImage>()

    init(library: Library) {
        self.library = library
        queue.maxConcurrentOperationCount = 8
        queue.qualityOfService = .userInitiated
        cache.totalCostLimit = 256 << 20
    }

    /// Nil if the photo cannot be read, or the task is cancelled before its turn.
    func image(_ id: String, maxSide: Int) async -> CGImage? {
        // NSString is immutable, so it may cross to the queue.
        nonisolated(unsafe) let key = "\(maxSide) \(id)" as NSString
        if let image = cache.object(forKey: key) { return image }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.addOperation { [self] in
                    let image = cancelled.withLock { $0 } ? nil : library.image(id, maxSide: maxSide)
                    if let image { cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height) }
                    continuation.resume(returning: image)
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    /// Forgets everything, as photos may have been edited.
    func clear() {
        cache.removeAllObjects()
    }
}
