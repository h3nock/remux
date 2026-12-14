import Foundation
import XCTest
@testable import Remux

/// JSON kept as core wrote it: read and written again, a value comes back byte for byte.
final class HerdrCoreJSONTests: XCTestCase {
    /// Members in their order, not sorted; numbers as written, `1.0` a float and `100000.0` too; a big integer whole;
    /// text that needs no escape raw, as core writes it.
    func testAValueComesBackAsItWasWritten() throws {
        let texts = [
            #"{"z":1,"a":[1.0,-0,100000.0,0.25,18446744073709551615,-12e-3,2E+5],"m":{"b":null,"a":true,"c":false}}"#,
            #"{"name":"café ☕ 𝄞","tab":"\"q\" \\ \n\t\u0001"}"#,
            #"[]"#,
            #"{}"#,
            #""x""#,
            #"null"#,
        ]
        for text in texts {
            XCTAssertEqual(String(decoding: try Self.parse(text).bytes, as: UTF8.self), text)
        }
    }

    /// Escapes JSON needs no more of come back as the characters they stand for; whitespace between tokens goes.
    func testEscapesAndSpacesAreReadForWhatTheyMean() throws {
        let value = try Self.parse(" { \"a\" : [ \"\\u00e9\\/\\ud834\\udd1e\" , 1 ] } \n")
        XCTAssertEqual(String(decoding: value.bytes, as: UTF8.self), #"{"a":["é/𝄞",1]}"#)
        XCTAssertEqual(value["a"], .array([.string("é/𝄞"), .number("1")]))
    }

    func testWhatIsntJSONDoesntRead() {
        let texts = [
            "", "{", #"{"a"}"#, #"{"a":1,}"#, "[1,]", "[1 2]", "01", "1.", ".5", "-", "1e", "+1", "tru", "nul",
            #""a"#, "\"a\u{01}\"", #""\x""#, #""\u12""#, #""\ud834""#, #""\ud834A""#, "{} {}", "1 2",
        ]
        for text in texts {
            XCTAssertThrowsError(try Self.parse(text), text)
        }
        XCTAssertThrowsError(try HerdrCoreJSON(parsing: [0x22, 0xFF, 0x22]), "not UTF-8")
    }

    /// Equal as core compares its values: objects whatever their members' order, numbers by their text.
    func testObjectsAreEqualWhateverTheirOrder() throws {
        XCTAssertEqual(try Self.parse(#"{"a":1,"b":[{"c":2,"d":3}]}"#), try Self.parse(#"{"b":[{"d":3,"c":2}],"a":1}"#))
        XCTAssertNotEqual(try Self.parse(#"{"a":1}"#), try Self.parse(#"{"a":1,"b":2}"#))
        XCTAssertNotEqual(try Self.parse(#"{"a":1}"#), try Self.parse(#"{"a":1.0}"#))
        XCTAssertNotEqual(try Self.parse("[1,2]"), try Self.parse("[2,1]"))
    }

    /// A member set where it stands, or added at the end.
    func testSettingAMemberKeepsTheOrder() throws {
        var value = try Self.parse(#"{"b":1,"a":2}"#)
        value.set("b", to: .string("x"))
        value.set("c", to: .null)
        XCTAssertEqual(String(decoding: value.bytes, as: UTF8.self), #"{"b":"x","a":2,"c":null}"#)
        XCTAssertEqual(value["a"]?.unsignedInteger, 2)
        XCTAssertNil(value["d"])
    }

    private static func parse(_ text: String) throws -> HerdrCoreJSON {
        try HerdrCoreJSON(parsing: Array(text.utf8))
    }
}
