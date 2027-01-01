import Foundation

/// Una investigación enviada al sidecar que aún no terminó. Repetir el mismo encargo reutiliza su id y sus
/// capturas, para que el sidecar continúe desde el último checkpoint en vez de empezar otra.
public struct ResearchLaunch: Sendable {
    public let runId: String
    public let brandId: String
    public let payload: JSONValue
    private let network: Network
    private let links: [String]
    private let request: [String: JSONValue]

    public init(brandId: String, network: Network, links: [String], request: [String: JSONValue], sources: [JSONValue],
                runId: String = UUID().uuidString) {
        self.runId = runId
        self.brandId = brandId
        self.network = network
        self.links = links
        self.request = request
        var payload = request
        payload["run_id"] = .string(runId)
        payload["sources"] = .array(sources)
        payload["maxLength"] = .number(Double(PostRules.maxLength(for: network)))
        self.payload = .object(payload)
    }

    public func matches(brandId: String, network: Network, links: [String], request: [String: JSONValue]) -> Bool {
        self.brandId == brandId && self.network == network && self.links == links && self.request == request
    }

    /// Con estos errores, repetir el mismo id volvería a fallar: hay que capturar de nuevo.
    public static func canResume(after error: any Error) -> Bool {
        // El post rechazado ya está guardado en el sidecar: reanudar devolvería el mismo texto.
        if error is ValidationError { return false }
        guard case AgentClientError.remote(let code) = error else { return true }
        return !["reliability_source_unavailable", "research_checkpoint_invalid", "research_run_conflict"].contains(code)
    }
}

extension AppDatabase {
    /// Se registra antes de enviar: una investigación fallida no crea un post, pero sí deja archivos que borrar con la marca.
    public func registerResearch(runId: String, brandId: String) throws {
        try writer.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO researchRun (id, brandId) VALUES (?, ?)", arguments: [runId, brandId])
        }
    }

    public func researchRunIds(brandId: String) throws -> [String] {
        try writer.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM researchRun WHERE brandId = ? ORDER BY id", arguments: [brandId])
        }
    }
}
