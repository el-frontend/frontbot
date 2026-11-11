import SwiftUI
import FrontbotCore

/// Página de un agente: instrucciones y configuración (modelo, navegador).
struct AgentDetailView: View {
    @Bindable var model: AppModel
    let agent: Agent
    @State private var editing = false
    @State private var draft: AgentDraft
    @State private var confirmingDelete = false
    @State private var creatingTask = false

    init(model: AppModel, agent: Agent) {
        self.model = model
        self.agent = agent
        _draft = State(initialValue: AgentDraft(agent: agent))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            tabPicker
            switch tab {
            case .general: general
            case .lab: LabTabView(model: model, agent: agent).id(agent.id)
            }
        }
        .background(Theme.background)
        .confirmationDialog("¿Borrar \(agent.name)?", isPresented: $confirmingDelete) {
            Button("Borrar agente y sus conversaciones", role: .destructive) { model.deleteAgent(agent.id) }
        } message: {
            Text("Se borran también sus conversaciones. Esto no se puede deshacer.")
        }
    }

    private var tab: AgentTab {
        guard model.capabilities(for: agent).lab else { return .general }
        return model.agentTab[agent.id] ?? .general
    }

    private var tabPicker: some View {
        Group {
            if !model.capabilities(for: agent).lab {
                Label("El Laboratorio de Codex necesita la sesión de Codex conectada (Ajustes).", systemImage: "info.circle")
                    .font(.system(size: 12)).foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Picker("Sección", selection: Binding(get: { tab }, set: { model.agentTab[agent.id] = $0 })) {
                    Text("General").tag(AgentTab.general)
                    Text("Laboratorio").tag(AgentTab.lab)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 28).padding(.vertical, 10)
    }

    private var general: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if agent.status == .draft { draftBanner }
                instructions
                settings
                if agent.trading { TradingSettings(model: model, agent: agent).id(agent.id) }
                AgentFoldersSection(model: model, agent: agent)
                AgentNetworkSection(model: model, agent: agent)
                skillsSection
                tasksSection
                memory
            }
            .frame(maxWidth: 820, alignment: .leading)
            .padding(.horizontal, 28).padding(.vertical, 22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            AgentAvatar(agent: agent, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(agent.name).font(.system(size: 22, weight: .semibold))
                    if agent.status == .draft {
                        Text("Borrador").font(.system(size: 11)).foregroundStyle(Theme.draft)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Theme.draft.opacity(0.12)))
                    }
                }
                if !agent.description.isEmpty { Text(agent.description).foregroundStyle(Theme.muted) }
            }
            Spacer()
            if !agent.isDefault {
                Button { confirmingDelete = true } label: { Image(systemName: "trash") }
                    .buttonStyle(OutlineButtonStyle()).help("Borrar agente").accessibilityLabel("Borrar agente")
            }
            Button("Hablar con \(agent.name)") { model.newConversation(agentId: agent.id) }
                .buttonStyle(OutlineButtonStyle(prominent: true))
                .disabled(agent.status != .active || model.isRunning)
        }
        .padding(.horizontal, 28).padding(.top, 22).padding(.bottom, 18)
        .overlay(alignment: .bottom) { Theme.border.frame(height: 1) }
    }

    private var draftBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles").foregroundStyle(Theme.draft)
            VStack(alignment: .leading, spacing: 2) {
                Text("Frontbot propuso este agente").font(.system(size: 13, weight: .medium))
                Text("Revisa sus instrucciones y actívalo para poder hablar con él.").font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
            Spacer()
            Button("Descartar") { model.deleteAgent(agent.id) }.buttonStyle(OutlineButtonStyle())
            Button("Activar") { model.activateAgent(agent.id) }.buttonStyle(AccentButtonStyle())
        }
        .padding(14).panel(radius: 10, fill: Theme.draft.opacity(0.06))
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Instrucciones").font(.system(size: 14, weight: .semibold))
                Spacer()
                if editing {
                    Button("Cancelar") { draft = AgentDraft(agent: agent); editing = false }.buttonStyle(OutlineButtonStyle())
                    Button("Guardar") { if model.updateAgent(agent.id, draft: draft) { editing = false } }
                        .buttonStyle(AccentButtonStyle()).keyboardShortcut(.defaultAction)
                } else {
                    Button("Editar") { draft = AgentDraft(agent: agent); editing = true }.buttonStyle(OutlineButtonStyle(prominent: true))
                }
            }
            if editing {
                AgentFields(draft: $draft)
            } else {
                GuideText(markdown: agent.instructions)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22).padding(.vertical, 18)
                    .panel(radius: 12, fill: Theme.sidebar)
            }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Configuración").font(.system(size: 14, weight: .semibold))
            HStack(spacing: 12) {
                SectionLabel("Proveedor")
                Picker("Proveedor", selection: Binding(get: { agent.provider }, set: { value in
                    save { draft in
                        draft.selectProvider(value, codex: model.codexStatus)
                    }
                })) {
                    Text("Claude").tag(AgentProvider.claude)
                    Text("Codex").tag(AgentProvider.codex)
                }
                .labelsHidden().fixedSize()
                Spacer()
            }
            HStack(spacing: 12) {
                SectionLabel("Modelo")
                Picker("Modelo", selection: Binding(get: { AgentProvider.resolve(agent.model, for: agent.provider) }, set: { value in save { $0.model = value } })) {
                    ForEach(AgentProvider.pickerModels(for: agent.provider, codex: model.codexStatus), id: \.id) { Text($0.label).tag($0.id) }
                }
                .labelsHidden().fixedSize()
                Spacer()
            }
            Toggle(isOn: Binding(get: { agent.browser }, set: { value in save { $0.browser = value } })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Usar mi Chrome").font(.system(size: 13, weight: .medium))
                    Text("Navega con tus sesiones (extensión Claude in Chrome). Puede hacer clic y rellenar formularios; en redes sociales solo lee y nunca publica.")
                        .font(.system(size: 12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(!model.capabilities(for: agent).browser)
            if agent.provider == .codex {
                Text(model.capabilities(for: agent).browser ? "Usa la extensión Claude in Chrome." : "Conecta la sesión de Codex en Ajustes para usar tu Chrome.")
                    .font(.system(size: 12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            // Con las funciones experimentales apagadas sigue visible si ya está activo, para poder apagarlo.
            if model.experimentalFeatures || agent.trading {
                Toggle(isOn: Binding(get: { agent.trading }, set: { value in save { $0.trading = value } })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Trading en Hyperliquid").font(.system(size: 13, weight: .medium))
                        Text("Lee el mercado y propone trades con stop loss. Nada se ejecuta fuera de tu aprobación o de su mandato.")
                            .font(.system(size: 12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch).controlSize(.small)
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).panel(radius: 12)
    }

    private var skillsSection: some View {
        let assigned = model.skillsAssigned(to: agent.id)
        let available = model.skills.filter { s in !assigned.contains { $0.id == s.id } }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Skills").font(.system(size: 14, weight: .semibold))
                Text("\(assigned.filter { $0.status == .active }.count) activos").font(Theme.mono()).foregroundStyle(Theme.muted)
                Spacer()
                Menu("Asignar") {
                    if available.isEmpty { Text("No hay más skills en la biblioteca") }
                    ForEach(available) { skill in Button(skill.name) { model.setSkill(skill, assigned: true, to: agent.id) } }
                }
                .menuStyle(.button).buttonStyle(OutlineButtonStyle()).fixedSize()
                Button("Biblioteca") { model.section = .skills }.buttonStyle(OutlineButtonStyle())
            }
            if assigned.isEmpty {
                Text("Sin skills. Asigna alguno de la biblioteca o pídele a \(agent.name) que cree uno a partir de su investigación.")
                    .font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
            ForEach(assigned) { skill in
                HStack(spacing: 10) {
                    Text(skill.name).font(Theme.mono(12))
                    SkillStatusPill(status: skill.status)
                    if skill.hasScripts { Text("⚙").font(.system(size: 11)).foregroundStyle(Theme.muted).help("Trae scripts") }
                    Text(skill.description).font(.system(size: 12)).foregroundStyle(Theme.muted).lineLimit(1)
                    Spacer()
                    if skill.status == .draft { Button("Activar") { model.activateSkill(skill) }.buttonStyle(OutlineButtonStyle(prominent: true)) }
                    Button { model.setSkill(skill, assigned: false, to: agent.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(Theme.muted).help("Quitar de este agente")
                }
                .padding(.vertical, 4)
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).panel(radius: 12)
    }

    private var tasksSection: some View {
        let tasks = model.tasks(agentId: agent.id)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Tareas programadas").font(.system(size: 14, weight: .semibold))
                Text("\(tasks.filter { $0.status == .active }.count) activas").font(Theme.mono()).foregroundStyle(Theme.muted)
                Spacer()
                Button("Nueva tarea") { creatingTask = true }.buttonStyle(OutlineButtonStyle(prominent: true)).disabled(agent.status != .active)
            }
            if tasks.isEmpty {
                Text("\(agent.name) solo trabaja cuando le hablas. Crea una tarea para que haga algo solo cada cierto tiempo y te avise si encuentra algo.")
                    .font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
            ForEach(tasks) { TaskRow(model: model, task: $0) }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).panel(radius: 12)
        .sheet(isPresented: $creatingTask) { TaskEditorSheet(model: model, agent: agent, task: nil) }
    }

    private var memory: some View {
        let notes = model.memories(agentId: agent.id)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Memoria").font(.system(size: 14, weight: .semibold))
                Text("\(notes.count) / \(AppDatabase.memoryLimit)").font(Theme.mono()).foregroundStyle(Theme.muted)
                Spacer()
                if !notes.isEmpty {
                    Button("Vaciar") { model.clearMemory(agentId: agent.id) }.buttonStyle(OutlineButtonStyle()).foregroundStyle(Theme.danger)
                }
            }
            if notes.isEmpty {
                Text("\(agent.name) aún no recuerda nada. Guarda notas cuando aprende algo y resume cada conversación al cerrarla.")
                    .font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
            ForEach(notes) { note in
                HStack(alignment: .top, spacing: 10) {
                    Text(note.createdAt.formatted(.dateTime.day().month(.abbreviated))).font(Theme.mono(10)).foregroundStyle(Theme.muted)
                        .frame(width: 52, alignment: .leading)
                    Text(note.text).font(.system(size: 13)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button { if let id = note.id { model.forgetMemory(agentId: agent.id, memoryId: id) } } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(Theme.muted).help("Olvidar").accessibilityLabel("Olvidar nota")
                }
                .padding(.vertical, 6)
                .overlay(alignment: .bottom) { Theme.border.frame(height: 1) }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).panel(radius: 12)
    }

    /// Guarda un cambio puntual sobre la versión actual del agente.
    private func save(_ change: (inout AgentDraft) -> Void) {
        var d = AgentDraft(agent: agent)
        change(&d)
        model.updateAgent(agent.id, draft: d)
    }
}

/// Campos editables de un agente (formulario de creación y edición).
struct AgentFields: View {
    @Binding var draft: AgentDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                field(String(localized: "Nombre")) { TextField("Analista de mercado", text: $draft.name) }
                field(String(localized: "Icono (SF Symbol)")) { TextField("person.crop.circle", text: $draft.icon) }.frame(width: 200)
            }
            field(String(localized: "Descripción")) { TextField("Para qué sirve este agente", text: $draft.description) }
            VStack(alignment: .leading, spacing: 6) {
                SectionLabel("Instrucciones")
                TextEditor(text: $draft.instructions)
                    .font(.system(size: 13)).scrollContentBackground(.hidden)
                    .padding(10).frame(minHeight: 220).panel(radius: 10)
            }
        }
    }

    private func field(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Interpolado para compilar tanto si SectionLabel recibe String como LocalizedStringKey.
            SectionLabel("\(label)")
            content().textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 32).panel(radius: 8)
        }
    }
}

/// Crear un agente: en blanco o desde una plantilla.
struct NewAgentSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var templateId: String?
    @State private var draft = AgentDraft(name: "", instructions: "")

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Nuevo agente").font(.system(size: 16, weight: .semibold))
            HStack(spacing: 8) {
                templateButton(nil, title: String(localized: "En blanco"), icon: "plus", summary: String(localized: "Defines tú su rol y sus reglas."))
                ForEach(AgentTemplate.all) { t in
                    templateButton(t.id, title: t.draft.name, icon: t.draft.icon, summary: t.summary)
                }
            }
            AgentFields(draft: $draft)
            HStack(spacing: 12) {
                SectionLabel("Proveedor")
                Picker("Proveedor", selection: Binding(get: { draft.provider }, set: { draft.selectProvider($0, codex: model.codexStatus) })) {
                    Text("Claude").tag(AgentProvider.claude)
                    Text("Codex").tag(AgentProvider.codex)
                }
                .labelsHidden().fixedSize()
                Spacer()
            }
            HStack(spacing: 12) {
                SectionLabel("Modelo")
                Picker("Modelo", selection: $draft.model) {
                    ForEach(AgentProvider.pickerModels(for: draft.provider, codex: model.codexStatus), id: \.id) { Text($0.label).tag($0.id) }
                }
                .labelsHidden().fixedSize()
                Toggle("Usar mi Chrome", isOn: $draft.browser).toggleStyle(.checkbox)
                    .disabled(!AgentCapabilities.of(provider: draft.provider, codexConnected: model.codexStatus?.connected == true).browser)
                Spacer()
            }
            if draft.provider == .codex && model.codexStatus?.connected != true {
                Text("Conecta la sesión de Codex en Ajustes para usar tu Chrome.")
                    .font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
            if let error = model.errorMessage { Text(error).font(.system(size: 12)).foregroundStyle(Theme.danger) }
            HStack {
                Text("También puedes pedirle a Frontbot que te proponga uno.").font(.system(size: 12)).foregroundStyle(Theme.muted)
                Spacer()
                Button("Cancelar") { dismiss() }.buttonStyle(OutlineButtonStyle())
                Button("Crear agente") {
                    model.errorMessage = nil
                    if model.createAgent(draft) != nil { dismiss() }
                }
                .buttonStyle(AccentButtonStyle()).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 640)
        .background(Theme.sidebar)
        .onAppear { model.errorMessage = nil }
        .onDisappear { model.errorMessage = nil }
    }

    private func templateButton(_ id: String?, title: String, icon: String, summary: String) -> some View {
        Button {
            templateId = id
            var next = AgentTemplate.all.first { $0.id == id }?.draft ?? AgentDraft(name: "", instructions: "")
            next.provider = draft.provider
            next.model = draft.model
            draft = next
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) { Image(systemName: icon); Text(title).font(.system(size: 13, weight: .medium)) }
                Text(summary).font(.system(size: 11)).foregroundStyle(Theme.muted).lineLimit(3).multilineTextAlignment(.leading)
            }
            .padding(12).frame(maxWidth: .infinity, minHeight: 78, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 10).fill(templateId == id ? Theme.selected : Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(templateId == id ? Theme.accent : Theme.border))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
