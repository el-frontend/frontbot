import Foundation

public struct AgentConfig: Sendable {
    public static let defaultModel = "claude-sonnet-5-5"
    public var nodePath: String
    public var scriptPath: String
    public var apiKey: String?
    public var openAIAPIKey: String?
    public var model: String
    public var fakeAgent: Bool

    public init(nodePath: String, scriptPath: String, apiKey: String?, openAIAPIKey: String? = nil,
                model: String, fakeAgent: Bool) {
        self.nodePath = nodePath; self.scriptPath = scriptPath; self.apiKey = apiKey
        self.openAIAPIKey = openAIAPIKey
        self.model = model; self.fakeAgent = fakeAgent
    }
}

/// Modelos que se pueden elegir en la app.
public enum AgentModel {
    public static var all: [(id: String, label: String)] {
        [
            (AgentConfig.defaultModel, String(localized: "Sonnet 5.5 · día a día")),
            ("claude-opus-5-5", String(localized: "Opus 5.5 · investigación a fondo")),
            ("claude-haiku-4-5-20251001", String(localized: "Haiku 4.5 · rápido y barato")),
        ]
    }

    /// El guardado si sigue en el catálogo; si no, el de por defecto.
    public static func resolve(_ stored: String?) -> String {
        all.contains { $0.id == stored } ? stored! : AgentConfig.defaultModel
    }

    /// "claude-sonnet-5-5" → "sonnet-5.5"; "claude-haiku-4-5-20251001" → "haiku-4.5".
    public static func shortName(_ id: String) -> String {
        guard id.hasPrefix("claude-") else { return id }
        let parts = id.replacingOccurrences(of: "claude-", with: "").split(separator: "-")
        guard parts.count >= 3 else { return id }
        return "\(parts[0])-\(parts[1]).\(parts[2])"
    }
}

/// Hay otro run vivo y se pidió arrancar solo sin ninguno (lecturas automáticas: comparten Chrome).
public struct AgentBusyError: Error, Equatable, Sendable {}

public enum AgentUpdate: Sendable, Equatable {
    case event(runId: String, type: String, text: String)
    /// Cambió alguna propuesta de trade (nueva, enviada automáticamente, fallida…).
    case tradesChanged(TradeProposal)
    /// Una tarea programada pidió avisar al usuario (`notify_user`).
    case notify(runId: String, title: String, message: String)
    case finished(AgentRun)
    /// Un run creó una imagen (`images_render_html` / `images_generate`) y ya está en los assets de la marca.
    case imageCreated(runId: String, assetId: String)
    /// Una herramienta de imagen falló (OpenAI, render, cupo). El agente puede terminar bien igual.
    case imageFailed(runId: String, message: String)
    /// Un run de métricas guardó su lectura en la metadata del post.
    case metricsRecorded(runId: String, postId: String)
    /// Un run de métricas no encontró Chrome: no guardó nada (la automática se pospone).
    case metricsUnavailable(runId: String)
    /// El run se canceló: la app debe cerrar la hoja de aprobación pendiente y responder que no.
    case workdirApprovalCancelled(runId: String)
}

/// Acción de la carpeta de trabajo que el sidecar pide aprobar (escribir fuera de la carpeta o un comando sin sandbox).
public struct WorkdirApproval: Equatable, Sendable {
    public enum Kind: String, Sendable { case write, unsandboxed }
    public var runId: String
    public var kind: Kind
    public var tool: String?
    public var path: String?
    public var content: String?
    public var oldString: String?
    public var newString: String?
    public var command: String?
}

public enum AgentClientError: Error, Equatable, LocalizedError {
    case restartLimit
    case launchFailed(String)
    case remote(String)
    case timeout

    public var errorDescription: String? {
        switch self {
        case .restartLimit: String(localized: "El agente se reinició demasiadas veces. Revisa los logs y vuelve a intentar en un minuto.")
        case .launchFailed(let why): String(localized: "No se pudo iniciar el agente: \(why)")
        case .remote(let why): why
        case .timeout: String(localized: "El agente no respondió a tiempo.")
        }
    }
}

