@testable import CalCo
import Foundation
import Testing
import UIKit

@MainActor
final class AssistantPhotoProcessorTests {
    private func makeImage(width: Int, height: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: width, height: height)
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let cgContext = context.cgContext
            let quadrants: [(UIColor, CGRect)] = [
                (
                    .red,
                    CGRect(x: 0, y: 0, width: size.width / 2, height: size.height / 2),
                ),
                (
                    .blue,
                    CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height / 2),
                ),
                (
                    .green,
                    CGRect(x: 0, y: size.height / 2, width: size.width / 2, height: size.height / 2),
                ),
                (
                    .yellow,
                    CGRect(
                        x: size.width / 2,
                        y: size.height / 2,
                        width: size.width / 2,
                        height: size.height / 2,
                    ),
                ),
            ]
            for (color, rect) in quadrants {
                cgContext.setFillColor(color.cgColor)
                cgContext.fill(rect)
            }
        }
    }

    private func cgSize(of data: Data) throws -> (width: Int, height: Int) {
        let image = try #require(UIImage(data: data))
        let cgImage = try #require(image.cgImage)
        return (cgImage.width, cgImage.height)
    }

    private func assertJPEG(
        _ data: Data,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        #expect(!data.isEmpty, "JPEG data is empty", sourceLocation: sourceLocation)
        #expect(Array(data.prefix(2)) == [0xFF, 0xD8], "Missing JPEG magic bytes", sourceLocation: sourceLocation)
        #expect(UIImage(data: data) != nil, "JPEG data did not decode", sourceLocation: sourceLocation)
    }

    private func assertSize(
        _ data: Data,
        width: Int,
        height: Int,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) throws {
        let size = try cgSize(of: data)
        #expect(size.width == width, sourceLocation: sourceLocation)
        #expect(size.height == height, sourceLocation: sourceLocation)
    }

    @Test func targetSizeScalesDownLongEdgeAndNeverUpscales() {
        #expect(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 4000, height: 3000),
                maxLongEdge: 2048,
            ) ==
                CGSize(width: 2048, height: 1536),
        )
        #expect(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 3000, height: 4000),
                maxLongEdge: 2048,
            ) ==
                CGSize(width: 1536, height: 2048),
        )
        #expect(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 5000, height: 5000),
                maxLongEdge: 2048,
            ) ==
                CGSize(width: 2048, height: 2048),
        )
        #expect(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 2048, height: 1024),
                maxLongEdge: 2048,
            ) ==
                CGSize(width: 2048, height: 1024),
        )
        #expect(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 100, height: 60),
                maxLongEdge: 2048,
            ) ==
                CGSize(width: 100, height: 60),
        )
        #expect(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 60, height: 100),
                maxLongEdge: 240,
            ) ==
                CGSize(width: 60, height: 100),
        )
        #expect(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 4000, height: 3000),
                maxLongEdge: 240,
            ) ==
                CGSize(width: 240, height: 180),
        )
    }

    @Test func transcodeLargeLandscapeImageDownscalesUploadTo2048AndThumbnailTo240() throws {
        let image = makeImage(width: 4000, height: 3000)
        let inputs: [(String, Data)] = try [
            ("png", #require(image.pngData())),
            ("jpeg", #require(image.jpegData(compressionQuality: 1))),
        ]
        for (label, input) in inputs {
            let photo = try AssistantPhotoTranscoder.transcode(input, id: UUID(0))
            #expect(photo.id == UUID(0), Comment(rawValue: label))
            assertJPEG(photo.jpegData)
            assertJPEG(photo.thumbnail)
            try assertSize(photo.jpegData, width: 2048, height: 1536)
            try assertSize(photo.thumbnail, width: 240, height: 180)
            #expect(photo.byteCount == photo.jpegData.count, Comment(rawValue: label))
            #expect(photo.byteCount <= AssistantPhotoLimits.maxBytesPerPhoto, Comment(rawValue: label))
        }
    }

    @Test func transcodePortraitImageDownscalesTo1536By2048AndThumbnail180By240() throws {
        let input = try #require(makeImage(width: 3000, height: 4000).pngData())
        let photo = try AssistantPhotoTranscoder.transcode(input)
        assertJPEG(photo.jpegData)
        assertJPEG(photo.thumbnail)
        try assertSize(photo.jpegData, width: 1536, height: 2048)
        try assertSize(photo.thumbnail, width: 180, height: 240)
    }

    @Test func transcodeSmallImageIsNotUpscaledForUploadOrThumbnail() throws {
        let input = try #require(makeImage(width: 100, height: 60).pngData())
        let photo = try AssistantPhotoTranscoder.transcode(input)
        assertJPEG(photo.jpegData)
        assertJPEG(photo.thumbnail)
        try assertSize(photo.jpegData, width: 100, height: 60)
        try assertSize(photo.thumbnail, width: 100, height: 60)
    }

    @Test func resizedAppliesOrientationAndDownscalesLargeImageInOnePass() throws {
        let landscape = makeImage(width: 4000, height: 3000)
        let cgImage = try #require(landscape.cgImage)
        let right = UIImage(cgImage: cgImage, scale: 1, orientation: .right)
        #expect(right.size == CGSize(width: 3000, height: 4000))

        let resized = AssistantPhotoTranscoder.resized(right, maxLongEdge: 2048)
        #expect(resized.imageOrientation == .up)
        #expect(resized.size == CGSize(width: 1536, height: 2048))
        let resizedCG = try #require(resized.cgImage)
        #expect(resizedCG.width == 1536)
        #expect(resizedCG.height == 2048)
    }

    @Test func transcodeOrientationRightImageProducesUprightPortraitOutput() throws {
        let landscape = makeImage(width: 400, height: 200)
        let cgImage = try #require(landscape.cgImage)
        let right = UIImage(cgImage: cgImage, scale: 1, orientation: .right)
        let jpeg = try #require(right.jpegData(compressionQuality: 0.9))
        #expect(UIImage(data: jpeg)?.imageOrientation == .right)

        let photo = try AssistantPhotoTranscoder.transcode(jpeg)
        assertJPEG(photo.jpegData)
        assertJPEG(photo.thumbnail)
        try assertSize(photo.jpegData, width: 200, height: 400)
        try assertSize(photo.thumbnail, width: 120, height: 240)
        #expect(UIImage(data: photo.jpegData)?.imageOrientation == .up)
    }

    @Test func transcodeProducesJPEGMagicBytesFromPNGInput() throws {
        let png = try #require(makeImage(width: 320, height: 240).pngData())
        #expect(Array(png.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
        let photo = try AssistantPhotoTranscoder.transcode(png)
        #expect(Array(photo.jpegData.prefix(2)) == [0xFF, 0xD8])
        #expect(Array(photo.thumbnail.prefix(2)) == [0xFF, 0xD8])
        #expect(photo.jpegData != png)
        #expect(photo.thumbnail != png)
        #expect(Array(photo.jpegData.prefix(4)) != [0x89, 0x50, 0x4E, 0x47])
    }

    @Test func transcodeRejectsUnreadableDataWithUnreadable() throws {
        let badInputs = [
            Data("not an image".utf8),
            Data(),
            Data([0xFF, 0xD8, 0xFF]),
        ]
        for input in badInputs {
            #expect(throws: AssistantPhotoError.unreadable) {
                try AssistantPhotoTranscoder.transcode(input)
            }
        }
        let good = try #require(makeImage(width: 10, height: 10).pngData())
        #expect(throws: AssistantPhotoError.unreadable) {
            try AssistantPhotoTranscoder.process([good, Data("bad".utf8)])
        }
    }

    @Test func transcodeFailsWithTooLargeWhenBudgetCannotBeMet() throws {
        let png = try #require(makeImage(width: 400, height: 300).pngData())
        #expect(throws: AssistantPhotoError.tooLarge) {
            try AssistantPhotoTranscoder.transcode(png, maxPhotoBytes: 16)
        }
    }

    @Test func encodeJPEGFallsBackToLowerQualityWhenHigherQualityExceedsBudget() throws {
        let image = makeImage(width: 400, height: 300)
        let high = try #require(AssistantPhotoTranscoder.encodeJPEG(
            image,
            maxLongEdge: 400,
            qualities: [1.0],
            maxBytes: Int.max,
        ))
        let low = try #require(AssistantPhotoTranscoder.encodeJPEG(
            image,
            maxLongEdge: 400,
            qualities: [0.1],
            maxBytes: Int.max,
        ))
        #expect(high.count > low.count)
        let budgeted = try #require(AssistantPhotoTranscoder.encodeJPEG(
            image,
            maxLongEdge: 400,
            qualities: [1.0, 0.1],
            maxBytes: low.count,
        ))
        #expect(budgeted.count <= low.count)
        #expect(budgeted == low)
        assertJPEG(high)
        assertJPEG(low)
        assertJPEG(budgeted)
    }

    @Test func liveProcessorProcessesMultipleInputsInOrder() async throws {
        let firstInput = try #require(makeImage(width: 400, height: 200).pngData())
        let secondInput = try #require(makeImage(width: 100, height: 100).pngData())
        let photos = try await AssistantPhotoProcessor.live.process([firstInput, secondInput])
        #expect(photos.count == 2)
        try assertSize(photos[0].jpegData, width: 400, height: 200)
        try assertSize(photos[1].jpegData, width: 100, height: 100)
        for photo in photos {
            assertJPEG(photo.jpegData)
            assertJPEG(photo.thumbnail)
            let thumbnailSize = try cgSize(of: photo.thumbnail)
            #expect(max(thumbnailSize.width, thumbnailSize.height) <= 240)
        }
        #expect(photos[0].id != photos[1].id)
    }

    @Test func liveProcessorPropagatesUnreadableForBadInput() async throws {
        let good = try #require(makeImage(width: 20, height: 20).pngData())
        let bad = Data([0x00, 0x01, 0x02])
        do {
            _ = try await AssistantPhotoProcessor.live.process([good, bad])
            Issue.record("Expected unreadable")
        } catch {
            #expect(error as? AssistantPhotoError == .unreadable)
        }
    }

    @Test func valueProcessorThrowsUnreadable() async throws {
        let good = try #require(makeImage(width: 20, height: 20).jpegData(compressionQuality: 0.8))
        do {
            _ = try await AssistantPhotoProcessor.testValue.process([good])
            Issue.record("testValue must throw")
        } catch {
            #expect(error as? AssistantPhotoError == .unreadable)
        }
    }
}
