import ComposableArchitecture
import Foundation
import PhotosUI
import SwiftUI
import UIKit

public struct AssistantPhotoProcessor: Sendable {
    public var process: @Sendable ([Data]) async throws -> [AssistantPhoto]
    public var loadPickerItem: @Sendable (PhotosPickerItem) async throws -> Data

    public init(
        process: @escaping @Sendable ([Data]) async throws -> [AssistantPhoto],
        loadPickerItem: @escaping @Sendable (PhotosPickerItem) async throws -> Data = { _ in
            throw AssistantPhotoError.unreadable
        },
    ) {
        self.process = process
        self.loadPickerItem = loadPickerItem
    }

    public static let live = AssistantPhotoProcessor(
        process: { inputs in
            try AssistantPhotoTranscoder.process(inputs)
        },
        loadPickerItem: { item in
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw AssistantPhotoError.unreadable
            }
            return data
        },
    )

    public static let testValue = AssistantPhotoProcessor(process: { _ in
        throw AssistantPhotoError.unreadable
    })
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
        maxPhotoBytes: Int = AssistantPhotoLimits.maxBytesPerPhoto,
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

    static func process(_ inputs: [Data]) throws -> [AssistantPhoto] {
        var photos: [AssistantPhoto] = []
        photos.reserveCapacity(inputs.count)
        for input in inputs {
            try Task.checkCancellation()
            try photos.append(transcode(input))
        }
        return photos
    }
}

public extension DependencyValues {
    var assistantPhotoProcessor: AssistantPhotoProcessor {
        get { self[AssistantPhotoProcessorKey.self] }
        set { self[AssistantPhotoProcessorKey.self] = newValue }
    }
}

private enum AssistantPhotoProcessorKey: DependencyKey {
    static let liveValue = AssistantPhotoProcessor.live
    static let testValue = AssistantPhotoProcessor.testValue
}
