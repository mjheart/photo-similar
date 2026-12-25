import AppKit
import Photos

/// The System Photo Library.
final class PhotoKitLibrary: Library {
    private let lock = NSLock()
    private var assets: [String: PHAsset] = [:]

    func scan() -> [Photo] {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeAssetSourceTypes = .typeUserLibrary
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var photos: [Photo] = []
        var assets: [String: PHAsset] = [:]
        PHAsset.fetchAssets(with: .image, options: options).enumerateObjects { asset, _, _ in
            photos.append(Photo(id: asset.localIdentifier, taken: asset.creationDate, modified: asset.modificationDate,
                                favorite: asset.isFavorite))
            assets[asset.localIdentifier] = asset
        }
        lock.withLock { self.assets = assets }
        return photos
    }

    func image(_ id: String, maxSide: Int) -> CGImage? {
        guard let asset = lock.withLock({ assets[id] }) else { return nil }
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        var result: CGImage?
        PHImageManager.default().requestImage(
            for: asset, targetSize: CGSize(width: maxSide, height: maxSide), contentMode: .aspectFit, options: options
        ) { image, _ in
            result = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return result
    }

    func delete(_ ids: [String], keeping keeper: String?) throws -> Deletion {
        let doomed = current(ids)
        guard doomed.count == ids.count else {
            throw DeleteError.refused("Some of these photos no longer exist. Restart the app to rescan.")
        }
        guard doomed.allSatisfy({ $0.canPerform(.delete) }) else {
            throw DeleteError.refused("macOS does not allow deleting some of these photos.")
        }

        var kept: PHAsset?
        var newAlbums: [PHAssetCollection] = []
        var makeFavorite = false
        if let keeper {
            guard let asset = current([keeper]).first else {
                throw DeleteError.refused("The photo to keep no longer exists. Restart the app to rescan.")
            }
            kept = asset
            var seen = Set(albums(containing: asset).map(\.localIdentifier))
            for album in doomed.flatMap(albums(containing:)) where album.canPerform(.addContent) {
                if seen.insert(album.localIdentifier).inserted { newAlbums.append(album) }
            }
            makeFavorite = !asset.isFavorite && asset.canPerform(.properties) && doomed.contains(where: \.isFavorite)
        }

        // Brings the macOS confirmation dialog in front of the browser.
        DispatchQueue.main.sync { NSApp.activate(ignoringOtherApps: true) }
        do {
            try PHPhotoLibrary.shared().performChangesAndWait {
                if let kept {
                    for album in newAlbums {
                        PHAssetCollectionChangeRequest(for: album)?.addAssets([kept] as NSArray)
                    }
                    if makeFavorite { PHAssetChangeRequest(for: kept).isFavorite = true }
                }
                PHAssetChangeRequest.deleteAssets(doomed as NSArray)
            }
        } catch let error as PHPhotosError where error.code == .userCancelled {
            throw DeleteError.cancelled
        }

        guard let keeper else { return Deletion() }
        guard let survivor = current([keeper]).first else {
            return Deletion(warning: "The photo you meant to keep was removed too. Restore it from Recently Deleted in Photos.")
        }
        return Deletion(keeperIsFavorite: survivor.isFavorite)
    }

    /// Fetches afresh, so that deletions and edits made since launch are seen.
    private func current(_ ids: [String]) -> [PHAsset] {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        let result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        return result.objects(at: IndexSet(integersIn: 0..<result.count))
    }

    /// The user's own albums only: adding to a shared album would publish the photo.
    private func albums(containing asset: PHAsset) -> [PHAssetCollection] {
        var found: [PHAssetCollection] = []
        PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
            .enumerateObjects { album, _, _ in
                if album.assetCollectionSubtype == .albumRegular { found.append(album) }
            }
        return found
    }
}

let port: UInt16 = 8765
setvbuf(stdout, nil, _IOLBF, 0)

let application = NSApplication.shared
application.setActivationPolicy(.accessory)

var server: Server?
let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Indexing and serving photos")

print("Waiting for Photos access")
PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
    guard status == .authorized || status == .limited else {
        print("Photos access denied. Enable it in System Settings > Privacy & Security > Photos.")
        exit(1)
    }
    do {
        let library = PhotoKitLibrary()
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let store = try FeatureStore(url: support.appendingPathComponent("PhotoSimilar/features-r2.bin"))
        let indexer = Indexer(library: library, store: store)
        guard let url = Bundle.main.url(forResource: "index", withExtension: "html") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let photos = library.scan()
        let routes = Routes(library: library, photos: photos, store: store, indexer: indexer,
                            page: try Data(contentsOf: url), port: port)
        server = try Server(port: port, routes: routes)
        server?.start()
        print("Serving http://127.0.0.1:\(port) (Neural Engine: \(try FeaturePrinter().usesNeuralEngine))")
        indexer.start(photos)
    } catch {
        print("Startup failed: \(error)")
        exit(1)
    }
}

application.run()
