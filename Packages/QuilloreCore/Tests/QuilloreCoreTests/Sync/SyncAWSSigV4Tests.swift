import XCTest
@testable import QuilloreCore

final class SyncAWSSigV4Tests: XCTestCase {
    func testDocumentationGETSignature() {
        // Public AWS Signature Version 4 example. This is not a live credential.
        let output = AWSSigV4.sign(AWSSigV4.Input(
            method: "GET",
            canonicalURI: "/",
            canonicalQuery: "Action=ListUsers&Version=2010-05-08",
            headers: [
                "content-type": "application/x-www-form-urlencoded; charset=utf-8",
                "host": "iam.amazonaws.com",
            ],
            payloadHash: AWSSigV4.emptyPayloadHash,
            region: "us-east-1",
            service: "iam",
            accessKeyID: "AKIAIOSFODNN7EXAMPLE",
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
            date: syncFixedDate()
        ))
        XCTAssertEqual(output.amzDate, "20150830T123600Z")
        XCTAssertEqual(output.credentialScope, "20150830/us-east-1/iam/aws4_request")
        XCTAssertTrue(output.stringToSign.contains("f536975d06c0309214f805bb90ccff089219ecd68b2577efef23edd43b7e1a59"))
        XCTAssertEqual(output.signature, "5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7")
        XCTAssertEqual(
            output.authorization,
            "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20150830/us-east-1/iam/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7"
        )
    }
}