/// Arranca y vigila el sidecar `frontbot-agent`, le envía runs y atiende sus llamadas `tool.*`.
public actor AgentClient {
    private var config: AgentConfig
    private let db: AppDatabase
    private let files: BrandFiles
    private let tools: ToolHandler
    private let imageImports: ImageImportTool
    private let imageCreate: ImageCreateTool
    private let metricsTool: MetricsTool
    private let workspaceId: String

    private var process: Process?
    private var stdin: FileHandle?
    private var framer = LineFramer()
    private var nextId = 1
    private var generation = 0
    private var activeRuns: Set<String> = []
    /// Aprobaciones interactivas asociadas a cada run para cancelarlas junto con él.
    private var toolApprovalTasks: [String: [UUID: Task<Void, Never>]] = [:]
    /// Runs de tareas programadas: nadie puede aprobar nada en ellos.
    private var unattendedRuns: Set<String> = []
    /// Runs de sesiones de estudio. Un fallo o un `agent.done` cierran la sesión una sola vez.
    private struct StudyRun {
        var sessionId: String
        /// Se cobra entero si el run acaba sin que el sidecar cuente lo gastado (caída, cancelación forzada).
        var budgetTokens: Int
        /// "Detener" del usuario: su final cuenta como `cut`, no como fallo.
        var cancelledByUser = false
    }
    private var studyRuns: [String: StudyRun] = [:]
    private var launches: [Date] = []
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var subscribers: [UUID: AsyncStream<AgentUpdate>.Continuation] = [:]

    private let cancelGrace: Duration
    /// La app muestra la petición y devuelve si el usuario permite el script (sin respuesta = denegado).
    private var scriptApprover: (@Sendable (ScriptRequest) async -> Bool)?
    static let scriptApprovalTimeout: Duration = .seconds(120)

    public func setScriptApprover(_ approver: @escaping @Sendable (ScriptRequest) async -> Bool) { scriptApprover = approver }

    /// Igual que los scripts: cada escritura de archivo la aprueba el usuario (sin respuesta = denegada).
    private var fileWriteApprover: (@Sendable (FileWriteRequest) async -> Bool)?
    public func setFileWriteApprover(_ approver: @escaping @Sendable (FileWriteRequest) async -> Bool) { fileWriteApprover = approver }

    /// Aprobación de acciones de la carpeta de trabajo. Sin plazo: el run espera la respuesta o su cancelación.
    private var workdirApprover: (@Sendable (WorkdirApproval) async -> Bool)?
    public func setWorkdirApprover(_ approver: @escaping @Sendable (WorkdirApproval) async -> Bool) { workdirApprover = approver }

    /// Claves de las API wallets de Hyperliquid (la app las lee del llavero).
    private var tradeKeys: (any TradeKeyStore)?
    public func setTradeKeys(_ keys: any TradeKeyStore) { tradeKeys = keys }
    private struct NoKeys: TradeKeyStore { func privateKey(agentId: String, network: TradeNetwork) -> String? { nil } }
    public var trading: TradingService { TradingService(db: db, executor: self, keys: tradeKeys ?? NoKeys()) }
    /// Para operaciones síncronas desde la app (rechazar) sin esperar al actor.
    nonisolated public func tradingService(db: AppDatabase) -> TradingService { TradingService(db: db, executor: self, keys: KeychainTradeKeys()) }

    public init(config: AgentConfig, db: AppDatabase, files: BrandFiles, workspaceId: String, cancelGrace: Duration = .seconds(10),
                imageTool: ImageCreateTool? = nil) {
        self.cancelGrace = cancelGrace
        self.config = config
        self.db = db
        self.files = files
        self.workspaceId = workspaceId
        self.tools = ToolHandler(db: db, files: files, workspaceId: workspaceId)
        self.imageImports = ImageImportTool(importer: AssetImporter(db: db, paths: files.paths))
        self.metricsTool = MetricsTool(db: db, store: PostMetadataStore(paths: files.paths))
        let openAIKey = CredentialStore.normalizedApiKey(config.openAIAPIKey)
        self.imageCreate = imageTool ?? ImageCreateTool(importer: AssetImporter(db: db, paths: files.paths), renderer: WebKitHTMLRenderer(),
                                                        provider: { openAIKey.map { OpenAIImageProvider(apiKey: $0) } })
    }

    public struct StudyContext: Sendable {
        public var topic: LabTopic
        public var session: LabSession
        public var budgetTokens: Int
        public var allowOpus: Bool
        public init(topic: LabTopic, session: LabSession, budgetTokens: Int, allowOpus: Bool) {
            self.topic = topic; self.session = session; self.budgetTokens = budgetTokens; self.allowOpus = allowOpus
        }
    }

    /// Runs vivos de cualquier tipo: una lectura automática de métricas solo arranca sin ninguno (comparten Chrome).
    public var activeRunCount: Int { activeRuns.count }

    public func setConfig(_ config: AgentConfig) async {
        self.config = config
        let openAIKey = CredentialStore.normalizedApiKey(config.openAIAPIKey)
        await imageCreate.setProvider { openAIKey.map { OpenAIImageProvider(apiKey: $0) } }
        stop() // el próximo run relanza con la nueva config (p. ej. nueva API key)
    }

    public func updates() -> AsyncStream<AgentUpdate> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<AgentUpdate>.makeStream()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
        return stream
    }

    private func removeSubscriber(_ id: UUID) { subscribers[id] = nil }

    private func broadcast(_ update: AgentUpdate) {
        for c in subscribers.values { c.yield(update) }
    }

    /// `agent`: quién responde (sin agente, el sidecar usa Frontbot). Su `browser` activa el Chrome del usuario
    /// detrás del guardián del sidecar. `model`: el elegido en la app (si no, el de la configuración).
    /// `summarize`: run en segundo plano que solo guarda en la memoria lo aprendido en `history`.
    /// `task`: ejecución de una tarea programada (sin nadie mirando; puede usar notify_user).
    /// Ejecuta una tarea con un modelo válido para el proveedor actual de su agente.
    public func runScheduledTask(_ task: ScheduledTask, agent: Agent) async throws -> AgentRun {
        try await run(prompt: task.instruction, agent: agent, brand: nil,
                      model: AgentProvider.resolve(task.model, for: agent.provider), task: task)
    }

    /// `onlyIfIdle`: no arranca si hay otro run vivo (comprobado y reservado de forma atómica en el actor).
    public func run(prompt: String, agent: Agent? = nil, brand: Brand?, history: [ChatTurn] = [], model: String? = nil,
                    summarize: Bool = false, task: ScheduledTask? = nil, study: StudyContext? = nil,
                    workdir: Conversation? = nil, image: ImageRunPlan? = nil,
                    metrics: MetricsRunPlan? = nil, onlyIfIdle: Bool = false) async throws -> AgentRun {
        if onlyIfIdle, !activeRuns.isEmpty { throw AgentBusyError() }
        try ensureProcess()
        let run = try db.startRun(workspaceId: workspaceId, brandId: brand?.id, prompt: prompt)
        activeRuns.insert(run.id)
        if let study { studyRuns[run.id] = StudyRun(sessionId: study.session.id, budgetTokens: study.budgetTokens) }
        do {
            let provider = agent?.provider ?? .claude
            let storedModel = model ?? agent?.model ?? config.model
            let resolvedModel = agent == nil ? storedModel : AgentProvider.resolve(storedModel, for: provider)
            var params: [String: JSONValue] = ["run_id": .string(run.id), "prompt": .string(prompt),
                                               "provider": .string(provider.rawValue), "model": .string(resolvedModel)]
            // Codex: con sesión conectada, el app-server real; si no, el bucle de la API key. Nunca se cambia a mitad.
            if provider == .codex { params["codex_runtime"] = .string(codexConnected ? "session" : "api") }
            if let brand {
                let guide = try files.readGuide(brandId: brand.id)
                params["brand"] = ["id": .string(brand.id), "name": .string(brand.name), "guide": guide.map(JSONValue.string) ?? .null]
            }
            if !history.isEmpty, image == nil, metrics == nil { params["history"] = ChatHistory.json(ChatHistory.trimmed(history)) }
            if summarize { params["mode"] = "summarize" }
            if let task {
                unattendedRuns.insert(run.id)
                params["mode"] = "scheduled"
                params["task"] = ["name": .string(task.name)]
            }
            if let agent {
                // Un run de imagen no carga memoria: solo crea imágenes con la guía.
                let memory = image == nil && metrics == nil ? MemoryPrompt.trimmed(try db.memories(agentId: agent.id)) : []
                params["agent"] = ["id": .string(agent.id), "name": .string(agent.name), "instructions": .string(agent.instructions),
                                   "is_default": .bool(agent.isDefault), "memory": MemoryPrompt.json(memory)]
                if agent.browser && AgentCapabilities.of(provider: agent.provider, codexConnected: codexConnected).browser { params["browser"] = .bool(true) }
                let folders = try db.folders(agentId: agent.id)
                if !folders.isEmpty { params["folders"] = .array(folders.map(JSONValue.string)) }
                if agent.trading {
                    let m = try db.mandate(agentId: agent.id)
                    var trading: [String: JSONValue] = ["network": .string(m.network.rawValue), "mandate": [
                        "mode": .string(m.mode.rawValue), "max_risk_pct": .number(m.maxRiskPct), "max_leverage": .number(Double(m.maxLeverage)),
                        "coins": .array(m.coins.map(JSONValue.string)), "max_trades_per_day": .number(Double(m.maxTradesPerDay)), "paused": .bool(m.paused),
                    ]]
                    if let address = m.address { trading["address"] = .string(address) }
                    params["trading"] = .object(trading)
                }
                let skills = try SkillLibrary(db: db, paths: files.paths).skills(assignedTo: agent.id, activeOnly: true)
                if !skills.isEmpty {
                    params["skills"] = .array(skills.map { ["name": .string($0.name), "dir": .string(ScriptSandbox.realPath(files.paths.skillDir($0.name)))] })
                }
            }
            if let study {
                guard let agent else { throw ValidationError("Una sesión de estudio necesita un agente.") }
                unattendedRuns.insert(run.id)
                params["mode"] = "study"
                let datasets = (try? Datasets(paths: files.paths, downloader: URLSessionDatasetDownloader()).list()) ?? []
                let workspace = LabWorkspace(paths: files.paths, db: db, agentId: agent.id, topicId: study.topic.id)
                let notebook = StudyPrompt.payload(topic: study.topic, entries: try db.entries(topicId: study.topic.id),
                                                   modelNotes: try db.modelNotes(agentId: agent.id, limit: StudyPrompt.maxModelNotes),
                                                   datasets: datasets, files: (try? workspace.list(nil)) ?? [])
                params["study"] = ["topic_id": .string(study.topic.id), "session_id": .string(study.session.id),
                                   "question": .string(study.topic.question), "why": .string(study.topic.why),
                                   "budget_tokens": .number(Double(study.budgetTokens)), "allow_opus": .bool(study.allowOpus),
                                   "notebook": notebook]
                try db.attachAgentRun(labSessionId: study.session.id, agentRunId: run.id)
            }
            if let image {
                params["mode"] = "image"
                params["image"] = ["kind": .string(image.kind.rawValue), "count": .number(Double(image.count))]
                await imageCreate.beginRun(run.id, plan: image)
            }
            if let metrics {
                params["mode"] = "metrics"
                await metricsTool.beginRun(run.id, plan: metrics)
            }
            // La carpeta solo existe en chats: tareas, estudio, resúmenes e imágenes la ignoran.
            if let conversation = workdir, let path = conversation.workdir, task == nil, study == nil, !summarize, image == nil, metrics == nil {
                params["workdir"] = .object(try workdirParams(path: path, readDirs: conversation.readDirs, agent: agent))
            }
            try send(.request(id: takeId(), method: "agent.run", params: .object(params)))
            return run
        } catch {
            // No dejar el run en "running" si no llegó a enviarse (nada se gastó).
            fail(runId: run.id, summary: error.localizedDescription, labTokens: 0)
            throw error
        }
    }

    /// Se revalida en cada run: la carpeta pudo borrarse o moverse desde que se eligió.
    private func workdirParams(path: String, readDirs: [String], agent: Agent?) throws -> [String: JSONValue] {
        guard AgentFiles.realPath(path) != nil else {
            throw ValidationError(String(localized: "La carpeta \(path) ya no existe: elige otra o quítala."))
        }
        let real = try Workdir.validated(path, protected: [files.paths.root])
        // ~/Downloads siempre se puede leer; si no existe se omite en vez de fallar.
        var reads: [String] = []
        for dir in [NSHomeDirectory() + "/Downloads"] + readDirs {
            guard let r = AgentFiles.realPath(dir), !reads.contains(r) else { continue }
            reads.append(r)
        }
        let domains = agent?.networkDomains ?? Workdir.defaultNetworkDomains
        return ["path": .string(real), "read_dirs": .array(reads.map(JSONValue.string)),
                "allowed_domains": .array(domains.map(JSONValue.string))]
    }

    // MARK: Codex

    /// Si la sesión de Codex está conectada (lo actualiza `codexStatus()`). Decide `codex_runtime` en cada run.
    public private(set) var codexConnected = false

    public func setCodexConnected(_ value: Bool) { codexConnected = value }

    public func codexStatus() async throws -> CodexStatus {
        let status = CodexStatus(json: try await call("codex.status", params: .object([:]), timeout: .seconds(30)))
        codexConnected = status.connected
        return status
    }

    /// Página de inicio de sesión de ChatGPT para la sesión de Codex de Frontbot.
    public func codexLogin() async throws -> URL {
        let result = try await call("codex.login", params: .object([:]), timeout: .seconds(30))
        guard let raw = result["auth_url"]?.stringValue, let url = URL(string: raw), url.scheme == "https" else {
            throw ValidationError(String(localized: "Codex no devolvió la página de inicio de sesión."))
        }
        return url
    }

    /// Espera a que el usuario termine el login en el navegador (el sidecar corta a los 10 minutos).
    public func codexWaitLogin() async throws -> Bool {
        try await call("codex.login_wait", params: .object([:]), timeout: .seconds(11 * 60))["ok"]?.boolValue ?? false
    }

    public func codexLogout() async throws {
        _ = try await call("codex.logout", params: .object([:]), timeout: .seconds(30))
        codexConnected = false
    }

    private struct UnexpectedExit: Error {}

    /// Llamada con respuesta al sidecar (p. ej. `trade.execute`). La hace la app, nunca el agente.
    public func call(_ method: String, params: JSONValue, timeout: Duration = .seconds(60)) async throws -> JSONValue {
        // Solo esta operación retoma checkpoints y deduplica efectos con el mismo run_id.
        let resumable = method == "research.run" && params["run_id"]?.stringValue?.isEmpty == false
        for attempt in 0...1 {
            do {
                return try await callOnce(method, params: params, timeout: timeout)
            } catch is UnexpectedExit {
                guard resumable, attempt == 0 else { break }
                try Task.checkCancellation()
            }
        }
        throw AgentClientError.remote("El agente se detuvo inesperadamente.")
    }

    private func callOnce(_ method: String, params: JSONValue, timeout: Duration) async throws -> JSONValue {
        try ensureProcess()
        let id = takeId()
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do {
                try send(.request(id: id, method: method, params: params))
            } catch {
                resolve(id, with: .failure(error))
                return
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.resolve(id, with: .failure(AgentClientError.timeout))
            }
        }
    }

    private func resolve(_ id: Int, with result: Result<JSONValue, Error>) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(with: result)
    }

    public func cancel(runId: String) async {
        cancelToolApprovalTasks(runId: runId)
        broadcast(.workdirApprovalCancelled(runId: runId))
        try? send(.request(id: takeId(), method: "agent.cancel", params: ["run_id": .string(runId)]))
        // Si el sidecar no confirma a tiempo (runner colgado), se da por cancelado y se reinicia el proceso.
        let grace = cancelGrace
        Task { [weak self] in
            try? await Task.sleep(for: grace)
            await self?.forceCancelIfStillActive(runId: runId)
        }
    }

    /// "Detener" del usuario en una sesión de estudio: la sesión sigue `running` hasta que el run termina y entonces
    /// queda `cut` (sin contar como fallo) con los tokens que gastó.
    public func cancelStudy(runId: String) async {
        studyRuns[runId]?.cancelledByUser = true
        await cancel(runId: runId)
    }

    private func forceCancelIfStillActive(runId: String) {
        guard activeRuns.contains(runId) else { return }
        fail(runId: runId, summary: "Cancelado")
        stop()
    }

    private func cancelToolApprovalTasks(runId: String) {
        let tasks = toolApprovalTasks.removeValue(forKey: runId) ?? [:]
        for task in tasks.values { task.cancel() }
    }

    private func finishToolApprovalTask(runId: String, id: UUID) {
        toolApprovalTasks[runId]?[id] = nil
        if toolApprovalTasks[runId]?.isEmpty == true { toolApprovalTasks[runId] = nil }
    }

    /// `labTokens`: lo gastado si se sabe; sin él, una sesión de estudio cobra su presupuesto entero.
    private func fail(runId: String, summary: String, labTokens: Int? = nil) {
        cancelToolApprovalTasks(runId: runId)
        activeRuns.remove(runId)
        Task { [imageImports, imageCreate, metricsTool] in
            await imageImports.endRun(runId)
            await imageCreate.endRun(runId)
            await metricsTool.endRun(runId)
        }
        unattendedRuns.remove(runId)
        finishStudy(runId: runId, status: .failed, params: labTokens.map { ["lab_tokens": .number(Double($0))] })
        if let run = try? db.finishRun(id: runId, status: .failed, summary: summary, inputTokens: 0, outputTokens: 0, costUsd: 0) {
            broadcast(.finished(run))
        }
    }

    /// Cierra la sesión de estudio del run (si lo es) con lo que dejó `lab_end_session` y los tokens del medidor.
    /// - Si el agente ya cerró con `lab_end_session`, su outcome manda: `done`, aunque luego lo cortaran o fallara.
    /// - Si lo detuvo el usuario: `cut` sin fallo. Un corte por reloj es `cut` pero cuenta como fallo (§7).
    /// - Sin `lab_tokens` del sidecar (caída, cancelación forzada) se cobra el presupuesto entero.
    private func finishStudy(runId: String, status: LabSessionStatus, params: JSONValue?) {
        guard let study = studyRuns.removeValue(forKey: runId) else { return }
        let saved = try? db.labSession(id: study.sessionId)
        let tokens = params?["lab_tokens"]?.intValue ?? study.budgetTokens
        let models = (params?["models"]?.arrayValue ?? []).compactMap { m -> LabModelUsage? in
            guard let name = m["model"]?.stringValue, let tokens = m["tokens"]?.intValue else { return nil }
            return LabModelUsage(model: name, tokens: tokens)
        }
        var status = status, outcome: LabOutcome?, cutReason: LabCutReason?
        if let recorded = saved?.outcome {
            (status, outcome) = (.done, recorded)
        } else if study.cancelledByUser && status != .done {
            (status, cutReason) = (.cut, .user)
        } else if status == .cut {
            cutReason = params?["cut_reason"]?.stringValue == LabCutReason.clock.rawValue ? .clock : .tokens
            outcome = cutReason == .tokens ? .continue : nil
        } else if status == .done {
            outcome = .continue
        }
        _ = try? db.finishLabSession(id: study.sessionId, status: status, outcome: outcome, summary: saved?.summary, conclusion: nil,
                                     tokens: tokens, models: models, cutReason: cutReason, now: .dbNow())
    }

    public func stop() {
        for runId in Array(toolApprovalTasks.keys) { cancelToolApprovalTasks(runId: runId) }
        guard let process else { return }
        generation += 1 // ignora el EOF de este proceso
        if process.isRunning { process.terminate() }
        self.process = nil
        stdin = nil
        handleExit(stopped: true)
    }

    // MARK: Proceso

    /// Entorno mínimo del sidecar. Con API key, el SDK la usa; sin ella, usa la sesión de Claude Code
    /// del usuario en este Mac (uso personal). Nunca se hereda una key de la shell.
    static func sidecarEnvironment(config: AgentConfig, inherited: [String: String], codexHome: String? = nil) -> [String: String] {
        var env = inherited.filter { ["PATH", "HOME", "TMPDIR", "USER"].contains($0.key) }
        // La sesión de Codex de Frontbot vive en su carpeta de datos; nunca en ~/.codex.
        if let codexHome { env["FRONTBOT_CODEX_HOME"] = codexHome }
        env["CLAUDE_AGENT_SDK_CLIENT_APP"] = "frontbot/0.1.0"
        if let key = CredentialStore.normalizedApiKey(config.apiKey) { env["ANTHROPIC_API_KEY"] = key }
        // Node consumes this bootstrap-only variable at startup and removes it before any runner can execute.
        if let key = CredentialStore.normalizedApiKey(config.openAIAPIKey) { env["FRONTBOT_OPENAI_API_KEY"] = key }
        if config.fakeAgent {
            env["FRONTBOT_FAKE_AGENT"] = "1"
            if let session = inherited["FRONTBOT_FAKE_CODEX_SESSION"] { env["FRONTBOT_FAKE_CODEX_SESSION"] = session }
        }
        return env
    }

    private func takeId() -> Int { defer { nextId += 1 }; return nextId }

    private func ensureProcess() throws {
        if let process, process.isRunning { return }
        if process != nil {
            // Murió pero su EOF aún no se procesó: sus runs fallan antes de relanzar.
            process = nil
            stdin = nil
            handleExit()
        }
        let now = Date()
        launches = launches.filter { now.timeIntervalSince($0) < 60 }
        guard launches.count < 3 else { throw AgentClientError.restartLimit }
        launches.append(now)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: config.nodePath)
        p.arguments = [config.scriptPath]
        p.environment = Self.sidecarEnvironment(config: config, inherited: ProcessInfo.processInfo.environment,
                                                codexHome: files.paths.root.appendingPathComponent("codex-home", isDirectory: true).path)
        p.environment?["FRONTBOT_DATA_DIR"] = files.paths.root.path

        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        inPipe.disableSigpipe()

        // Un único stream ordenado: lanzar un Task por chunk podría reordenar los datos.
        let (chunks, chunkSink) = AsyncStream<Data>.makeStream()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                chunkSink.finish() // EOF: el proceso cerró stdout
            } else {
                chunkSink.yield(data)
            }
        }
        generation += 1
        let gen = generation
        do { try p.run() } catch { throw AgentClientError.launchFailed(error.localizedDescription) }
        framer = LineFramer()
        process = p
        stdin = inPipe.fileHandleForWriting
        Task { [weak self] in
            for await data in chunks { await self?.receive(data, generation: gen) }
            // Se procesa todo lo leído antes de declarar el proceso muerto.
            await self?.processExited(generation: gen)
        }
    }

    private func processExited(generation gen: Int) {
        guard gen == generation else { return } // salida de un proceso ya reemplazado
        process = nil
        stdin = nil
        handleExit()
    }

    private func handleExit(stopped: Bool = false) {
        for runId in activeRuns { fail(runId: runId, summary: "El agente se detuvo inesperadamente.") }
        let error: Error = stopped ? AgentClientError.remote("El agente se detuvo inesperadamente.") : UnexpectedExit()
        for id in Array(pending.keys) { resolve(id, with: .failure(error)) }
    }

    private func send(_ message: RPCMessage) throws {
        guard let stdin else { throw AgentClientError.launchFailed("proceso no disponible") }
        try stdin.write(contentsOf: message.encodedLine())
    }

    // MARK: Mensajes entrantes

    /// Solo procesa la salida del proceso actual; lo que quede de uno ya detenido se descarta.
    func receive(_ data: Data, generation gen: Int) {
        guard gen == generation else { return }
        for line in framer.append(data) {
            guard let message = try? RPCMessage.decode(line) else { continue }
            handle(message)
        }
    }

    private func handle(_ message: RPCMessage) {
        switch message {
        case .request(let id, "tool.notify_user", let params):
            guard let runId = params["run_id"]?.stringValue, activeRuns.contains(runId) else {
                reply(id, .failure(ValidationError("notify_user solo funciona dentro de una tarea programada.")))
                return
            }
            let title = String((params["title"]?.stringValue ?? "Frontbot").prefix(120))
            let message = String((params["message"]?.stringValue ?? "").prefix(600))
            broadcast(.notify(runId: runId, title: title, message: message))
            reply(id, .success(["ok": true]))
        case .request(let id, "tool.trade_propose", let params):
            do {
                let result = try trading.propose(params: params)
                reply(id, .success(result.json))
                broadcast(.tradesChanged(result.proposal))
                if result.autoExecute {
                    let service = trading
                    Task {
                        if let done = try? await service.executeAuto(id: result.proposal.id) { self.broadcast(.tradesChanged(done)) }
                    }
                }
            } catch {
                reply(id, .failure(error))
            }
        case .request(let id, "tool.skills_run_script", let params):
            guard let runId = params["run_id"]?.stringValue, activeRuns.contains(runId), !unattendedRuns.contains(runId) else {
                reply(id, .failure(ValidationError("skills_run_script solo funciona en un chat activo para aprobarlo.")))
                return
            }
            let tool = ScriptTool(library: SkillLibrary(db: db, paths: files.paths), sandbox: ScriptSandbox(nodePath: config.nodePath))
            let approver = scriptApprover
            let taskId = UUID()
            let task = Task { [weak self] in
                guard let self else { return }
                let result: Result<JSONValue, Error>
                do {
                    result = .success(try await tool.run(params: params) { request in
                        guard let approver else { return false }
                        return await Self.withTimeout(Self.scriptApprovalTimeout, default: false) { await approver(request) }
                    })
                } catch {
                    result = .failure(error)
                }
                await self.reply(id, result)
                await self.finishToolApprovalTask(runId: runId, id: taskId)
            }
            toolApprovalTasks[runId, default: [:]][taskId] = task
        case .request(let id, let method, let params) where method == "tool.lab_run" || method == "tool.lab_fetch_dataset":
            // Sin aprobación, pero solo dentro de una sesión de estudio que esta app lanzó. El sidecar no manda run_id
            // en estas herramientas: se valida por session_id (debe ser de un run de estudio activo) y, dentro del
            // manejador, que la sesión esté `running`, sea del tema y el tema del agente.
            guard let sessionId = params["session_id"]?.stringValue, studyRuns.values.contains(where: { $0.sessionId == sessionId }) else {
                reply(id, .failure(ValidationError(LabToolHandler.notInStudy)))
                return
            }
            let handler = LabToolHandler(db: db, paths: files.paths, nodePath: config.nodePath)
            Task {
                do { self.reply(id, .success(try await handler.handleAsync(method: method, params: params))) }
                catch { self.reply(id, .failure(error)) }
            }
        case .request(let id, "tool.files_write", let params):
            guard let runId = params["run_id"]?.stringValue, activeRuns.contains(runId), !unattendedRuns.contains(runId) else {
                reply(id, .failure(ValidationError("files_write solo funciona en un chat, con el usuario delante para aprobarlo.")))
                return
            }
            let tool = FileWriteTool(db: db, paths: files.paths)
            let approver = fileWriteApprover
            let taskId = UUID()
            let task = Task { [weak self] in
                guard let self else { return }
                let result: Result<JSONValue, Error>
                do {
                    result = .success(try await tool.run(params: params) { request in
                        guard let approver else { return false }
                        return await Self.withTimeout(Self.scriptApprovalTimeout, default: false) { await approver(request) }
                    })
                } catch {
                    result = .failure(error)
                }
                await self.reply(id, result)
                await self.finishToolApprovalTask(runId: runId, id: taskId)
            }
            toolApprovalTasks[runId, default: [:]][taskId] = task
        case .request(let id, "workdir.approve", let params):
            guard let runId = params["run_id"]?.stringValue, activeRuns.contains(runId), !unattendedRuns.contains(runId),
                  let approver = workdirApprover else {
                try? send(.response(id: id, result: ["allow": .bool(false)]))
                return
            }
            let approval = WorkdirApproval(
                runId: runId, kind: params["kind"]?.stringValue == "write" ? .write : .unsandboxed,
                tool: params["tool"]?.stringValue, path: params["path"]?.stringValue, content: params["content"]?.stringValue,
                oldString: params["old_string"]?.stringValue, newString: params["new_string"]?.stringValue,
                command: params["command"]?.stringValue)
            Task {
                let allow = await approver(approval)
                self.reply(id, .success(["allow": .bool(allow)]))
            }
        case .request(let id, "tool.brands_import_image", let params):
            // Va a la red: se atiende aparte para no bloquear al actor, y solo dentro de un run vivo.
            let imports = imageImports
            startRunTool(id: id, params: params) { try await imports.handle($0) }
        case .request(let id, let method, let params) where method == "tool.metrics_post" || method == "tool.posts_record_metrics":
            // Solo en un run de métricas vivo; el plan (post y momento) lo fijó la app.
            let metrics = metricsTool
            startRunTool(id: id, params: params) { [weak self] params in
                let (result, outcome) = try await metrics.handle(method: method, params: params)
                let runId = params["run_id"]?.stringValue ?? ""
                switch outcome {
                case .recorded: await self?.broadcast(.metricsRecorded(runId: runId, postId: params["post_id"]?.stringValue ?? ""))
                case .unavailable: await self?.broadcast(.metricsUnavailable(runId: runId))
                case nil: break
                }
                return result
            }
        case .request(let id, let method, let params) where method == "tool.images_render_html" || method == "tool.images_generate":
            // Renderizar o generar tarda: igual que la importación, aparte y cancelable con el run.
            let create = imageCreate
            startRunTool(id: id, params: params) { [weak self] params in
                let runId = params["run_id"]?.stringValue ?? ""
                do {
                    let result = try await create.handle(method: method, params: params)
                    if let assetId = result["asset_id"]?.stringValue {
                        await self?.broadcast(.imageCreated(runId: runId, assetId: assetId))
                    }
                    return result
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let message = (error as? ValidationError)?.message ?? error.localizedDescription
                    await self?.broadcast(.imageFailed(runId: runId, message: message))
                    throw error
                }
            }
        case .request(let id, let method, let params):
            do {
                let result = try tools.handle(method: method, params: params)
                try? send(.response(id: id, result: result))
            } catch let error as ValidationError {
                try? send(.error(id: id, code: -32000, message: error.message))
            } catch {
                try? send(.error(id: id, code: -32000, message: error.localizedDescription))
            }
        case .notification("agent.event", let params):
            broadcast(.event(runId: params["run_id"]?.stringValue ?? "", type: params["type"]?.stringValue ?? "", text: params["text"]?.stringValue ?? ""))
        case .notification("agent.done", let params):
            guard let runId = params["run_id"]?.stringValue, activeRuns.contains(runId) else { return }
            activeRuns.remove(runId)
            unattendedRuns.remove(runId)
            Task { [imageImports, imageCreate, metricsTool] in
                await imageImports.endRun(runId)
                await imageCreate.endRun(runId)
                await metricsTool.endRun(runId)
            }
            let ok = params["ok"]?.boolValue ?? false
            finishStudy(runId: runId, status: params["cut"]?.boolValue == true ? .cut : (ok ? .done : .failed), params: params)
            let summary = ok ? params["summary"]?.stringValue : (params["error"]?.stringValue ?? "Error desconocido")
            if let run = try? db.finishRun(id: runId, status: ok ? .done : .failed, summary: summary,
                                           inputTokens: params["input_tokens"]?.intValue ?? 0,
                                           outputTokens: params["output_tokens"]?.intValue ?? 0,
                                           costUsd: params["cost_usd"]?.doubleValue, runtime: params["runtime"]?.stringValue) {
                broadcast(.finished(run))
            }
        case .response(let id, let result):
            resolve(id, with: .success(result)) // las de agent.run / agent.cancel no tienen continuación: se ignoran
        case .error(let id, _, let message):
            resolve(id, with: .failure(AgentClientError.remote(message)))
        default:
            break
        }
    }

    /// Herramienta async de un run vivo. Se registra con las aprobaciones del run: parar o fallar el run la cancela.
    private func startRunTool(id: Int, params: JSONValue, _ work: @escaping @Sendable (JSONValue) async throws -> JSONValue) {
        guard let runId = params["run_id"]?.stringValue, activeRuns.contains(runId) else {
            reply(id, .failure(ValidationError("Esta corrida ya terminó.")))
            return
        }
        let taskId = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            let result: Result<JSONValue, Error>
            do { result = .success(try await work(params)) } catch { result = .failure(error) }
            await self.reply(id, result)
            await self.finishToolApprovalTask(runId: runId, id: taskId)
        }
        toolApprovalTasks[runId, default: [:]][taskId] = task
    }

    private func reply(_ id: Int, _ result: Result<JSONValue, Error>) {
        switch result {
        case .success(let value): try? send(.response(id: id, result: value))
        case .failure(let error as ValidationError): try? send(.error(id: id, code: -32000, message: error.message))
        case .failure(let error): try? send(.error(id: id, code: -32000, message: error.localizedDescription))
        }
    }

    /// El primero que termine: la operación o el plazo (que devuelve `default`).
    static func withTimeout<T: Sendable>(_ timeout: Duration, default value: T, _ operation: @escaping @Sendable () async -> T) async -> T {
        await withTaskGroup(of: T.self) { group in
            group.addTask { await operation() }
            group.addTask { try? await Task.sleep(for: timeout); return value }
            let first = await group.next() ?? value
            group.cancelAll()
            return first
        }
    }
}

