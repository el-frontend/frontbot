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

    private func evaluation(version: Int, attempt: Int, status: String = "passed") -> JSONValue {
        ["report": ["runId": "run", "draftVersion": .number(Double(version)),
                    "attempt": .number(Double(attempt)), "status": .string(status)], "trace": []]
    }
}
