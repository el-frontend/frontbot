import SwiftUI
import FrontbotCore

struct ReliabilityStartView: View {
    let model: AppModel
    let open: (Post) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var brandId = ""
    @State private var network = Network.linkedin
    @State private var demo = true
    @State private var topic = ""
    @State private var links = ""
    @State private var forbidden = ""
    @State private var allowModel = false
    @State private var shareGuide = false
    @State private var trace = false
    @State private var result: JSONValue?
    @State private var error: String?

    private var brands: [Brand] { model.brands.filter { !$0.networks.isEmpty } }
    private var brand: Brand? { brands.first { $0.id == brandId } }
    private var sources: [String] { links.split(whereSeparator: \.isWhitespace).map(String.init) }
    private var rules: [String] {
        forbidden.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Agent Reliability").font(.title2.bold())
            Picker("Marca", selection: $brandId) {
                ForEach(brands) { Text($0.name).tag($0.id) }
            }
            .onChange(of: brandId) { _, _ in network = brand?.networks.first ?? .linkedin }
            Picker("Red", selection: $network) {
                ForEach(brand?.networks ?? [], id: \.self) { Text(Theme.networkName($0)).tag($0) }
            }
            Toggle("Usar la demo de IANA", isOn: $demo)
            if demo {
                Text("La demo usa un hallazgo simulado y una fila guardada del registro público.").foregroundStyle(Theme.muted)
            } else {
                TextField("Tema y preferencias para el borrador", text: $topic, axis: .vertical).lineLimit(2...3)
                TextField("Fuentes públicas de texto UTF-8, una por línea", text: $links, axis: .vertical).lineLimit(3...5)
                Toggle("Enviar el tema y el texto público a Claude", isOn: $allowModel)
                Toggle("Compartir la guía de esta marca con Claude", isOn: $shareGuide).disabled(!allowModel)
            }
            TextField("Frases prohibidas por la marca, una por línea", text: $forbidden, axis: .vertical).lineLimit(2...3)
            Toggle("Guardar traza local sin contenido", isOn: $trace)
            if let error { Text(error).foregroundStyle(Theme.danger) }
            if let result {
                ScrollView { ReliabilityReportView(result: result) }.frame(maxHeight: 280)
            }
            HStack {
                Button("Cerrar") { dismiss() }.disabled(model.reliabilityStarting)
                Spacer()
                if model.reliabilityStarting { ProgressView("Evaluando…").controlSize(.small) }
                Button("Investigar y evaluar") { Task { await start() } }
                    .buttonStyle(AccentButtonStyle())
                    .disabled(model.reliabilityStarting || brand == nil || (!demo && (!allowModel || sources.isEmpty || topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)))
            }
        }
        .padding(20).frame(width: 490)
        .interactiveDismissDisabled(model.reliabilityStarting)
        .onAppear {
            brandId = brands.first { $0.id == model.calendarBrandId }?.id ?? brands.first?.id ?? ""
            network = brand?.networks.first ?? .linkedin
        }
    }

    private func start() async {
        guard let brand else { return }
        error = nil
        result = nil
        do {
            let outcome = try await model.startReliability(brand: brand, network: network, topic: demo ? "IANA HTTP 404" : topic,
                                                          links: sources, forbiddenPhrases: rules, demo: demo,
                                                          authorizeModel: allowModel, shareBrand: shareGuide, trace: trace)
            if let post = outcome.post { open(post) }
            else {
                error = String(localized: "La investigación no produjo un borrador con afirmaciones respaldadas.")
                result = outcome.result
            }
        } catch {
            self.error = (error as? ValidationError)?.message ?? error.localizedDescription
        }
    }
}

struct ReliabilityPostSection: View {
    let model: AppModel
    let detail: ReliabilityDetail
    let bodyChanged: Bool
    let save: () -> Bool
    @State private var semantic = false
    @State private var trace = false
    @State private var historicalAttempt: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Agent Reliability")
            if model.reliabilityInProgress.contains(detail.post.id) {
                ProgressView("Evaluando…").controlSize(.small)
            } else if bodyChanged || detail.current == nil {
                Text("Evalúa la versión actual antes de aprobarla.").foregroundStyle(Theme.muted)
            } else if let result = detail.current?.result {
                ReliabilityReportView(result: result)
            }

            if detail.post.status == .draft || (detail.post.status == .approved && bodyChanged) {
                if (try? detail.run.evaluationInputs().context["demo"]?.boolValue) == false {
                    Toggle("Enviar el texto editado y la evidencia a Claude", isOn: $semantic)
                }
                Toggle("Guardar traza local sin contenido", isOn: $trace)
                Button("Guardar y volver a evaluar") {
                    if save() { Task { await model.retryReliability(postId: detail.post.id, authorizeSemantic: semantic, trace: trace) } }
                }
                .buttonStyle(OutlineButtonStyle())
                .disabled(model.reliabilityInProgress.contains(detail.post.id))
            }

            ReliabilityHistory(selection: $historicalAttempt, history: detail.history,
                            currentVersion: detail.run.version, showAsStale: bodyChanged)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).panel(radius: 10)
        .font(.system(size: 12))
    }
}

private struct ReliabilityHistory: View {
    @Binding var selection: Int?
    let history: [ReliabilityEvaluation]
    let currentVersion: Int
    let showAsStale: Bool

