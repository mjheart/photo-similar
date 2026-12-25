import Foundation
import Observation
import Photos

enum Tab: Hashable {
    case library, duplicates
}

struct Match: Identifiable {
    var photo: Photo
    let distance: Float
    var id: String { photo.id }
}

/// A search for photos similar to `seed`.
struct Search {
    var seed: Photo
    var matches: [Match] = []
    /// False until `matches` answers the search; nothing may be deleted before.
    var searched = false
    var failure: String?
    /// Photo id -> in the group, as set by its checkbox.
    var overrides: [String: Bool] = [:]

    static let limit = 120

    /// The group is what the delete buttons act on: the reference photo and the matches within
    /// the threshold, unless a checkbox says otherwise.
    func contains(_ id: String, distance: Float?, threshold: Float) -> Bool {
        overrides[id] ?? (distance.map { $0 <= threshold } ?? true)
    }

    func group(threshold: Float) -> [Photo] {
        (contains(seed.id, distance: nil, threshold: threshold) ? [seed] : [])
            + matches.filter { contains($0.id, distance: $0.distance, threshold: threshold) }.map(\.photo)
    }
}

struct PhotoGroup: Identifiable {
    var photos: [Photo]
    var id: String { photos[0].id }
}

struct Day: Identifiable {
    var groups: [PhotoGroup]
    let date: Date
    var id: Date { date }
}

/// Two photos side by side. `left` is the reference; `right` can be changed while shown.
struct Comparison: Identifiable {
    let id = UUID()
    let left: Photo
    var right: Photo
}

/// A photo of a group or of a search's results, whether or not it is currently in the group.
struct Member: Identifiable {
    let photo: Photo
    var distance: Float?
    let inside: Bool
    var id: String { photo.id }
}

@MainActor @Observable
final class AppModel {
    enum Phase {
        case starting, ready, denied
        case failed(String)
    }

    private(set) var phase = Phase.starting
    private(set) var photos: [Photo] = []
    private(set) var indexing = Indexer.Status()
    private(set) var images: ImageLoader?
    private(set) var notice = ""
    private(set) var deleting = false
    private(set) var rescanning = false

    var tab = Tab.library { didSet { search = nil; loadDuplicates() } }
    /// Lists start at the newest photo taken on or before this day; nil lists everything.
    var from: Date? { didSet { loadDuplicates() } }
    var threshold: Float = 0.5 { didSet { search?.overrides = [:] } }
    /// Limits a search to photos taken this close to the reference.
    var minutes: Int? { didSet { if let seed = search?.seed { find(seed) } } }
    var search: Search?
    var comparison: Comparison?

    /// Nil until loaded or when out of date.
    private(set) var days: [Day]?
    /// Photo ids unchecked on the Duplicates tab.
    var skipped: Set<String> = []
    /// The groups were computed before indexing had finished.
    private(set) var partial = false

    @ObservationIgnored private var library: Library?
    @ObservationIgnored private var store: FeatureStore?
    @ObservationIgnored private var indexer: Indexer?
    @ObservationIgnored private var positions: [String: Int] = [:]
    /// The settings `days` answers, or is being computed for.
    @ObservationIgnored private var daysQuery: (threshold: Float, from: Date?)?
    @ObservationIgnored private var daysRequest = 0
    @ObservationIgnored private var searchRequest = 0
    @ObservationIgnored private var activity: NSObjectProtocol?

    /// The photos the Library tab lists.
    var listed: ArraySlice<Photo> { listed(photos) }

    private func listed(_ photos: [Photo]) -> ArraySlice<Photo> {
        guard let from, let end = Calendar.current.dateInterval(of: .day, for: from)?.end else { return photos[...] }
        return photos[(photos.firstIndex { ($0.taken ?? .distantPast) < end } ?? photos.count)...]
    }

    // MARK: Startup and indexing

