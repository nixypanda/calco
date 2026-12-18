@testable import CalCo
import UIKit
import XCTest

@MainActor
final class AssistantPhotoProcessorTests: XCTestCase {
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
        let image = try XCTUnwrap(UIImage(data: data))
        let cgImage = try XCTUnwrap(image.cgImage)
        return (cgImage.width, cgImage.height)
    }

    private func assertJPEG(
        _ data: Data,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        XCTAssertFalse(data.isEmpty, "JPEG data is empty", file: file, line: line)
        XCTAssertEqual(Array(data.prefix(2)), [0xFF, 0xD8], "Missing JPEG magic bytes", file: file, line: line)
        XCTAssertNotNil(UIImage(data: data), "JPEG data did not decode", file: file, line: line)
    }

    private func assertSize(
        _ data: Data,
        width: Int,
        height: Int,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) throws {
        let size = try cgSize(of: data)
        XCTAssertEqual(size.width, width, file: file, line: line)
        XCTAssertEqual(size.height, height, file: file, line: line)
    }

    func testTargetSizeScalesDownLongEdgeAndNeverUpscales() {
        XCTAssertEqual(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 4000, height: 3000),
                maxLongEdge: 2048,
            ),
            CGSize(width: 2048, height: 1536),
        )
        XCTAssertEqual(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 3000, height: 4000),
                maxLongEdge: 2048,
            ),
            CGSize(width: 1536, height: 2048),
        )
        XCTAssertEqual(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 5000, height: 5000),
                maxLongEdge: 2048,
            ),
            CGSize(width: 2048, height: 2048),
        )
        XCTAssertEqual(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 2048, height: 1024),
                maxLongEdge: 2048,
            ),
            CGSize(width: 2048, height: 1024),
        )
        XCTAssertEqual(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 100, height: 60),
                maxLongEdge: 2048,
            ),
            CGSize(width: 100, height: 60),
        )
        XCTAssertEqual(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 60, height: 100),
                maxLongEdge: 240,
            ),
            CGSize(width: 60, height: 100),
        )
        XCTAssertEqual(
            AssistantPhotoTranscoder.targetSize(
                for: CGSize(width: 4000, height: 3000),
                maxLongEdge: 240,
            ),
            CGSize(width: 240, height: 180),
        )
    }

    func testTranscodeLargeLandscapeImageDownscalesUploadTo2048AndThumbnailTo240() throws {
        let image = makeImage(width: 4000, height: 3000)
        let inputs: [(String, Data)] = try [
            ("png", XCTUnwrap(image.pngData())),
            ("jpeg", XCTUnwrap(image.jpegData(compressionQuality: 1))),
        ]
        for (label, input) in inputs {
            let photo = try AssistantPhotoTranscoder.transcode(input, id: UUID(0))
            XCTAssertEqual(photo.id, UUID(0), label)
            assertJPEG(photo.jpegData)
            assertJPEG(photo.thumbnail)
            try assertSize(photo.jpegData, width: 2048, height: 1536)
            try assertSize(photo.thumbnail, width: 240, height: 180)
            XCTAssertEqual(photo.byteCount, photo.jpegData.count, label)
            XCTAssertLessThanOrEqual(
                photo.byteCount,
                AssistantPhotoLimits.maxBytesPerPhoto,
                label,
            )
        }
    }

    func testTranscodePortraitImageDownscalesTo1536By2048AndThumbnail180By240() throws {
        let input = try XCTUnwrap(makeImage(width: 3000, height: 4000).pngData())
        let photo = try AssistantPhotoTranscoder.transcode(input)
        assertJPEG(photo.jpegData)
        assertJPEG(photo.thumbnail)
        try assertSize(photo.jpegData, width: 1536, height: 2048)
        try assertSize(photo.thumbnail, width: 180, height: 240)
    }

    func testTranscodeSmallImageIsNotUpscaledForUploadOrThumbnail() throws {
        let input = try XCTUnwrap(makeImage(width: 100, height: 60).pngData())
        let photo = try AssistantPhotoTranscoder.transcode(input)
        assertJPEG(photo.jpegData)
        assertJPEG(photo.thumbnail)
        try assertSize(photo.jpegData, width: 100, height: 60)
        try assertSize(photo.thumbnail, width: 100, height: 60)
    }

    func testResizedAppliesOrientationAndDownscalesLargeImageInOnePass() throws {
        let landscape = makeImage(width: 4000, height: 3000)
        let cgImage = try XCTUnwrap(landscape.cgImage)
        let right = UIImage(cgImage: cgImage, scale: 1, orientation: .right)
        XCTAssertEqual(right.size, CGSize(width: 3000, height: 4000))

        let resized = AssistantPhotoTranscoder.resized(right, maxLongEdge: 2048)
        XCTAssertEqual(resized.imageOrientation, .up)
        XCTAssertEqual(resized.size, CGSize(width: 1536, height: 2048))
        let resizedCG = try XCTUnwrap(resized.cgImage)
        XCTAssertEqual(resizedCG.width, 1536)
        XCTAssertEqual(resizedCG.height, 2048)
    }

    func testTranscodeOrientationRightImageProducesUprightPortraitOutput() throws {
        let landscape = makeImage(width: 400, height: 200)
        let cgImage = try XCTUnwrap(landscape.cgImage)
        let right = UIImage(cgImage: cgImage, scale: 1, orientation: .right)
        let jpeg = try XCTUnwrap(right.jpegData(compressionQuality: 0.9))
        XCTAssertEqual(UIImage(data: jpeg)?.imageOrientation, .right)

        let photo = try AssistantPhotoTranscoder.transcode(jpeg)
        assertJPEG(photo.jpegData)
        assertJPEG(photo.thumbnail)
        try assertSize(photo.jpegData, width: 200, height: 400)
        try assertSize(photo.thumbnail, width: 120, height: 240)
        XCTAssertEqual(UIImage(data: photo.jpegData)?.imageOrientation, .up)
    }

    func testTranscodeProducesJPEGMagicBytesFromPNGInput() throws {
        let png = try XCTUnwrap(makeImage(width: 320, height: 240).pngData())
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        let photo = try AssistantPhotoTranscoder.transcode(png)
        XCTAssertEqual(Array(photo.jpegData.prefix(2)), [0xFF, 0xD8])
        XCTAssertEqual(Array(photo.thumbnail.prefix(2)), [0xFF, 0xD8])
        XCTAssertNotEqual(photo.jpegData, png)
        XCTAssertNotEqual(photo.thumbnail, png)
        XCTAssertNotEqual(Array(photo.jpegData.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
    }

    func testTranscodeRejectsUnreadableDataWithUnreadable() throws {
        let badInputs = [
            Data("not an image".utf8),
            Data(),
            Data([0xFF, 0xD8, 0xFF]),
        ]
        for input in badInputs {
            XCTAssertThrowsError(try AssistantPhotoTranscoder.transcode(input)) { error in
                XCTAssertEqual(error as? AssistantPhotoError, .unreadable)
            }
        }
        let good = try XCTUnwrap(makeImage(width: 10, height: 10).pngData())
        XCTAssertThrowsError(try AssistantPhotoTranscoder.process([good, Data("bad".utf8)])) { error in
            XCTAssertEqual(error as? AssistantPhotoError, .unreadable)
        }
    }

    func testTranscodeFailsWithTooLargeWhenBudgetCannotBeMet() throws {
        let png = try XCTUnwrap(makeImage(width: 400, height: 300).pngData())
        XCTAssertThrowsError(try AssistantPhotoTranscoder.transcode(png, maxPhotoBytes: 16)) { error in
            XCTAssertEqual(error as? AssistantPhotoError, .tooLarge)
        }
    }

    func testEncodeJPEGFallsBackToLowerQualityWhenHigherQualityExceedsBudget() throws {
        let image = makeImage(width: 400, height: 300)
        let high = try XCTUnwrap(AssistantPhotoTranscoder.encodeJPEG(
            image,
            maxLongEdge: 400,
            qualities: [1.0],
            maxBytes: Int.max,
        ))
        let low = try XCTUnwrap(AssistantPhotoTranscoder.encodeJPEG(
            image,
            maxLongEdge: 400,
            qualities: [0.1],
            maxBytes: Int.max,
        ))
        XCTAssertGreaterThan(high.count, low.count)
        let budgeted = try XCTUnwrap(AssistantPhotoTranscoder.encodeJPEG(
            image,
            maxLongEdge: 400,
            qualities: [1.0, 0.1],
            maxBytes: low.count,
        ))
        XCTAssertLessThanOrEqual(budgeted.count, low.count)
        XCTAssertEqual(budgeted, low)
        assertJPEG(high)
        assertJPEG(low)
        assertJPEG(budgeted)
    }

    func testLiveProcessorProcessesMultipleInputsInOrder() async throws {
        let firstInput = try XCTUnwrap(makeImage(width: 400, height: 200).pngData())
        let secondInput = try XCTUnwrap(makeImage(width: 100, height: 100).pngData())
        let photos = try await AssistantPhotoProcessor.live.process([firstInput, secondInput])
        XCTAssertEqual(photos.count, 2)
        try assertSize(photos[0].jpegData, width: 400, height: 200)
        try assertSize(photos[1].jpegData, width: 100, height: 100)
        for photo in photos {
            assertJPEG(photo.jpegData)
            assertJPEG(photo.thumbnail)
            let thumbnailSize = try cgSize(of: photo.thumbnail)
            XCTAssertLessThanOrEqual(max(thumbnailSize.width, thumbnailSize.height), 240)
        }
        XCTAssertNotEqual(photos[0].id, photos[1].id)
    }

    func testLiveProcessorPropagatesUnreadableForBadInput() async throws {
        let good = try XCTUnwrap(makeImage(width: 20, height: 20).pngData())
        let bad = Data([0x00, 0x01, 0x02])
        do {
            _ = try await AssistantPhotoProcessor.live.process([good, bad])
            XCTFail("Expected unreadable")
        } catch {
            XCTAssertEqual(error as? AssistantPhotoError, .unreadable)
        }
    }

    func testTestValueProcessorThrowsUnreadable() async throws {
        let good = try XCTUnwrap(makeImage(width: 20, height: 20).jpegData(compressionQuality: 0.8))
        do {
            _ = try await AssistantPhotoProcessor.testValue.process([good])
            XCTFail("testValue must throw")
        } catch {
            XCTAssertEqual(error as? AssistantPhotoError, .unreadable)
        }
    }
}
