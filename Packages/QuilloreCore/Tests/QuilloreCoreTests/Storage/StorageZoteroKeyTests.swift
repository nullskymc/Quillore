import XCTest
@testable import QuilloreCore

final class StorageZoteroKeyTests: XCTestCase {
    func testAlphabetMatchesDocumentedCharacterClass() {
        XCTAssertEqual(ZoteroKey.alphabet, "23456789ABCDEFGHIJKLMNPQRSTUVWXZ")
        XCTAssertEqual(ZoteroKey.alphabet.count, 32)
        XCTAssertFalse(ZoteroKey.alphabet.contains("0"))
        XCTAssertFalse(ZoteroKey.alphabet.contains("1"))
        XCTAssertFalse(ZoteroKey.alphabet.contains("O"))
        XCTAssertFalse(ZoteroKey.alphabet.contains("Y"))
        XCTAssertTrue(ZoteroKey.alphabet.contains("I"))
    }

    func testGenerateIsEightCharactersFromTheAlphabet() {
        struct Seeded: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return state
            }
        }

        var first = Seeded(state: 42)
        var second = Seeded(state: 42)
        let key = ZoteroKey.generate(using: &first)
        XCTAssertEqual(key, ZoteroKey.generate(using: &second))
        XCTAssertEqual(key.count, 8)
        XCTAssertTrue(ZoteroKey.isValid(key))
        XCTAssertTrue(key.allSatisfy { ZoteroKey.alphabet.contains($0) })

        var system = SystemRandomNumberGenerator()
        for _ in 0..<64 {
            let generated = ZoteroKey.generate(using: &system)
            XCTAssertEqual(generated.count, 8)
            XCTAssertTrue(ZoteroKey.isValid(generated))
        }
    }

    func testIsValidRejectsZeroOneOAndWrongLength() {
        XCTAssertTrue(ZoteroKey.isValid("23456789"))
        XCTAssertTrue(ZoteroKey.isValid("8WZPBSM7"))
        XCTAssertTrue(ZoteroKey.isValid("IIIIIIII"))

        XCTAssertFalse(ZoteroKey.isValid("00000000"))
        XCTAssertFalse(ZoteroKey.isValid("11111111"))
        XCTAssertFalse(ZoteroKey.isValid("OOOOOOOO"))
        XCTAssertFalse(ZoteroKey.isValid("YYYYYYYY"))
        XCTAssertFalse(ZoteroKey.isValid("2345678O"))
        XCTAssertFalse(ZoteroKey.isValid("23456780"))
        XCTAssertFalse(ZoteroKey.isValid("23456781"))
        XCTAssertFalse(ZoteroKey.isValid("abcdefgH"))
        XCTAssertFalse(ZoteroKey.isValid("ABCDEFG"))
        XCTAssertFalse(ZoteroKey.isValid("ABCDEFGHI"))
        XCTAssertFalse(ZoteroKey.isValid(""))
        XCTAssertFalse(ZoteroKey.isValid("23456789ABCDEFGH"))
    }
}
