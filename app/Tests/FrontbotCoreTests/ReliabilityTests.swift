import Foundation
import XCTest
@testable import FrontbotCore

final class ReliabilityTests: XCTestCase {
    func testSourcesKeepOnlyEligiblePublicTextAndMarkUnavailableDownloads() async throws {
        struct Downloader: DatasetDownloader {
            func download(_ url: URL, to file: URL, maxBytes: Int) async throws {
                guard url.lastPathComponent == "source.txt" else { throw CocoaError(.fileReadNoSuchFile) }
                try Data("Source text".utf8).write(to: file)
            }
        }
        let sources = ReliabilitySources(downloader: Downloader())
        let snapshots = try await sources.capture(["https://example.com/source.txt", "https://example.com/missing.txt"], trace: true)
        XCTAssertEqual(snapshots.map { $0["status"] }, ["retrieved", "unavailable"])
        XCTAssertEqual(snapshots.first?["text"], "Source text")
        XCTAssertNotNil(snapshots.first?["capture"]?["startedAt"])
        XCTAssertNil(snapshots.last?["text"])
        do {
            _ = try await sources.capture(["https://person:secret@example.com/source.txt"])
            XCTFail("La fuente con credenciales debió rechazarse.")
        } catch let error as ValidationError {
            XCTAssertFalse(error.message.contains("secret"))
        }
    }

    func testEditedTextRequiresEvaluationEvenWhenRevertedAndLateResponseCannotApprove() throws {
        let db = try AppDatabase.inMemory()
        let workspace = try db.ensureDefaultWorkspace()
        let brand = try db.createBrand(workspaceId: workspace.id, name: "Demo", industry: "", networks: [.linkedin])
        let draft = try db.createReliabilityDraft(
            runId: "run", brandId: brand.id, network: .linkedin, body: "Verified",
            context: [:], forbiddenPhrases: [], result: evaluation(version: 1, attempt: 1)
        )
        let duplicate = try db.createReliabilityDraft(
            runId: "run", brandId: brand.id, network: .linkedin, body: "Verified",
            context: [:], forbiddenPhrases: [], result: evaluation(version: 1, attempt: 1)
        )
        XCTAssertEqual(duplicate.id, draft.id)
        XCTAssertEqual(try db.posts(brandId: brand.id, status: .draft).count, 1)
        _ = try db.transitionPost(id: draft.id, to: .approved, actor: .user)

        let edited = try db.updatePostByUser(id: draft.id, body: "Edited", media: nil, scheduledFor: nil)
        XCTAssertEqual(edited.status, .draft)
        _ = try db.updateDraft(id: draft.id, body: "Verified", media: nil, scheduledFor: nil)
        XCTAssertEqual(try db.reliability(postId: draft.id)?.run.version, 3)
        XCTAssertThrowsError(try db.transitionPost(id: draft.id, to: .approved, actor: .user))
        XCTAssertThrowsError(try db.saveReliabilityEvaluation(postId: draft.id, result: evaluation(version: 1, attempt: 2)))
        try db.saveReliabilityEvaluation(postId: draft.id, result: evaluation(version: 3, attempt: 2))
        XCTAssertEqual(try db.transitionPost(id: draft.id, to: .approved, actor: .user).status, .approved)
        XCTAssertEqual(try db.reliability(postId: draft.id)?.history.map(\.version), [3, 1])
    }

    func testNeedsReviewDeniesApprovalUntilAUserRetriesSuccessfully() throws {
        let db = try AppDatabase.inMemory()
        let workspace = try db.ensureDefaultWorkspace()
        let brand = try db.createBrand(workspaceId: workspace.id, name: "Demo", industry: "", networks: [.linkedin])
        let draft = try db.createReliabilityDraft(
            runId: "run", brandId: brand.id, network: .linkedin, body: "Research",
            context: [:], forbiddenPhrases: [], result: evaluation(version: 1, attempt: 1, status: "needs_review")
        )
        XCTAssertThrowsError(try db.transitionPost(id: draft.id, to: .approved, actor: .user))
        try db.saveReliabilityEvaluation(postId: draft.id, result: evaluation(version: 1, attempt: 2))
        XCTAssertThrowsError(try db.saveReliabilityEvaluation(postId: draft.id, result: evaluation(version: 1, attempt: 2)))
        XCTAssertEqual(try db.transitionPost(id: draft.id, to: .approved, actor: .user).status, .approved)
    }

