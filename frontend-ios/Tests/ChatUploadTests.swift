@testable import CalCo
import Foundation
import Testing

final class ChatUploadTests {
    @Test func photosFollowTheRequestInOrderAndUnchanged() {
        let first = Data([0xFF, 0xD8, 0x00, 0x0D, 0x0A, 0x2D, 0x2D, 0xFF, 0xD9])
        let second = Data([0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x2D, 0x0A, 0xFF, 0xD9])
        let upload = ChatUpload(request: "{}", photos: [first, second], boundary: "B")

        var expected = Data("""
        --B\r
        Content-Disposition: form-data; name="request"\r
        Content-Type: application/json\r
        \r
        {}\r
        --B\r
        Content-Disposition: form-data; name="photos"; filename="photo-1.jpg"\r
        Content-Type: image/jpeg\r
        \r\n
        """.utf8)
        expected.append(first)
        expected.append(Data("""
        \r
        --B\r
        Content-Disposition: form-data; name="photos"; filename="photo-2.jpg"\r
        Content-Type: image/jpeg\r
        \r\n
        """.utf8))
        expected.append(second)
        expected.append(Data("\r\n--B--\r\n".utf8))
        #expect(upload.body == expected)
    }
}