extension AgentClient: TradeExecutor {
    public func snapshot(network: TradeNetwork, coin: String, address: String?) async throws -> MarketSnapshot {
        var params: [String: JSONValue] = ["network": .string(network.rawValue), "coin": .string(coin)]
        if let address { params["address"] = .string(address) }
        let r = try await call("market.snapshot", params: .object(params), timeout: .seconds(30))
        guard let price = r["price"]?.doubleValue else { throw AgentClientError.remote("Respuesta inválida de Hyperliquid.") }
        return MarketSnapshot(price: price, accountValue: r["account_value"]?.doubleValue)
    }

    public func execute(network: TradeNetwork, privateKey: String, address: String, proposal p: TradeProposal) async throws -> TradeOutcome {
        var params: [String: JSONValue] = [
            "network": .string(network.rawValue), "private_key": .string(privateKey), "address": .string(address), "coin": .string(p.coin),
            "side": .string(p.side.rawValue), "size_usd": .number(p.sizeUsd), "leverage": .number(Double(p.leverage)),
            "entry_type": .string(p.entryType.rawValue), "stop_loss": .number(p.stopLoss),
        ]
        if let e = p.entryPrice { params["entry_price"] = .number(e) }
        if let tp = p.takeProfit { params["take_profit"] = .number(tp) }
        // Más que el presupuesto del sidecar (varias llamadas a Hyperliquid de hasta 15 s cada una).
        let r = try await call("trade.execute", params: .object(params), timeout: .seconds(120))
        return TradeOutcome(status: r["status"]?.stringValue ?? "failed",
                            orderIds: (r["orderIds"]?.arrayValue ?? []).compactMap(\.intValue),
                            filledSize: r["filledSize"]?.stringValue, avgPrice: r["avgPrice"]?.stringValue, error: r["error"]?.stringValue)
    }

    public func close(network: TradeNetwork, privateKey: String, address: String, coin: String) async throws {
        _ = try await call("trade.close", params: ["network": .string(network.rawValue), "private_key": .string(privateKey),
                                                   "address": .string(address), "coin": .string(coin)], timeout: .seconds(120))
    }

    public func positionSize(network: TradeNetwork, address: String, coin: String) async throws -> Double {
        let overview = try await accountOverview(network: network, address: address)
        let position = (overview["positions"]?.arrayValue ?? []).first { $0["coin"]?.stringValue == coin.uppercased() }
        return position?["size"]?.doubleValue ?? 0
    }

    /// Valor de la cuenta, posiciones y órdenes abiertas (para la pestaña Trades).
    public func accountOverview(network: TradeNetwork, address: String) async throws -> JSONValue {
        try await call("account.overview", params: ["network": .string(network.rawValue), "address": .string(address)], timeout: .seconds(30))
    }
}
