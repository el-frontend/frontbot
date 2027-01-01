import XCTest
@testable import FrontbotCore

final class AgentClientCallTests: XCTestCase {
    func makeClient() throws -> AgentClient {
        let db = try AppDatabase.inMemory()
        let ws = try db.ensureDefaultWorkspace()
        let node = ProcessInfo.processInfo.environment["FRONTBOT_NODE"] ?? "/opt/homebrew/bin/node"
        let script = AgentClientTests.repoRoot.appendingPathComponent("agent/dist/main.js").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: node), "usa FRONTBOT_NODE=$(which node)")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = AgentConfig(nodePath: node, scriptPath: script, apiKey: nil, model: "m", fakeAgent: true)
        return AgentClient(config: config, db: db, files: BrandFiles(paths: AppPaths(root: root)), workspaceId: ws.id)
    }

    func testCallReturnsTheSidecarResult() async throws {
        let client = try makeClient()
        let result = try await client.call("market.snapshot", params: ["network": "testnet", "coin": "BTC", "address": "0x1"])
        XCTAssertEqual(result["price"], 60_000)
        XCTAssertEqual(result["account_value"], 1_000)
        await client.stop()
    }

    func testRemoteErrorsPropagate() async throws {
        let client = try makeClient()
        do {
            _ = try await client.call("market.snapshot", params: ["network": "testnet", "coin": "FALLA"])
            XCTFail("debió fallar")
        } catch let error as AgentClientError {
            XCTAssertEqual(error, .remote("Hyperliquid no responde"))
        }
        await client.stop()
    }

    func testUnknownMethod() async throws {
        let client = try makeClient()
        do {
            _ = try await client.call("no.existe", params: [:], timeout: .seconds(5))
            XCTFail("debió fallar")
        } catch let error as AgentClientError {
            XCTAssertEqual(error, .remote("Método desconocido: no.existe"))
        }
        await client.stop()
    }

    func testResearchReplayAfterRestartCreatesOnePendingPost() async throws {
        let client = try makeClient()
        let request: JSONValue = [
            "run_id": "native-restart", "topic": "HTTP 404", "sources": [], "demo": true,
            "shareBrand": false, "forbiddenPhrases": [], "trace": true,
        ]
        let first = try await client.call("research.run", params: request)
        await client.stop()
        let replay = try await client.call("research.run", params: request)
        await client.stop()
        XCTAssertEqual(first, replay)
        XCTAssertEqual(replay["status"], "pending_review")
        let db = try AppDatabase.inMemory()
        let workspace = try db.ensureDefaultWorkspace()
        let brand = try db.createBrand(workspaceId: workspace.id, name: "Demo", industry: "", networks: [.linkedin])
        for response in [first, replay] {
            _ = try db.createReliabilityDraft(
                runId: XCTUnwrap(response["run_id"]?.stringValue), brandId: brand.id, network: .linkedin,
                body: XCTUnwrap(response["body"]?.stringValue), context: XCTUnwrap(response["context"]),
                forbiddenPhrases: [], result: response
            )
        }
        let posts = try db.posts(brandId: brand.id, status: nil)
        XCTAssertEqual(posts.map(\.status), [.draft])
        XCTAssertEqual(try db.reliability(postId: XCTUnwrap(posts.first?.id))?.history.count, 1)
    }

    func testOnlyResearchResendsTheSameRequestAfterUnexpectedExit() async throws {
        let node = ProcessInfo.processInfo.environment["FRONTBOT_NODE"] ?? "/opt/homebrew/bin/node"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: node), "usa FRONTBOT_NODE=$(which node)")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("restart.mjs")
        try """
        import { existsSync, readFileSync, writeFileSync } from "node:fs";
        import { join } from "node:path";
        import { createInterface } from "node:readline";
        createInterface({ input: process.stdin }).on("line", line => {
          const { id, method, params } = JSON.parse(line);
          const file = join(process.env.FRONTBOT_DATA_DIR, method);
          if (!existsSync(file)) {
            writeFileSync(file, params.run_id);
            process.exit(1);
          }
          const result = readFileSync(file, "utf8") === params.run_id;
          process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\\n");
        });
        """.write(to: script, atomically: true, encoding: .utf8)
        let db = try AppDatabase.inMemory()
        let config = AgentConfig(nodePath: node, scriptPath: script.path, apiKey: nil, model: "m", fakeAgent: true)
        let client = AgentClient(config: config, db: db, files: BrandFiles(paths: AppPaths(root: root)),
                                 workspaceId: try db.ensureDefaultWorkspace().id)
        let params: JSONValue = ["run_id": "resume-me"]
        let replay = try await client.call("research.run", params: params, timeout: .seconds(5))
        XCTAssertEqual(replay, true)
        do {
            _ = try await client.call("other", params: params, timeout: .seconds(5))
            XCTFail("No se debe reenviar otra operación.")
        } catch AgentClientError.remote { }
        await client.stop()
    }

    func testReliabilityDemoFromSidecarThroughNativeApproval() async throws {
        let client = try makeClient()
        let start = try await client.call("reliability.run", params: [
            "runId": "native-demo", "version": 1, "attempt": 1, "topic": "HTTP 404",
            "sources": [], "forbiddenPhrases": [], "shareBrand": false, "demo": true, "trace": true,
        ])
        let body = try XCTUnwrap(start["body"]?.stringValue)
        let context = try XCTUnwrap(start["context"])
        XCTAssertEqual(body, "IANA HTTP status 404: Not Found")
        XCTAssertEqual(start["report"]?["claims"]?.arrayValue?.compactMap { $0["status"]?.stringValue }, ["contradictory", "supported"])
        let spans = try XCTUnwrap(start["trace"]?.arrayValue)
        XCTAssertEqual(Set(spans.compactMap { $0["traceId"]?.stringValue }).count, 1)
        XCTAssertEqual(spans.filter { $0["parentSpanId"] == nil }.count, 1)

        let db = try AppDatabase.inMemory()
        let workspace = try db.ensureDefaultWorkspace()
        let brand = try db.createBrand(workspaceId: workspace.id, name: "Demo", industry: "", networks: [.linkedin])
        let post = try db.createReliabilityDraft(runId: "native-demo", brandId: brand.id, network: .linkedin,
                                                 body: body, context: context, forbiddenPhrases: [], result: start)
        let wrongBody = "IANA HTTP status 404: OK"
        _ = try db.updatePostByUser(id: post.id, body: wrongBody, media: nil, scheduledFor: nil)
        let wrong = try await client.call("reliability.retry", params: [
            "runId": "native-demo", "version": 2, "attempt": 2, "context": context, "body": .string(wrongBody), "forbiddenPhrases": [],
        ])
        try db.saveReliabilityEvaluation(postId: post.id, result: wrong)
        XCTAssertEqual(wrong["report"]?["status"], "needs_review")
        XCTAssertThrowsError(try db.transitionPost(id: post.id, to: .approved, actor: .user))

        _ = try db.updatePostByUser(id: post.id, body: body, media: nil, scheduledFor: nil)
        let corrected = try await client.call("reliability.retry", params: [
            "runId": "native-demo", "version": 3, "attempt": 3, "context": context, "body": .string(body), "forbiddenPhrases": [],
        ])
        try db.saveReliabilityEvaluation(postId: post.id, result: corrected)
        XCTAssertThrowsError(try db.transitionPost(id: post.id, to: .approved, actor: .agent))
        XCTAssertEqual(try db.transitionPost(id: post.id, to: .approved, actor: .user).status, .approved)
        XCTAssertEqual(try db.posts(brandId: brand.id, status: nil).count, 1)
        await client.stop()
    }
}
