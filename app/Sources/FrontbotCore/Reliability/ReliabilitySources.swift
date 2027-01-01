import Foundation

public struct ReliabilitySources: Sendable {
    private let downloader: any DatasetDownloader

    public init(downloader: any DatasetDownloader = URLSessionDatasetDownloader(resourceTimeout: 10)) {
        self.downloader = downloader
    }

    public func capture(_ links: [String], trace: Bool = false) async throws -> [JSONValue] {
        let unique = links.enumerated().filter { index, link in links.firstIndex(of: link) == index }.map(\.element)
        guard (1...3).contains(unique.count) else {
            throw ValidationError(String(localized: "Indica de una a tres fuentes públicas."))
        }
        let urls = try unique.map { raw in
            guard let url = URL(string: raw), url.scheme?.lowercased() == "https",
                  let host = url.host, !PublicHost.isLocalLiteral(host),
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                throw ValidationError(String(localized: "Usa enlaces HTTPS públicos sin credenciales, parámetros ni fragmentos."))
            }
            return url
        }
        var snapshots: [JSONValue] = []
        for (index, url) in urls.enumerated() {
            let id = "source-\(index + 1)"
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("frontbot-evidence-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: file) }
            let startedAt = Date().timeIntervalSince1970 * 1000
            var snapshot: [String: JSONValue] = ["id": .string(id), "url": .string(url.absoluteString), "status": "unavailable"]
            do {
                try await downloader.download(url, to: file, maxBytes: 32_768)
                let text = try String(contentsOf: file, encoding: .utf8)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ValidationError(String(localized: "La fuente no contiene texto UTF-8."))
                }
                snapshot["status"] = "retrieved"
                snapshot["text"] = .string(text)
                snapshot["capturedAt"] = .number(Date().timeIntervalSince1970 * 1000)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
            if trace {
                snapshot["capture"] = ["startedAt": .number(startedAt), "finishedAt": .number(Date().timeIntervalSince1970 * 1000)]
            }
            snapshots.append(.object(snapshot))
        }
        return snapshots
    }
}
