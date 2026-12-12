import Foundation
import Photos
import UIKit

enum PhotoSaver {
    static func save(fileURL: URL, isVideo: Bool) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw DownloadError.photosDenied }
        var target = fileURL
        let photoFriendly: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif"]
        if !isVideo, !photoFriendly.contains(fileURL.pathExtension.lowercased()),
           let image = UIImage(contentsOfFile: fileURL.path),
           let data = image.jpegData(compressionQuality: 0.95) {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
            try data.write(to: temp)
            target = temp
        }
        let finalURL = target
        try await PHPhotoLibrary.shared().performChanges {
            if isVideo {
                _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: finalURL)
            } else {
                _ = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: finalURL)
            }
        }
    }
}