    var body: some View {
        DisclosureGroup("Historial de evaluaciones") {
            ForEach(history) { entry in
                let stale = showAsStale || entry.version != currentVersion
                Button {
                    selection = selection == entry.attempt ? nil : entry.attempt
                } label: {
                    HStack {
                        Text("Versión \(entry.version) · intento \(entry.attempt)")
                        Spacer()
                        if stale { Text("Obsoleta").foregroundStyle(Theme.muted) }
                        else { Text(reliabilityStatus(entry.status)) }
                    }
                }
                .buttonStyle(.plain)
                if selection == entry.attempt, let result = entry.result {
                    ReliabilityReportView(result: result, historical: stale)
                }
            }
        }
    }
}

struct ReliabilityReportView: View {
    let result: JSONValue
    var historical = false

    var body: some View {
        if let report = result["report"] {
            let claims = report["claims"]?.arrayValue ?? []
            let verified = claims.filter { $0["status"]?.stringValue == "supported" }.count
            VStack(alignment: .leading, spacing: 8) {
                Text(historical ? "Resultado histórico" : reliabilityStatus(report["status"]?.stringValue)).fontWeight(.semibold)
                if result["demo"]?.boolValue == true { Text("Ejecución de demostración").foregroundStyle(Theme.muted) }
                Text("Respaldadas: \(verified) de \(claims.count)")
                if let duration = result["durationMs"]?.doubleValue ?? report["durationMs"]?.doubleValue {
                    Text("Duración: \(duration.formatted(.number.precision(.fractionLength(0)))) ms").foregroundStyle(Theme.muted)
                }
                if let stages = result["stages"]?.arrayValue {
                    ForEach(Array(stages.enumerated()), id: \.offset) { _, stage in
                        Text(stageLabel(stage.stringValue)).foregroundStyle(Theme.muted)
                    }
                }
                DisclosureGroup("Resultados de evaluación") {
                    ForEach(Array((report["checks"]?.arrayValue ?? []).enumerated()), id: \.offset) { _, check in
                        HStack {
                            Text(checkLabel(check["id"]?.stringValue))
                            Spacer()
                            Text(reliabilityStatus(check["status"]?.stringValue))
                            if let score = check["score"]?.intValue { Text(verbatim: "\(score)/1").font(Theme.mono()) }
                        }
                    }
                    Text("Evaluación remota: no disponible").foregroundStyle(Theme.muted)
                }
                DisclosureGroup("Inspector de evidencia") {
                    ForEach(Array(claims.enumerated()), id: \.offset) { _, claim in
                        claimView(claim)
                    }
                }
                if let trace = result["trace"], trace.arrayValue?.isEmpty == false {
                    CopyButton(label: "Copiar traza", help: "Copiar la traza local de OpenTelemetry") {
                        (try? JSONEncoder().encode(trace)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func claimView(_ claim: JSONValue) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: claim["text"]?.stringValue ?? "").fontWeight(.medium)
            Text(reliabilityStatus(claim["status"]?.stringValue)).foregroundStyle(Theme.muted)
            ForEach(Array((claim["evidence"]?.arrayValue ?? []).enumerated()), id: \.offset) { _, item in
                if let raw = item["sourceUrl"]?.stringValue, let url = URL(string: raw), url.scheme == "https" {
                    Link(raw, destination: url).lineLimit(1)
                }
                Text(verbatim: item["citation"]?["excerpt"]?.stringValue ?? "").textSelection(.enabled)
                Text(evidenceReason(item["reason"]?.stringValue)).foregroundStyle(Theme.muted)
                if let check = item["check"] {
                    Text(modeLabel(check["mode"]?.stringValue)).foregroundStyle(Theme.muted)
                    if let score = check["score"]?.intValue { Text(verbatim: "\(score)/1").font(Theme.mono()) }
                    if let quote = check["quote"]?.stringValue { Text(verbatim: quote).textSelection(.enabled) }
                }
            }
        }
        .padding(.vertical, 5)
    }
}

private func reliabilityStatus(_ status: String?) -> LocalizedStringKey {
    switch status {
    case "passed": "Evaluación superada"
    case "needs_review": "Requiere revisión"
    case "failed": "Evaluación fallida"
    case "supported": "Respaldada"
    case "contradictory": "Contradictoria"
    case "unsupported": "Sin respaldo"
    case "unverifiable": "Imposible de verificar"
    default: "No disponible"
    }
}

private func stageLabel(_ stage: String?) -> LocalizedStringKey {
    switch stage {
    case "research": "Agente de investigación"
    case "verify": "Verificador de afirmaciones"
    case "content", "draft": "Agente de contenido"
    default: "Evaluación Future AGI"
    }
}

private func checkLabel(_ id: String?) -> LocalizedStringKey {
    switch id {
    case "draft_structure": "Estructura"
    case "source_coverage": "Cobertura de fuentes"
    case "claim_only_body": "Contenido respaldado"
    case "brand_rules": "Reglas de marca"
    default: "Comportamiento del agente"
    }
}

private func modeLabel(_ mode: String?) -> LocalizedStringKey {
    switch mode {
    case "local": "Comprobación local"
    case "semantic": "Evaluación semántica"
    default: "Evaluador no disponible"
    }
}

private func evidenceReason(_ reason: String?) -> LocalizedStringKey {
    switch reason {
    case "field_matches": "El dato coincide con la fuente."
    case "field_differs": "La fuente indica un valor distinto."
    case "field_missing": "La fuente no aporta ese dato."
    case "source_stale": "La captura de la fuente es anterior al plazo requerido."
    case "source_unavailable", "source_missing": "No se pudo recuperar la fuente."
    case "excerpt_missing": "El fragmento no aparece en la fuente recuperada."
    case "semantic_supported": "El fragmento respalda la afirmación."
    case "semantic_contradictory": "El fragmento contradice la afirmación."
    case "semantic_unsupported": "El fragmento no respalda la afirmación."
    default: "La evidencia requiere revisión."
    }
}
