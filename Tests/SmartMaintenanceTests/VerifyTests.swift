import XCTest
@testable import SmartMaintenance

/// The shared vectors in sdk/testvectors were signed by the same code as the server (make.mjs).
final class VerifyTests: XCTestCase {
    static func vectors() throws -> JSON {
        // testvectors/ in the SDK's own repo, sdk/testvectors in QosriStudio's
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let url = ["../../testvectors/commands.json", "../../../testvectors/commands.json"]
            .map { here.appendingPathComponent($0).standardized }
            .first { FileManager.default.fileExists(atPath: $0.path) }!
        return try JSON.parse(try Data(contentsOf: url))
    }

    func testEveryVectorGetsTheExpectedAnswer() throws {
        let v = try VerifyTests.vectors()
        let verifier = SmVerifier()
        verifier.load(v["keys"]!.array!)
        let inst = v["installationId"]!.string!
        for c in v["cases"]!.array! {
            let name = c["name"]!.string!
            let r = verifier.check(c["command"]!.object!, installationId: inst)
            if c["ok"]?.bool == true {
                XCTAssertTrue(r.ok, "\(name): \(r.reason ?? "")")
                XCTAssertEqual(JSON.object(r.params), c["params"]!, name)
            } else {
                XCTAssertFalse(r.ok, "\(name) should fail")
                XCTAssertEqual(r.reason, c["reason"]?.string, name)
            }
        }
    }

    func testJsonWritesWhatJavaScriptWrites() throws {
        XCTAssertEqual(JSON(["a/b", "q\"t", "back\\slash", "nl\n tab\t", "\u{01}", "ünï", "\u{2028}", nil, 5, true] as [Any?]).stringify(),
                       "[\"a/b\",\"q\\\"t\",\"back\\\\slash\",\"nl\\n tab\\t\",\"\\u0001\",\"ünï\",\"\u{2028}\",null,5,true]")
        XCTAssertEqual(JSON(["x": 1, "y": [1.5, "z"] as [Any]] as [String: Any]).stringify(), "{\"x\":1,\"y\":[1.5,\"z\"]}")
        XCTAssertEqual(try JSON.parse("{ \"s\" : \"\\u00e9\\/\\u0001\\ud83d\\ude00\" }"), .object(["s": .string("é/\u{01}😀")]))
        XCTAssertEqual(try JSON.parse("-12"), .int(-12))
        XCTAssertEqual(try JSON.parse("1e3"), .double(1000))
        XCTAssertEqual(JSON(true), .bool(true))
        XCTAssertEqual(JSON(1), .int(1))
    }
}
