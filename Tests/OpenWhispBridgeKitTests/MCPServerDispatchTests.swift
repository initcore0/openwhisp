import XCTest
@testable import OpenWhispBridgeKit
@testable import OpenWhispCore

/// The pure control-plane routing (`initialize` / `ping` / `tools/list` /
/// notifications / unknown methods) resolved by `controlResponse`.
final class MCPServerDispatchTests: XCTestCase {

    private func message(_ json: String) throws -> MCPWire.IncomingMessage {
        try JSONDecoder().decode(MCPWire.IncomingMessage.self, from: Data(json.utf8))
    }

    func testInitializeEchoesProtocolVersion() throws {
        let server = MCPServer()
        let m = try message(#"{"id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"claude-code"}}}"#)
        guard case .result(let id, let value) = server.controlResponse(for: m) else {
            return XCTFail("expected result")
        }
        XCTAssertEqual(id, .number(1))
        XCTAssertEqual(value["protocolVersion"]?.stringValue, "2025-06-18")
        XCTAssertEqual(value["serverInfo"]?["name"]?.stringValue, "openwhisp")
    }

    func testInitializeFallsBackWhenNoVersion() throws {
        let server = MCPServer()
        let m = try message(#"{"id":1,"method":"initialize","params":{}}"#)
        guard case .result(_, let value) = server.controlResponse(for: m) else {
            return XCTFail("expected result")
        }
        XCTAssertEqual(value["protocolVersion"]?.stringValue, "2025-06-18")
    }

    func testPingReturnsEmptyObject() throws {
        let m = try message(#"{"id":"p","method":"ping"}"#)
        guard case .result(let id, let value) = MCPServer().controlResponse(for: m) else {
            return XCTFail("expected result")
        }
        XCTAssertEqual(id, .string("p"))
        XCTAssertEqual(value, .object([:]))
    }

    func testToolsListReturnsAllTools() throws {
        let m = try message(#"{"id":1,"method":"tools/list"}"#)
        guard case .result(_, let value) = MCPServer().controlResponse(for: m),
              case .array(let tools)? = value["tools"] else {
            return XCTFail("expected tools array")
        }
        XCTAssertEqual(tools.count, 9)
        let names = tools.compactMap { $0["name"]?.stringValue }
        XCTAssertEqual(Set(names),
                       ["openwhisp_dictate", "openwhisp_refine", "openwhisp_history", "openwhisp_transcribe_file",
                        "openwhisp_vocabulary_list", "openwhisp_vocabulary_add_term",
                        "openwhisp_vocabulary_remove_term", "openwhisp_vocabulary_replace",
                        "openwhisp_vocabulary_unreplace"])
    }

    func testVocabularyToolsRequireTheirFields() throws {
        let m = try message(#"{"id":1,"method":"tools/list"}"#)
        guard case .result(_, let value) = MCPServer().controlResponse(for: m),
              case .array(let tools)? = value["tools"] else {
            return XCTFail("expected tools array")
        }
        func required(_ name: String) -> [String]? {
            guard case .array(let r)? = tools.first(where: { $0["name"]?.stringValue == name })?["inputSchema"]?["required"]
            else { return nil }
            return r.compactMap { $0.stringValue }
        }
        XCTAssertEqual(required("openwhisp_vocabulary_add_term"), ["term"])
        XCTAssertEqual(required("openwhisp_vocabulary_remove_term"), ["term"])
        XCTAssertEqual(required("openwhisp_vocabulary_replace"), ["from", "to"])
        XCTAssertEqual(required("openwhisp_vocabulary_unreplace"), ["from"])
        XCTAssertNil(required("openwhisp_vocabulary_list"))
    }

    func testTranscribeFileToolSchema() throws {
        let m = try message(#"{"id":1,"method":"tools/list"}"#)
        guard case .result(_, let value) = MCPServer().controlResponse(for: m),
              case .array(let tools)? = value["tools"] else {
            return XCTFail("expected tools array")
        }
        let tool = tools.first { $0["name"]?.stringValue == "openwhisp_transcribe_file" }
        let props = tool?["inputSchema"]?["properties"]
        XCTAssertEqual(props?["path"]?["type"]?.stringValue, "string")
        XCTAssertEqual(props?["language"]?["type"]?.stringValue, "string")
        guard case .array(let required)? = tool?["inputSchema"]?["required"] else {
            return XCTFail("expected required array")
        }
        XCTAssertEqual(required.compactMap { $0.stringValue }, ["path"])
    }

    func testDictateToolAdvertisesAutoSubmit() throws {
        // MAK-76: the dictate tool schema exposes the optional autoSubmit boolean so
        // clients (Claude Code /voice) can turn off immediate return.
        let m = try message(#"{"id":1,"method":"tools/list"}"#)
        guard case .result(_, let value) = MCPServer().controlResponse(for: m),
              case .array(let tools)? = value["tools"] else {
            return XCTFail("expected tools array")
        }
        let dictate = tools.first { $0["name"]?.stringValue == "openwhisp_dictate" }
        let props = dictate?["inputSchema"]?["properties"]
        XCTAssertEqual(props?["autoSubmit"]?["type"]?.stringValue, "boolean")
    }

    func testNotificationYieldsNoReply() throws {
        let m = try message(#"{"method":"notifications/initialized"}"#)
        XCTAssertEqual(MCPServer().controlResponse(for: m), .none)
    }

    func testUnknownMethodWithIdIsMethodNotFound() throws {
        let m = try message(#"{"id":9,"method":"frobnicate"}"#)
        guard case .error(let id, let code, _) = MCPServer().controlResponse(for: m) else {
            return XCTFail("expected error")
        }
        XCTAssertEqual(id, .number(9))
        XCTAssertEqual(code, BridgeWire.ErrorObject.methodNotFound)
    }

    func testUnknownNotificationIsSilentlyIgnored() throws {
        // No id ⇒ a notification ⇒ no error frame even for an unknown method.
        let m = try message(#"{"method":"frobnicate"}"#)
        XCTAssertEqual(MCPServer().controlResponse(for: m), .none)
    }
}
