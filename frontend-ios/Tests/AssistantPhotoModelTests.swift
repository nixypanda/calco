@testable import CalCo
import Foundation
import Testing

@MainActor
final class AssistantPhotoModelTests {
    @Test func assistantPhotoLimitsAndByteCount() {
        let photo = AssistantPhoto(
            id: UUID(0),
            jpegData: Data(count: 1234),
            thumbnail: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        )
        #expect(photo.byteCount == 1234)
        #expect(AssistantPhotoLimits.maxCount == 4)
        #expect(AssistantPhotoLimits.maxBytesPerPhoto == (15 * 1024 * 1024))
        #expect(AssistantPhotoLimits.maxTotalBytes == (40 * 1024 * 1024))

        let same = AssistantPhoto(
            id: UUID(0),
            jpegData: Data(count: 1234),
            thumbnail: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        )
        #expect(photo == same)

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
        #expect(photo != differentID)
        #expect(photo != differentBody)
    }

    @Test func assistantPhotoErrorMessagesMapToCatalogStrings() {
        let messages = [
            AssistantPhotoError.tooMany.message,
            AssistantPhotoError.unreadable.message,
            AssistantPhotoError.tooLarge.message,
            AssistantPhotoError.totalTooLarge.message,
        ]
        #expect(
            AssistantPhotoError.tooMany.message ==
                String(localized: "assistant.photos.error.tooMany"),
        )
        #expect(
            AssistantPhotoError.unreadable.message ==
                String(localized: "assistant.photos.error.unreadable"),
        )
        #expect(
            AssistantPhotoError.tooLarge.message ==
                String(localized: "assistant.photos.error.tooLarge"),
        )
        #expect(
            AssistantPhotoError.totalTooLarge.message ==
                String(localized: "assistant.photos.error.totalTooLarge"),
        )
        #expect(messages.allSatisfy { !$0.isEmpty })
        #expect(Set(messages).count == 4)
    }

    @Test func photosRejectedServiceErrorMessageUsesCatalogString() {
        let error = AssistantServiceError.photosRejected("server detail")
        #expect(error.message == String(localized: "assistant.error.photos"))
        #expect(!error.message.isEmpty)
        #expect(error == .photosRejected("server detail"))
    }
}