    func testSavedVerdictsCoverOnlyCurrentLinesAndPreferTheLatest() throws {
        let db = try AppDatabase.inMemory()
        let workspace = try db.ensureDefaultWorkspace()
        let brand = try db.createBrand(workspaceId: workspace.id, name: "Demo", industry: "", networks: [.linkedin])
        func claim(_ text: String, _ check: JSONValue) -> JSONValue {
            ["text": .string(text), "evidence": [["citation": ["sourceId": "a", "excerpt": "E"], "check": check]]]
        }
        func result(_ attempt: Int, _ claims: [JSONValue]) -> JSONValue {
            ["report": ["runId": "run", "draftVersion": 1, "attempt": .number(Double(attempt)), "status": "passed", "claims": .array(claims)]]
        }
        let supported: JSONValue = ["mode": "semantic", "verdict": "supported", "quote": "E", "durationMs": 1]
        let draft = try db.createReliabilityDraft(
            runId: "run", brandId: brand.id, network: .linkedin, body: "One\n\nTwo ", context: [:], forbiddenPhrases: [],
            result: result(1, [claim("One", supported), claim("Two", supported), claim("Gone", supported)])
        )
        try db.saveReliabilityEvaluation(postId: draft.id, result: result(2, [
            claim("One", ["mode": "semantic", "verdict": "unsupported", "durationMs": 1]),
            claim("Two", ["mode": "unavailable", "reason": "semantic_unavailable", "durationMs": 0]),
        ]))
        XCTAssertEqual(try XCTUnwrap(db.reliability(postId: draft.id)).savedVerdicts, [
            ["claim": "One", "excerpt": "E", "verdict": "unsupported"],
            ["claim": "Two", "excerpt": "E", "verdict": "supported", "quote": "E"],
        ])
    }

    func testRepeatingTheSameResearchKeepsItsIdAndCaptures() {
        let request: [String: JSONValue] = ["topic": "T"]
        let launch = ResearchLaunch(brandId: "b", network: .instagram, links: ["l"], request: request, sources: ["s"], runId: "run")
        XCTAssertEqual(launch.payload, ["topic": "T", "run_id": "run", "sources": ["s"], "maxLength": 2200])
        XCTAssertTrue(launch.matches(brandId: "b", network: .instagram, links: ["l"], request: request))
        XCTAssertFalse(launch.matches(brandId: "b", network: .linkedin, links: ["l"], request: request))
        XCTAssertFalse(launch.matches(brandId: "b", network: .instagram, links: ["l"], request: ["topic": "Other"]))
        XCTAssertTrue(ResearchLaunch.canResume(after: AgentClientError.remote("reliability_execution_failed")))
        XCTAssertFalse(ResearchLaunch.canResume(after: AgentClientError.remote("reliability_source_unavailable")))
        XCTAssertFalse(ResearchLaunch.canResume(after: ValidationError("Demasiados hashtags")))
    }

    func testDeletingABrandFindsAndRemovesItsResearchFiles() throws {
        let db = try AppDatabase.inMemory()
        let workspace = try db.ensureDefaultWorkspace()
        let brand = try db.createBrand(workspaceId: workspace.id, name: "Demo", industry: "", networks: [.linkedin])
        let other = try db.createBrand(workspaceId: workspace.id, name: "Other", industry: "", networks: [.linkedin])
        for (run, id) in [("archive", brand.id), ("archive", brand.id), ("kept", other.id)] { try db.registerResearch(runId: run, brandId: id) }
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let file = paths.researchEffects("archive")
        XCTAssertEqual(file.lastPathComponent, "0eb3e36bfb24dcd9bb1d1bece1531216b59539a8fde17ee80224af0653c92aa3.sqlite")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let journal = file.path + "-journal"
        for path in [file.path, journal, paths.researchEffects("kept").path] { try Data("x".utf8).write(to: URL(fileURLWithPath: path)) }

        let ids = try db.researchRunIds(brandId: brand.id)
        XCTAssertEqual(ids, ["archive"])
        try db.deleteBrand(id: brand.id)
        try BrandFiles(paths: paths).deleteResearch(runIds: ids)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.researchEffects("kept").path))
        XCTAssertEqual(try db.researchRunIds(brandId: brand.id), [])
    }

    private func evaluation(version: Int, attempt: Int, status: String = "passed") -> JSONValue {
        ["report": ["runId": "run", "draftVersion": .number(Double(version)),
                    "attempt": .number(Double(attempt)), "status": .string(status)], "trace": []]
    }
}
