import Photos
import UniformTypeIdentifiers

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

    func file(_ id: String) -> PhotoFile? {
        guard let asset = lock.withLock({ assets[id] }) else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        // An edited photo has both; the full-size one is what Photos shows.
        let shown = resources.first { $0.type == .fullSizePhoto } ?? resources.first { $0.type == .photo }
        return PhotoFile(
            width: asset.pixelWidth, height: asset.pixelHeight,
            format: shown.flatMap { UTType($0.uniformTypeIdentifier)?.preferredFilenameExtension?.uppercased() },
            // PhotoKit has no public property for this, and reading the data could mean a download.
            bytes: shown?.value(forKey: "fileSize") as? Int64)
    }

    func delete(_ ids: [String], keeping keeper: String?) throws -> Deletion {
        let doomed = current(ids)
        guard doomed.count == ids.count else {
            throw DeleteError.refused("Some of these photos no longer exist. Rescan the library.")
        }
        guard doomed.allSatisfy({ $0.canPerform(.delete) }) else {
            throw DeleteError.refused("macOS does not allow deleting some of these photos.")
        }
        // Seen to happen: deleting some frames of a burst also removed others, the keeper among them.
        guard !splitsBurst(doomed) else {
            throw DeleteError.refused("Deleting only part of a burst can remove the whole burst. "
                + "Choose which frames to keep in Photos instead.")
        }

        var kept: PHAsset?
        var newAlbums: [PHAssetCollection] = []
        var makeFavorite = false
        if let keeper {
            guard let asset = current([keeper]).first else {
                throw DeleteError.refused("The photo to keep no longer exists. Rescan the library.")
            }
            kept = asset
            var seen = Set(albums(containing: asset).map(\.localIdentifier))
            for album in doomed.flatMap(albums(containing:)) where album.canPerform(.addContent) {
                if seen.insert(album.localIdentifier).inserted { newAlbums.append(album) }
            }
            makeFavorite = !asset.isFavorite && asset.canPerform(.properties) && doomed.contains(where: \.isFavorite)
        }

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

    /// Whether `doomed` holds some frames of a burst but not all of them.
    private func splitsBurst(_ doomed: [PHAsset]) -> Bool {
        let going = Set(doomed.map(\.localIdentifier))
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        return Set(doomed.compactMap(\.burstIdentifier)).contains { burst in
            let frames = PHAsset.fetchAssets(withBurstIdentifier: burst, options: options)
            return frames.objects(at: IndexSet(integersIn: 0..<frames.count))
                .contains { !going.contains($0.localIdentifier) }
        }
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
