@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

final class AssistantMultipartBodyTests {
    private let boundary = "TestBoundary123"

    @Test func twoPhotosAppendExactPartsInOrderAfterTheRequest() {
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
        let body = AssistantMultipartBody(
            json: Data("{}".utf8),
            photos: [firstPhoto, secondPhoto],
            boundary: boundary,
        )

        var expected = Data(
            (
                "--TestBoundary123\r\n"
                    + "Content-Disposition: form-data; name=\"request\"\r\n"
                    + "Content-Type: application/json\r\n\r\n"
                    + "{}"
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
        #expect(body.data == expected)
    }
}
