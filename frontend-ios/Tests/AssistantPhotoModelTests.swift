@testable import CalCo
import XCTest

final class AssistantPhotoModelTests: XCTestCase {
    func testAssistantPhotoLimitsAndByteCount() {
        let photo = AssistantPhoto(
            id: UUID(0),
            jpegData: Data(count: 1234),
            thumbnail: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        )
        XCTAssertEqual(photo.byteCount, 1234)
        XCTAssertEqual(AssistantPhotoLimits.maxCount, 4)
        XCTAssertEqual(AssistantPhotoLimits.maxBytesPerPhoto, 15 * 1024 * 1024)
        XCTAssertEqual(AssistantPhotoLimits.maxTotalBytes, 40 * 1024 * 1024)

        let same = AssistantPhoto(
            id: UUID(0),
            jpegData: Data(count: 1234),
            thumbnail: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        )
        XCTAssertEqual(photo, same)

        let differentID = AssistantPhoto(
            id: UUID(1),
            jpegData: Data(count: 1234),
            thumbnail: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        )
        let differentBody = AssistantPhoto(
            id: UUID(0),
            jpegData: Data(count: 1235),
            thumbnail: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        )
        XCTAssertNotEqual(photo, differentID)
        XCTAssertNotEqual(photo, differentBody)
    }

    func testAssistantPhotoErrorMessagesMapToCatalogStrings() {
        let messages = [
            AssistantPhotoError.tooMany.message,
            AssistantPhotoError.unreadable.message,
            AssistantPhotoError.tooLarge.message,
            AssistantPhotoError.totalTooLarge.message,
        ]
        XCTAssertEqual(
            AssistantPhotoError.tooMany.message,
            String(localized: "assistant.photos.error.tooMany"),
        )
        XCTAssertEqual(
            AssistantPhotoError.unreadable.message,
            String(localized: "assistant.photos.error.unreadable"),
        )
        XCTAssertEqual(
            AssistantPhotoError.tooLarge.message,
            String(localized: "assistant.photos.error.tooLarge"),
        )
        XCTAssertEqual(
            AssistantPhotoError.totalTooLarge.message,
            String(localized: "assistant.photos.error.totalTooLarge"),
        )
        XCTAssertTrue(messages.allSatisfy { !$0.isEmpty })
        XCTAssertEqual(Set(messages).count, 4)
    }

    func testPhotosRejectedServiceErrorMessageUsesCatalogString() {
        let error = AssistantServiceError.photosRejected("server detail")
        XCTAssertEqual(error.message, String(localized: "assistant.error.photos"))
        XCTAssertFalse(error.message.isEmpty)
        XCTAssertEqual(error, .photosRejected("server detail"))
    }
}
