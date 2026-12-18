@testable import CalCo
import XCTest

final class AssistantMultipartBodyTests: XCTestCase {
    private let boundary = "TestBoundary123"

    private func conversation() throws -> AssistantConversation {
        try AssistantConversation(turns: [.init(role: .user, text: "hi")])
    }

    private func occurrenceOffsets(of needle: Data, in haystack: Data) -> [Int] {
        guard !needle.isEmpty else { return [] }
        var offsets: [Int] = []
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(
                  of: needle,
                  options: [],
                  in: searchStart ..< haystack.endIndex,
              )
        {
            offsets.append(haystack.distance(from: haystack.startIndex, to: range.lowerBound))
            searchStart = haystack.index(after: range.lowerBound)
        }
        return offsets
    }

    func testZeroPhotosBodyIsByteIdenticalToCurrentTextOnlyBody() throws {
        let conversation = try conversation()
        let body = try AssistantMultipartBody(
            conversation: conversation,
            purpose: .customFood,
            photos: [],
            boundary: boundary,
        )
        let expected = "--TestBoundary123\r\n"
            + "Content-Disposition: form-data; name=\"conversation\"\r\n"
            + "Content-Type: application/json\r\n\r\n"
            + "{\"purpose\":\"custom_food\",\"turns\":[{\"role\":\"user\",\"text\":\"hi\"}]}"
            + "\r\n--TestBoundary123--\r\n"
        XCTAssertEqual(body.boundary, boundary)
        XCTAssertEqual(body.data, Data(expected.utf8))
        XCTAssertEqual(
            occurrenceOffsets(of: Data("--TestBoundary123--".utf8), in: body.data).count,
            1,
        )
    }

    func testTwoPhotosAppendExactPartsInOrderAfterConversation() throws {
        let firstPhoto = AssistantPhoto(
            id: UUID(0),
            jpegData: Data([0xFF, 0xD8, 0x00, 0x0D, 0x0A, 0x2D, 0x2D, 0xFF, 0xD9]),
            thumbnail: Data([0xFF, 0xD8, 0xDD, 0xD9]),
        )
        let secondPhoto = AssistantPhoto(
            id: UUID(1),
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x2D, 0x0A, 0xFF, 0xD9]),
            thumbnail: Data([0xFF, 0xD8, 0xEE, 0xD9]),
        )
        let body = try AssistantMultipartBody(
            conversation: conversation(),
            purpose: .customFood,
            photos: [firstPhoto, secondPhoto],
            boundary: boundary,
        )

        var expected = Data(
            (
                "--TestBoundary123\r\n"
                    + "Content-Disposition: form-data; name=\"conversation\"\r\n"
                    + "Content-Type: application/json\r\n\r\n"
                    + "{\"purpose\":\"custom_food\",\"turns\":[{\"role\":\"user\",\"text\":\"hi\"}]}"
                    + "\r\n"
            ).utf8,
        )
        expected.append(Data(
            (
                "--TestBoundary123\r\n"
                    + "Content-Disposition: form-data; name=\"photos\"; filename=\"photo-1.jpg\"\r\n"
                    + "Content-Type: image/jpeg\r\n\r\n"
            ).utf8,
        ))
        expected.append(firstPhoto.jpegData)
        expected.append(Data(
            (
                "\r\n--TestBoundary123\r\n"
                    + "Content-Disposition: form-data; name=\"photos\"; filename=\"photo-2.jpg\"\r\n"
                    + "Content-Type: image/jpeg\r\n\r\n"
            ).utf8,
        ))
        expected.append(secondPhoto.jpegData)
        expected.append(Data("\r\n--TestBoundary123--\r\n".utf8))
        XCTAssertEqual(body.data, expected)

        XCTAssertEqual(
            occurrenceOffsets(of: Data("name=\"photos\"".utf8), in: body.data).count,
            2,
        )
        let firstFilename = try XCTUnwrap(
            body.data.range(of: Data("filename=\"photo-1.jpg\"".utf8)),
        )
        let firstPayload = try XCTUnwrap(body.data.range(of: firstPhoto.jpegData))
        let secondFilename = try XCTUnwrap(
            body.data.range(of: Data("filename=\"photo-2.jpg\"".utf8)),
        )
        let secondPayload = try XCTUnwrap(body.data.range(of: secondPhoto.jpegData))
        XCTAssertLessThan(firstFilename.lowerBound, firstPayload.lowerBound)
        XCTAssertLessThan(firstPayload.upperBound, secondFilename.lowerBound)
        XCTAssertLessThan(secondFilename.lowerBound, secondPayload.lowerBound)
        XCTAssertNil(body.data.range(of: firstPhoto.thumbnail))
        XCTAssertNil(body.data.range(of: secondPhoto.thumbnail))
        XCTAssertEqual(
            occurrenceOffsets(of: Data("--TestBoundary123--".utf8), in: body.data).count,
            1,
        )
        let closing = Data("--TestBoundary123--\r\n".utf8)
        XCTAssertEqual(body.data.suffix(closing.count), closing)
    }

    func testFourPhotosAreNumberedOneThroughFourInOrder() throws {
        let payloads: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        let photos = payloads.enumerated().map { index, byte in
            AssistantPhoto(
                id: UUID(index),
                jpegData: Data([0xFF, 0xD8, byte, 0xFF, 0xD9]),
                thumbnail: Data([0xFF, 0xD8, UInt8(0xE0 + index), 0xD9]),
            )
        }
        let body = try AssistantMultipartBody(
            conversation: conversation(),
            purpose: .customFood,
            photos: photos,
            boundary: boundary,
        )

        var filenamePositions: [Int] = []
        for index in 1 ... 4 {
            let range = try XCTUnwrap(
                body.data.range(of: Data("filename=\"photo-\(index).jpg\"".utf8)),
            )
            filenamePositions.append(
                body.data.distance(from: body.data.startIndex, to: range.lowerBound),
            )
        }
        XCTAssertEqual(filenamePositions, filenamePositions.sorted())

        let conversationEnd = try XCTUnwrap(
            body.data.range(
                of: Data("{\"purpose\":\"custom_food\",\"turns\":[{\"role\":\"user\",\"text\":\"hi\"}]}\r\n".utf8),
            ),
        ).upperBound
        var payloadPositions: [Int] = []
        for byte in payloads {
            let needle = Data([0xFF, 0xD8, byte, 0xFF, 0xD9])
            let range = try XCTUnwrap(body.data.range(of: needle))
            XCTAssertGreaterThan(range.lowerBound, conversationEnd)
            payloadPositions.append(
                body.data.distance(from: body.data.startIndex, to: range.lowerBound),
            )
        }
        XCTAssertEqual(payloadPositions, payloadPositions.sorted())

        XCTAssertEqual(
            occurrenceOffsets(of: Data("Content-Type: image/jpeg".utf8), in: body.data).count,
            4,
        )
        XCTAssertEqual(
            occurrenceOffsets(of: Data("name=\"photos\"".utf8), in: body.data).count,
            4,
        )
        XCTAssertEqual(
            occurrenceOffsets(of: Data("--TestBoundary123--".utf8), in: body.data).count,
            1,
        )
    }
}
