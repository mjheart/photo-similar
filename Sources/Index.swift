import Accelerate
import CoreImage
import Vision

/// Element count of a revision 2 Vision feature print.
let featureDimensions = 768

struct Photo: Identifiable, Equatable {
    let id: String
    let taken: Date?
    let modified: Date?
    var favorite = false
}

/// What the version of a photo shown in Photos is like on disk.
struct PhotoFile {
    let width: Int
    let height: Int
    /// Such as HEIC or PNG.
    let format: String?
    /// Nil if Photos does not say.
    let bytes: Int64?
}

struct Deletion {
    /// Set if something went wrong after the photos were deleted.
    var warning: String?
    var keeperIsFavorite = false
}

enum DeleteError: Error {
    case cancelled
    case refused(String)
}

protocol Library: AnyObject {
    /// The library as it is now, newest first. Listed photos can be loaded with `image`.
    func scan() -> [Photo]
    /// Upright image whose longer side is about `maxSide` pixels.
    func image(_ id: String, maxSide: Int) -> CGImage?
    /// The file of a listed photo, described without reading or downloading it.
    func file(_ id: String) -> PhotoFile?
    /// Moves photos to Recently Deleted, all or none. `keeper` first inherits their albums and
    /// favorite status.
    func delete(_ ids: [String], keeping keeper: String?) throws -> Deletion
}

struct FeaturePrinter {
    private let request = VNGenerateImageFeaturePrintRequest()
    let usesNeuralEngine: Bool

    init() throws {
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        let devices = try request.supportedComputeStageDevices[.main] ?? []
        let engine = devices.first { if case .neuralEngine = $0 { return true } else { return false } }
        if let engine { request.setComputeDevice(engine, for: .main) }
        usesNeuralEngine = engine != nil
    }

    func observation(for image: CGImage) throws -> VNFeaturePrintObservation {
        try VNImageRequestHandler(cgImage: image).perform([request])
        guard let result = request.results?.first,
              result.elementType == .float, result.elementCount == featureDimensions
        else { throw CocoaError(.featureUnsupported) }
        return result
    }

    func vector(for image: CGImage) throws -> [Float] {
        try observation(for: image).data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}

private func distance(_ a: [Float], _ b: [Float]) -> Float {
    var squared: Float = 0
    vDSP_distancesq(a, 1, b, 1, &squared, vDSP_Length(featureDimensions))
    return squared.squareRoot()
}

/// Splits photos into groups whose members are all within `threshold` of each other, closest
/// pairs joining first. Returns the groups of two or more, each in ascending order.
private func cliques(_ vectors: [[Float]], threshold: Float) -> [[Int]] {
    var pairs: [(a: Int, b: Int, distance: Float)] = []
    var near = [Set<Int>](repeating: [], count: vectors.count)
    for a in vectors.indices {
        for b in (a + 1)..<vectors.count {
            let apart = distance(vectors[a], vectors[b])
            guard apart <= threshold else { continue }
            pairs.append((a, b, apart))
            near[a].insert(b)
            near[b].insert(a)
        }
    }
    pairs.sort { $0.distance < $1.distance }

    var group = Array(vectors.indices)
    var members = vectors.indices.map { [$0] }
    for pair in pairs {
        let into = group[pair.a], from = group[pair.b]
        guard into != from, members[into].allSatisfy({ a in members[from].allSatisfy(near[a].contains) })
        else { continue }
        for index in members[from] { group[index] = into }
        members[into] += members[from]
        members[from] = []
    }
    return members.filter { $0.count > 1 }.map { $0.sorted() }.sorted { $0[0] < $1[0] }
}

/// Append-only cache of feature vectors. A later record for an id replaces an earlier one.
/// Record layout: UInt16 id length, id, Float64 modification time, 768 Float32.
final class FeatureStore {
    private var entries: [String: (modified: Double, vector: [Float])] = [:]
    private let lock = NSLock()
    private let file: FileHandle