    func start() async {
        guard library == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Indexing photos")
        print("Waiting for Photos access")
        let access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard access == .authorized || access == .limited else {
            print("Photos access denied")
            phase = .denied
            return
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        await open(PhotoKitLibrary(), cache: support.appendingPathComponent("PhotoSimilar/features-r2.bin"))
    }

    func open(_ library: Library, cache: URL) async {
        do {
            let (store, found) = try await Task.detached {
                (try FeatureStore(url: cache), library.scan())
            }.value
            let indexer = Indexer(library: library, store: store)
            self.library = library
            self.store = store
            self.indexer = indexer
            images = ImageLoader(library: library)
            show(found)
            phase = .ready
            print("Neural Engine: \(try FeaturePrinter().usesNeuralEngine)")
            index(found)
        } catch {
            print("Startup failed: \(error)")
            phase = .failed(error.localizedDescription)
        }
    }

    private func show(_ found: [Photo]) {
        photos = found
        positions = Dictionary(uniqueKeysWithValues: found.enumerated().map { ($1.id, $0) })
    }

    private func index(_ photos: [Photo]) {
        guard let indexer else { return }
        indexer.start(photos)
        indexing = indexer.status
        Task {
            while !indexing.finished {
                try? await Task.sleep(for: .seconds(1))
                indexing = indexer.status
            }
            // Fetch partial groups again to include the newest photos.
            if partial { reloadDuplicates() }
        }
    }

    func file(_ photo: Photo) async -> PhotoFile? {
        guard let library else { return nil }
        let id = photo.id
        return await Task.detached { library.file(id) }.value
    }

    // MARK: Duplicates

    private func reloadDuplicates() {
        daysQuery = nil
        days = nil
        loadDuplicates()
    }

    /// Computes the groups, unless those shown already answer the current settings.
    func loadDuplicates() {
        guard tab == .duplicates, let store else { return }
        if let daysQuery, daysQuery == (threshold, from) { return }
        let query = (threshold: threshold, from: from)
        daysQuery = query
        daysRequest += 1
        let request = daysRequest
        days = nil
        partial = !indexing.finished
        let photos = Array(listed)
        Task {
            let found = await Task.detached {
                store.groups(in: photos, threshold: query.threshold).map { groups in
                    Day(groups: groups.map { PhotoGroup(photos: $0.map { photos[$0] }) },
                        date: Calendar.current.startOfDay(for: photos[groups[0][0]].taken!))
                }
            }.value
            if request == daysRequest { days = found }
        }
    }

    // MARK: Search

    func find(_ photo: Photo) {
        guard let store else { return }
        searchRequest += 1
        let request = searchRequest
        // The list may hold a newer copy, with the favorite flag a deletion passed on.
        let seed = positions[photo.id].map { self.photos[$0] } ?? photo
        search = Search(seed: seed)
        let photos = self.photos
        let window = minutes.map { TimeInterval($0 * 60) }
        Task {
            let found = await Task.detached {
                store.neighbours(of: seed, in: photos, within: window)?.prefix(Search.limit)
                    .map { Match(photo: photos[$0.index], distance: $0.distance) }
            }.value
            guard request == searchRequest, search != nil else { return }
            if let found {
                search?.matches = found
                search?.searched = true
            } else {
                search?.failure = "This photo is not indexed yet. Try again as indexing progresses."
            }
        }
    }

    // MARK: Membership

    /// The photos shown alongside `photo`: the search results, or else its duplicate group.
    func members(around photo: Photo) -> [Member] {
        if let search {
            let all = [(search.seed, Float?.none)] + search.matches.map { ($0.photo, $0.distance) }
            return all.map {
                Member(photo: $0, distance: $1, inside: search.contains($0.id, distance: $1, threshold: threshold))
            }
        }
        let group = days?.lazy.flatMap(\.groups).first { $0.photos.contains { $0.id == photo.id } }
        return (group?.photos ?? []).map { Member(photo: $0, inside: !skipped.contains($0.id)) }
    }

    /// Moves the right photo of the comparison `offset` places along the gallery, stopping at
    /// the ends. The reference is already on the left, so it is skipped.
    func stepComparison(_ offset: Int) {
        guard let comparison else { return }
        let others = members(around: comparison.left).filter { $0.id != comparison.left.id }
        guard let index = others.firstIndex(where: { $0.id == comparison.right.id }),
              others.indices.contains(index + offset) else { return }
        self.comparison?.right = others[index + offset].photo
    }

    func setMember(_ id: String, _ inside: Bool) {
        if search != nil {
            search?.overrides[id] = inside
        } else if inside {
            skipped.remove(id)
        } else {
            skipped.insert(id)
        }
    }

    // MARK: Changes

    /// Deletes `doomed`, all or none. `keeper` inherits their albums and favorite status.
    /// False if nothing was deleted; `notice` says why.
    @discardableResult
    func delete(_ doomed: [Photo], keeping keeper: Photo? = nil) async -> Bool {
        guard let library, !deleting, !rescanning, !doomed.isEmpty else { return false }
        // Every way out below leaves its outcome in `notice`.
        defer { log(doomed, keeper: keeper) }
        let ids = doomed.map(\.id)
        let gone = Set(ids)
        guard gone.count == ids.count, ids.allSatisfy({ positions[$0] != nil }),
              keeper.map({ positions[$0.id] != nil && !gone.contains($0.id) }) ?? true
        else {
            notice = "The list is out of date. Rescan the library. Nothing was changed."
            return false
        }
        deleting = true
        defer { deleting = false }
        notice = "Confirm in the macOS dialog…"
        do {
            let keep = keeper?.id
            let result = try await Task.detached { try library.delete(ids, keeping: keep) }.value
            apply(result, gone: gone, keeper: keeper)
            return true
        } catch DeleteError.cancelled {
            notice = "Cancelled. Nothing was changed."
        } catch DeleteError.refused(let reason) {
            notice = "\(reason) Nothing was changed."
        } catch {
            notice = "Photos could not delete: \(error.localizedDescription)"
        }
        return false
    }

    private func log(_ doomed: [Photo], keeper: Photo?) {
        func describe(_ photo: Photo) -> String {
            "\(photo.id) (taken \(photo.taken?.formatted(date: .numeric, time: .standard) ?? "no date"))"
        }
        let kept = keeper.map { ", keeping \(describe($0))" } ?? ""
        print("\(Date().formatted(date: .numeric, time: .standard)) Delete \(doomed.count): "
            + doomed.map(describe).joined(separator: ", ") + "\(kept). Result: \(notice)")
    }

    /// Takes deleted photos out of every list.
    private func apply(_ result: Deletion, gone: Set<String>, keeper: Photo?) {
        var remaining = photos
        if let keeper, let position = positions[keeper.id] {
            remaining[position].favorite = result.keeperIsFavorite
        }
        remaining.removeAll { gone.contains($0.id) }
        show(remaining)
        notice = result.warning ?? "Deleted \(gone.count). Recoverable from Recently Deleted in Photos for 30 days."

        if var days {
            // A group left with one photo is no longer a group.
            for day in days.indices {
                days[day].groups = days[day].groups.compactMap { group in
                    var left = group.photos.filter { !gone.contains($0.id) }
                    if let kept = left.firstIndex(where: { $0.id == keeper?.id }) {
                        left[kept].favorite = result.keeperIsFavorite
                    } else if left.count == group.photos.count {
                        return group
                    }
                    return left.count > 1 ? PhotoGroup(photos: left) : nil
                }
            }
            self.days = days.filter { !$0.groups.isEmpty }
        } else {
            // An answer still on its way may list deleted photos.
            reloadDuplicates()
        }

        if let seed = search?.seed {
            if !gone.contains(seed.id) {
                find(seed)
            } else if let keeper {
                find(keeper)
            } else {
                search = nil
            }
        }
    }

    var canRescan: Bool { indexing.finished && !rescanning && !deleting }

    /// Picks up photos added, changed or removed since the last scan.
    func rescan() async {
        guard let library, canRescan else { return }
        rescanning = true
        defer { rescanning = false }
        notice = "Rescanning…"
        let found = await Task.detached { library.scan() }.value
        let added = found.count { positions[$0.id] == nil }
        let removed = positions.count - (found.count - added)
        images?.clear()
        search = nil
        show(found)
        index(found)
        reloadDuplicates()
        notice = added + removed > 0
            ? "Rescanned: \(added) added, \(removed) removed."
            : "Rescanned: no photos added or removed."
    }
}
