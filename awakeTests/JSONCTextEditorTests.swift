import XCTest
@testable import awake

final class JSONCTextEditorTests: XCTestCase {
    func testReplacingKeepsCommentsAndFormatting() throws {
        let text = """
        {
          // Theme chosen by hand.
          "theme": "dark", /* keep */
          "plugin": ["other"],
        }
        """
        let edited = try XCTUnwrap(JSONCTextEditor.applying(
            [("plugin", ["other", "file:///Users/me/awake/"])], to: text
        ))
        XCTAssertEqual(edited, """
        {
          // Theme chosen by hand.
          "theme": "dark", /* keep */
          "plugin": ["other","file:///Users/me/awake/"],
        }
        """)
    }

    func testInsertingIntoObjectWithComments() throws {
        let text = "{\n  // note\n  \"theme\": \"dark\"\n}\n"
        let edited = try XCTUnwrap(JSONCTextEditor.applying([("plugin", ["a"])], to: text))
        XCTAssertEqual(edited, "{\n  \"plugin\": [\"a\"],\n  // note\n  \"theme\": \"dark\"\n}\n")

        let empty = try XCTUnwrap(JSONCTextEditor.applying([("plugin", ["a"])], to: "{}"))
        XCTAssertEqual(empty, "{\n  \"plugin\": [\"a\"]}")
    }

    func testRemovingMembers() throws {
        let text = "{\n  \"a\": 1, // first\n  \"plugin\": [\"x\"]\n}"
        XCTAssertEqual(
            JSONCTextEditor.applying([("plugin", nil)], to: text),
            "{\n  \"a\": 1 // first\n}"
        )
        let withPrecedingComment = "{\n  \"a\": 1,\n  // keep this comment\n  \"plugin\": [\"x\"]\n}"
        XCTAssertEqual(
            JSONCTextEditor.applying([("plugin", nil)], to: withPrecedingComment),
            "{\n  \"a\": 1\n  // keep this comment\n}"
        )
        XCTAssertEqual(
            JSONCTextEditor.applying([("plugin", nil)], to: "{\"a\": 1, \"plugin\": [\"x\"]}"),
            "{\"a\": 1}"
        )
        XCTAssertEqual(
            JSONCTextEditor.applying([("a", nil)], to: text),
            "{\n   // first\n  \"plugin\": [\"x\"]\n}"
        )
        XCTAssertEqual(JSONCTextEditor.applying([("missing", nil)], to: text), text)
    }

    func testOpenCodeCRLFCommentsAndTrailingCommasSurvivePluginEdits() throws {
        let input = "{\r\n  // keep\r\n  \"theme\": \"dark\", // last\r\n}\r\n"
        let linked = try XCTUnwrap(JSONCTextEditor.applying([("plugin", ["a"])], to: input))
        XCTAssertFalse(linked.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        let json = Data(HookIntegrationManager.stripJSONC(linked).utf8)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(parsed["theme"] as? String, "dark")
        XCTAssertEqual(parsed["plugin"] as? [String], ["a"])
        let removed = try XCTUnwrap(JSONCTextEditor.applying([("plugin", nil)], to: linked))
        XCTAssertTrue(removed.contains("// keep\r\n"))
        XCTAssertTrue(removed.contains("// last\r\n"))
    }

    func testNestedKeysAndStringsAreNotMatched() throws {
        let text = "{\"nested\": {\"plugin\": [1]}, \"s\": \"{\\\"plugin\\\": //\"}"
        let edited = try XCTUnwrap(JSONCTextEditor.applying([("plugin", [2])], to: text))
        XCTAssertEqual(edited, "{\n  \"plugin\": [2],\"nested\": {\"plugin\": [1]}, \"s\": \"{\\\"plugin\\\": //\"}")
    }

    func testRejectsNonObjects() {
        XCTAssertNil(JSONCTextEditor.applying([("plugin", ["a"])], to: "[1, 2]"))
        XCTAssertNil(JSONCTextEditor.applying([("plugin", ["a"])], to: "{\"a\": "))
        XCTAssertNil(JSONCTextEditor.applying([("plugin", ["a"])], to: "{\"a\": 1} trailing"))
    }
}