    init(url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }

        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let vectorBytes = featureDimensions * MemoryLayout<Float>.size
        var valid = 0
        var loaded: [String: (modified: Double, vector: [Float])] = [:]
        data.withUnsafeBytes { raw in
            while valid + 2 <= raw.count {
                let idLength = Int(raw.loadUnaligned(fromByteOffset: valid, as: UInt16.self))
                let idStart = valid + 2
                let end = idStart + idLength + 8 + vectorBytes
                if end > raw.count { break }
                let id = String(decoding: raw[idStart..<idStart + idLength], as: UTF8.self)
                let modified = raw.loadUnaligned(fromByteOffset: idStart + idLength, as: Double.self)
                let vector = [Float](unsafeUninitializedCapacity: featureDimensions) { buffer, count in
                    UnsafeMutableRawBufferPointer(buffer)
                        .copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[end - vectorBytes..<end]))
                    count = featureDimensions
                }
                loaded[id] = (modified, vector)
                valid = end
            }
        }
        entries = loaded

        // Drop a record left half-written by a crash, so appends stay aligned.
        file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(valid))
        try file.seekToEnd()
    }

    private static func stamp(_ date: Date?) -> Double { date?.timeIntervalSince1970 ?? 0 }

    func isCurrent(_ photo: Photo) -> Bool {
        lock.withLock { entries[photo.id]?.modified == Self.stamp(photo.modified) }
    }

    func add(_ photo: Photo, vector: [Float]) throws {
        let modified = Self.stamp(photo.modified)
        var record = Data()
        withUnsafeBytes(of: UInt16(photo.id.utf8.count)) { record.append(contentsOf: $0) }
        record.append(contentsOf: photo.id.utf8)
        withUnsafeBytes(of: modified) { record.append(contentsOf: $0) }
        vector.withUnsafeBytes { record.append(contentsOf: $0) }
        try lock.withLock {
            try file.write(contentsOf: record)
            entries[photo.id] = (modified, vector)
        }
    }

    /// Euclidean distance from `seed` to every other indexed photo, as positions into `photos`,
    /// closest first. Nil when the seed has not been indexed.
    func neighbours(of seed: Photo, in photos: [Photo], within window: TimeInterval?) -> [(index: Int, distance: Float)]? {
        lock.withLock {
            guard let origin = entries[seed.id]?.vector else { return nil }
            var found: [(index: Int, distance: Float)] = []
            for (index, photo) in photos.enumerated() where photo.id != seed.id {
                if let window {
                    guard let a = seed.taken, let b = photo.taken, abs(a.timeIntervalSince(b)) <= window else { continue }
                }
                guard let vector = entries[photo.id]?.vector else { continue }
                found.append((index, distance(origin, vector)))
            }
            found.sort { $0.distance < $1.distance }
            return found
        }
    }

    /// Groups of alike photos taken on the same local day, as positions into `photos`, one
    /// element per day that has any. `photos` must be newest first; undated and unindexed
    /// photos are left out.
    func groups(in photos: [Photo], threshold: Float) -> [[[Int]]] {
        let calendar = Calendar.current
        var days: [[(index: Int, vector: [Float])]] = []
        lock.withLock {
            var current: DateInterval?
            for (index, photo) in photos.enumerated() {
                guard let taken = photo.taken, let vector = entries[photo.id]?.vector else { continue }
                if current.map({ taken >= $0.start && taken < $0.end }) != true {
                    current = calendar.dateInterval(of: .day, for: taken)
                    days.append([])
                }
                days[days.count - 1].append((index, vector))
            }
        }
        // Compared outside the lock, so that indexing and other searches carry on.
        var found = [[[Int]]](repeating: [], count: days.count)
        found.withUnsafeMutableBufferPointer { results in
            DispatchQueue.concurrentPerform(iterations: days.count) { day in
                results[day] = cliques(days[day].map(\.vector), threshold: threshold)
                    .map { $0.map { days[day][$0].index } }
            }
        }
        return found.filter { !$0.isEmpty }
    }
}

final class Indexer {
    struct Status {
        var total = 0
        var indexed = 0
        var failed = 0
        var finished = false
    }

    private let library: Library
    private let store: FeatureStore
    private let lock = NSLock()
    private var state = Status()

    var status: Status { lock.withLock { state } }

    init(library: Library, store: FeatureStore) {
        self.library = library
        self.store = store
    }

    /// Indexes new and modified photos on background threads and returns immediately.
    /// Call again only after the previous run has finished.
    func start(_ photos: [Photo], workers: Int = 4) {
        let pending = photos.filter { !store.isCurrent($0) }
        lock.withLock { state = Status(total: photos.count, indexed: photos.count - pending.count) }
        print("Indexing \(pending.count) of \(photos.count) photos")

        var next = 0
        let group = DispatchGroup()
        for _ in 0..<workers {
            group.enter()
            Thread.detachNewThread { [self] in
                defer { group.leave() }
                do {
                    let printer = try FeaturePrinter()
                    while true {
                        let photo: Photo? = lock.withLock {
                            guard next < pending.count else { return nil }
                            defer { next += 1 }
                            return pending[next]
                        }
                        guard let photo else { break }
                        autoreleasepool { index(photo, with: printer) }
                    }
                } catch {
                    print("Vision is unavailable: \(error)")
                }
            }
        }
        group.notify(queue: .global()) { [self] in
            lock.withLock { state.finished = true }
            let done = status
            print("Indexing finished: \(done.indexed) indexed, \(done.failed) failed")
        }
    }

    private func index(_ photo: Photo, with printer: FeaturePrinter) {
        do {
            guard let image = library.image(photo.id, maxSide: 512) else { throw CocoaError(.fileReadUnknown) }
            try store.add(photo, vector: printer.vector(for: image))
            lock.withLock { state.indexed += 1 }
        } catch {
            let failures = lock.withLock { state.failed += 1; return state.failed }
            if failures <= 20 { print("Could not index \(photo.id): \(error.localizedDescription)") }
        }
    }
}
