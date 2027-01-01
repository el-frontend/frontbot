import Foundation
import GRDB

public struct ReliabilityRun: Codable, FetchableRecord, PersistableRecord, Sendable {
    public let id: String
    public let postId: String
    public var version: Int
    let contextJSON: String
    let rulesJSON: String

    public func evaluationInputs() throws -> (context: JSONValue, forbiddenPhrases: [String]) {
        let decoder = JSONDecoder()
        return (try decoder.decode(JSONValue.self, from: Data(contextJSON.utf8)),
                try decoder.decode([String].self, from: Data(rulesJSON.utf8)))
    }

    static func forPost(_ id: String, in db: Database) throws -> ReliabilityRun? {
        try filter(Column("postId") == id).fetchOne(db)
    }
}

public struct ReliabilityEvaluation: Codable, FetchableRecord, PersistableRecord, Sendable, Identifiable {
    public let runId: String
    public let attempt: Int
    public let version: Int
    public let status: String
    let resultJSON: String

    public var id: Int { attempt }
    public var result: JSONValue? {
        try? JSONDecoder().decode(JSONValue.self, from: Data(resultJSON.utf8))
    }

    static func history(_ run: ReliabilityRun) -> QueryInterfaceRequest<ReliabilityEvaluation> {
        filter(Column("runId") == run.id).order(Column("attempt").desc)
    }

    static func canApprove(_ run: ReliabilityRun, in db: Database) throws -> Bool {
        guard let latest = try history(run).fetchOne(db) else { return false }
        return latest.version == run.version && latest.status == "passed"
    }
}

public struct ReliabilityDetail: Sendable {
    public let run: ReliabilityRun
    public let post: Post
    public let history: [ReliabilityEvaluation]
    public var current: ReliabilityEvaluation? { history.first.flatMap { $0.version == run.version ? $0 : nil } }

    /// Veredictos del juez para las líneas del texto actual, del más reciente al más antiguo.
    /// Permiten reevaluar sin enviar de nuevo lo que no cambió.
    public var savedVerdicts: [JSONValue] {
        let lines = Set(post.body.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) })
        var verdicts: [JSONValue] = []
        for claim in history.flatMap({ $0.result?["report"]?["claims"]?.arrayValue ?? [] }) {
            guard let text = claim["text"]?.stringValue, lines.contains(text) else { continue }
            for evidence in claim["evidence"]?.arrayValue ?? [] {
                guard let check = evidence["check"], check["mode"]?.stringValue == "semantic",
                      let verdict = check["verdict"], let excerpt = evidence["citation"]?["excerpt"],
                      !verdicts.contains(where: { $0["claim"]?.stringValue == text && $0["excerpt"] == excerpt }) else { continue }
                var saved: [String: JSONValue] = ["claim": .string(text), "excerpt": excerpt, "verdict": verdict]
                if let quote = check["quote"] { saved["quote"] = quote }
                verdicts.append(.object(saved))
            }
        }
        return Array(verdicts.prefix(100))
    }
}

extension AppDatabase {
    public func createReliabilityDraft(runId: String, brandId: String, network: Network, body: String,
                                       context: JSONValue, forbiddenPhrases: [String], result: JSONValue) throws -> Post {
        let encoder = JSONEncoder()
        let contextJSON = String(decoding: try encoder.encode(context), as: UTF8.self)
        let rulesJSON = String(decoding: try encoder.encode(forbiddenPhrases), as: UTF8.self)
        return try writer.write { db in
            if let existing = try ReliabilityRun.fetchOne(db, key: runId),
               let post = try Post.fetchOne(db, key: existing.postId) { return post }
            guard let brand = try Brand.fetchOne(db, key: brandId) else {
                throw ValidationError(String(localized: "La marca ya no existe."))
            }
            let post = try Self.newDraft(brand: brand, network: network, body: body, scheduledFor: nil)
            let run = ReliabilityRun(id: runId, postId: post.id, version: 1, contextJSON: contextJSON, rulesJSON: rulesJSON)
            try post.insert(db)
            try run.insert(db)
            try Self.reliabilityEvaluation(result, run: run, nextAttempt: 1).insert(db)
            return post
        }
    }

    public func reliability(postId: String) throws -> ReliabilityDetail? {
        try writer.read { db in
            guard let run = try ReliabilityRun.forPost(postId, in: db), let post = try Post.fetchOne(db, key: postId) else { return nil }
            return try ReliabilityDetail(run: run, post: post, history: ReliabilityEvaluation.history(run).fetchAll(db))
        }
    }

    public func saveReliabilityEvaluation(postId: String, result: JSONValue) throws {
        try writer.write { db in
            guard let run = try ReliabilityRun.forPost(postId, in: db),
                  try Post.fetchOne(db, key: postId)?.status == .draft else {
                throw ValidationError(String(localized: "El borrador ya no está disponible para evaluar."))
            }
            let last = try ReliabilityEvaluation.history(run).fetchOne(db)?.attempt ?? 0
            try Self.reliabilityEvaluation(result, run: run, nextAttempt: last + 1).insert(db)
        }
    }

    private static func reliabilityEvaluation(_ result: JSONValue, run: ReliabilityRun, nextAttempt: Int) throws -> ReliabilityEvaluation {
        let report = result["report"]
        guard report?["runId"]?.stringValue == run.id,
              report?["draftVersion"]?.doubleValue == Double(run.version),
              report?["attempt"]?.doubleValue == Double(nextAttempt),
              let status = report?["status"]?.stringValue,
              ["passed", "needs_review", "unavailable", "failed"].contains(status) else {
            throw ValidationError(String(localized: "El resultado de evaluación ya no corresponde a esta versión."))
        }
        let json = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        return ReliabilityEvaluation(runId: run.id, attempt: nextAttempt, version: run.version, status: status, resultJSON: json)
    }
}
