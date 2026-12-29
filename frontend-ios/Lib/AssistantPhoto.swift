import UIKit

struct AssistantPhoto: Identifiable, Equatable, Sendable {
    let id: UUID
    let jpegData: Data
    let thumbnail: Data

    static let maxBytes = 4 * 1024 * 1024

    @concurrent
    static func transcoded(from data: Data) async throws -> AssistantPhoto {
        try AssistantPhotoTranscoder.transcode(data)
    }
}

enum AssistantPhotoError: Error {
    case unreadable
    case tooLarge
}

enum AssistantPhotoTranscoder {
    /// The server shrinks photos to this size anyway.
    static let uploadMaxLongEdge: CGFloat = 1600
    static let uploadQualities: [CGFloat] = [0.8, 0.6, 0.4]
    static let thumbnailMaxLongEdge: CGFloat = 240
    static let thumbnailQuality: CGFloat = 0.7

    static func targetSize(for size: CGSize, maxLongEdge: CGFloat) -> CGSize {
        let width = max(0, size.width)
        let height = max(0, size.height)
        let longEdge = max(width, height)
        guard longEdge > maxLongEdge, longEdge > 0 else {
            return CGSize(
                width: max(1, width.rounded()),
                height: max(1, height.rounded()),
            )
        }
        let scale = maxLongEdge / longEdge
        return CGSize(
            width: max(1, (width * scale).rounded()),
            height: max(1, (height * scale).rounded()),
        )
    }

    static func resized(_ image: UIImage, maxLongEdge: CGFloat) -> UIImage {
        let target = targetSize(for: image.size, maxLongEdge: maxLongEdge)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    static func encodeJPEG(
        _ image: UIImage,
        maxLongEdge: CGFloat,
        qualities: [CGFloat],
        maxBytes: Int,
    ) -> Data? {
        let resizedImage = resized(image, maxLongEdge: maxLongEdge)
        return encodeJPEG(resizedImage, qualities: qualities, maxBytes: maxBytes)
    }

    private static func encodeJPEG(
        _ resizedImage: UIImage,
        qualities: [CGFloat],
        maxBytes: Int,
    ) -> Data? {
        for quality in qualities {
            guard let data = resizedImage.jpegData(compressionQuality: quality) else {
                continue
            }
            if data.count <= maxBytes {
                return data
            }
        }
        return nil
    }

    static func transcode(
        _ data: Data,
        id: UUID = UUID(),
        maxPhotoBytes: Int = AssistantPhoto.maxBytes,
    ) throws -> AssistantPhoto {
        try autoreleasepool {
            guard let image = UIImage(data: data) else {
                throw AssistantPhotoError.unreadable
            }
            let uploadImage = resized(image, maxLongEdge: uploadMaxLongEdge)
            let upload = encodeJPEG(
                uploadImage,
                qualities: uploadQualities,
                maxBytes: maxPhotoBytes,
            )
            try Task.checkCancellation()
            let thumbnail = upload.flatMap { _ in
                encodeJPEG(
                    uploadImage,
                    maxLongEdge: thumbnailMaxLongEdge,
                    qualities: [thumbnailQuality],
                    maxBytes: maxPhotoBytes,
                )
            }
            guard let jpegData = upload, let thumbnail else {
                throw AssistantPhotoError.tooLarge
            }
            return AssistantPhoto(id: id, jpegData: jpegData, thumbnail: thumbnail)
        }
    }
}
