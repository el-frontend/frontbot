import CryptoKit
import Foundation

public struct AppPaths: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    /// FRONTBOT_DATA_DIR usa otra carpeta de datos (p. ej. un perfil de demo para capturas).
    public static func standard() -> AppPaths {
        if let dir = ProcessInfo.processInfo.environment["FRONTBOT_DATA_DIR"], !dir.isEmpty {
            return AppPaths(root: URL(fileURLWithPath: dir, isDirectory: true))
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return AppPaths(root: support.appendingPathComponent("Frontbot", isDirectory: true))
    }

    public var skillsDir: URL { root.appendingPathComponent("skills", isDirectory: true) }
    public func skillDir(_ name: String) -> URL { skillsDir.appendingPathComponent(name, isDirectory: true) }
    public var skillsVersionsDir: URL { skillsDir.appendingPathComponent(".versions", isDirectory: true) }
    public func skillVersionsDir(_ name: String) -> URL { skillsVersionsDir.appendingPathComponent(name, isDirectory: true) }
    public var labsDir: URL { root.appendingPathComponent("labs", isDirectory: true) }
    public func labDir(_ agentId: String) -> URL { labsDir.appendingPathComponent(agentId, isDirectory: true) }
    public func labTopicDir(_ agentId: String, _ topicId: String) -> URL {
        labDir(agentId).appendingPathComponent("topics", isDirectory: true).appendingPathComponent(topicId, isDirectory: true)
    }
    public func labSharedDir(_ agentId: String) -> URL { labDir(agentId).appendingPathComponent("shared", isDirectory: true) }
    public var datasetsDir: URL { root.appendingPathComponent("datasets", isDirectory: true) }
    public func datasetDir(_ name: String) -> URL { datasetsDir.appendingPathComponent(name, isDirectory: true) }
    public var labVenvPython: URL { labsDir.appendingPathComponent(".venv/bin/python3") }
    public var database: URL { root.appendingPathComponent("frontbot.sqlite") }
    /// Metadata local de un post (JSON abierto: métricas y lo que venga después).
    public func postMetadata(_ postId: String) -> URL { root.appendingPathComponent("posts/\(postId)/metadata.json") }
    public func brandDir(_ brandId: String) -> URL { root.appendingPathComponent("brands/\(brandId)", isDirectory: true) }
    public func assetsDir(_ brandId: String) -> URL { brandDir(brandId).appendingPathComponent("assets", isDirectory: true) }
    public func guide(_ brandId: String) -> URL { brandDir(brandId).appendingPathComponent("guide.md") }
    /// Versiones anteriores de la guía (las últimas `BrandFiles.guideHistoryLimit`), para deshacer escrituras.
    public func guideHistoryDir(_ brandId: String) -> URL { brandDir(brandId).appendingPathComponent("guide-history", isDirectory: true) }
    public func ideaReport(_ ideaId: String) -> URL { root.appendingPathComponent("ideas/\(ideaId).md") }
    /// Resultados de una investigación. El sidecar nombra el archivo con el SHA-256 del id (`ResearchStore`).
    public func researchEffects(_ runId: String) -> URL {
        let name = SHA256.hash(data: Data(runId.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent("research/effects/\(name).sqlite")
    }
    public func runLog(_ runId: String) -> URL { root.appendingPathComponent("runs/\(runId).log") }
}
