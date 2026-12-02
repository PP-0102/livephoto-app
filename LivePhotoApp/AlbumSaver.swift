import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

// MARK: - Save hotel photos into a named Photos album
//
// The PC app saves a hotel into a folder named after the hotel, with a
// subfolder per room type. iPhones have no folders, but Photos albums
// are the equivalent: this saves a group into an album named
// "<酒店名>" or "<酒店名>-<房型名>".
// - Downloads + JPEG conversion happen first (outside the Photos change).
// - One performChanges block then creates all assets and adds them to
//   the album, so a group lands together or not at all.
// - If album creation / adding fails, the caller falls back to the plain
//   save (ImageSaver.saveImage), so photos are never lost.
// - iOS 15.0+ compatible: PHPhotoLibrary / PHAssetCollection APIs used
//   here exist since iOS 8.

struct AlbumSaver {

    /// Save images into an album. Returns how many were saved.
    /// Throws when the download fails for every image.
    static func saveImages(_ items: [ImageItem], albumTitle: String) async throws -> Int {
        // 1. Download + convert every image to JPEG data first.
        var jpegDatas: [Data] = []
        for item in items {
            if let data = try? await downloadJPEGData(item: item) {
                jpegDatas.append(data)
            }
        }
        guard !jpegDatas.isEmpty else { throw SaverError.downloadFailed }

        // 2. Find or create the album (creation needs its own change block).
        let album = try await fetchOrCreateAlbum(title: albumTitle)

        // 3. Create the assets and add them to the album in one change.
        // Track whether anything was actually added: if the re-fetch
        // inside the change block returns nil, the change still
        // "succeeds" with zero assets — that must not report success.
        var didAdd = false
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                guard let collection = PHAssetCollection.fetchAssetCollections(
                    withLocalIdentifiers: [album.localIdentifier], options: nil).firstObject else { return }
                var placeholders: [PHObjectPlaceholder] = []
                for data in jpegDatas {
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, data: data, options: nil)
                    if let ph = request.placeholderForCreatedAsset { placeholders.append(ph) }
                }
                if !placeholders.isEmpty,
                   let change = PHAssetCollectionChangeRequest(for: collection) {
                    change.addAssets(NSArray(array: placeholders))
                    didAdd = true
                }
            }, completionHandler: { success, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: SaverError.saveFailed)
                }
            })
        }
        guard didAdd else { throw SaverError.saveFailed }
        return jpegDatas.count
    }

    private static func fetchOrCreateAlbum(title: String) async throws -> PHAssetCollection {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "localizedTitle == %@", title)
        if let existing = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any,
                                                                  options: options).firstObject {
            return existing
        }
        var identifier: String?
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                // creationRequestForAssetCollection returns a non-Optional
                // in the current SDK, so `if let` on it fails to compile.
                let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                    identifier = request.placeholderForCreatedAssetCollection.localIdentifier
            }, completionHandler: { success, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: SaverError.saveFailed)
                }
            })
        }
        guard let id = identifier,
              let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw SaverError.saveFailed
        }
        return album
    }

    private static func downloadJPEGData(item: ImageItem) async throws -> Data {
        let imageData: Data
        do {
            imageData = try await downloadImageData(from: item.imageURL)
        } catch {
            imageData = try await downloadImageData(from: item.fallbackURL)
        }
        guard let image = UIImage(data: imageData), let cgImage = image.cgImage else {
            throw SaverError.invalidImage
        }
        let tempDir = FileManager.default.temporaryDirectory
        let jpgURL = tempDir.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: jpgURL) }
        guard let dest = CGImageDestinationCreateWithURL(
            jpgURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw SaverError.jpegEncodeFailed
        }
        CGImageDestinationSetProperties(
            dest, [kCGImageDestinationLossyCompressionQuality as String: 0.92] as CFDictionary)
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { throw SaverError.jpegEncodeFailed }
        return try Data(contentsOf: jpgURL)
    }

    private static func downloadImageData(from url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw SaverError.downloadFailed
        }
        guard UIImage(data: data) != nil else { throw SaverError.invalidImage }
        return data
    }
}
