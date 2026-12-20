import SwiftUI

enum BuildOnboardingDraftScope {
    static var verificationID: UUID? {
        #if DEBUG
        ProcessInfo.processInfo.environment["GITKITTIE_BUILD_UI_DRAFT"].flatMap(UUID.init(uuidString:))
        #else
        nil
        #endif
    }

    static var verificationProjectURL: URL? {
        guard let verificationID,
              let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true) else { return nil }
        return support.appending(path: "VerificationProject-" + verificationID.uuidString + ".json")
    }

    static var verificationColorScheme: ColorScheme? {
        guard verificationID != nil,
              ProcessInfo.processInfo.environment["GITKITTIE_BUILD_UI_DARK"] == "1" else { return nil }
        return .dark
    }

    static func usageKey(projectOnly: Bool) -> String {
        if let verificationID { return "build.uiDraftUsage." + verificationID.uuidString }
        return projectOnly ? "build.newProjectIdeaUsage" : "build.initialIdeaUsage"
    }
}

enum BuildAccount: String, CaseIterable, Identifiable {
    case chatGPT = "ChatGPT"
    case apple = "Apple Account"
    case github = "GitHub"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .chatGPT: "sparkles"
        case .apple: "iphone"
        case .github: "point.3.connected.trianglepath.dotted"
        }
    }

    var purpose: String {
        switch self {
        case .chatGPT: "Use Codex to explore your idea, plan the app, and make changes to your project."
        case .apple:
            #if BARISTORE_RUNTIME
            "Connect an Apple Account for development signing when you’re ready to install a test build."
            #else
            "Learn how to connect an Apple developer account when you’re ready to sign or publish an exported project."
            #endif
        case .github: "Connect GitHub for version history and backups. You’ll choose a repository when you create a project."
        }
    }
}


struct BuildOnboarding<Accounts: View, Repository: View>: View {
    private enum Step: Int, CaseIterable {
        case welcome, chatGPT, apple, github, idea, features, architecture, appearance, customize, icon, review, repository

        var account: BuildAccount? {
            switch self {
            case .chatGPT: .chatGPT
            case .apple: .apple
            case .github: .github
            default: nil
            }
        }

        var label: String {
            if let account { return account.rawValue }
            switch self {
            case .welcome: return "GitKittie Build"
            case .idea: return "The Idea"
            case .features: return "What It Does"
            case .architecture: return "Architecture"
            case .appearance: return "How It Looks"
            case .customize: return "Customize Appearance"
            case .icon: return "App Icon"
            case .review: return "Review the Plan"
            case .repository: return "Starter Kit & Repository"
            default: return "Connect Accounts"
            }
        }
    }

    @State private var step: Step = .welcome
    @State private var title = ""
    @State private var idea = ""
    @State private var showsConversation = false
    @State private var conversationDraft: String?
    @State private var restoredDraft = false
    @State private var finishedDraft = false
    @State private var draftSaveTask: Task<Void, Never>?
    @State private var draftPersistenceError: String?
    @State private var asksDiscardDraft = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var features = ""
    @State private var proposedFeatures: [String] = []
    @State private var selectedFeatures: Set<String> = []
    @State private var openQuestions: [String] = []
    @State private var answers: [String: String] = [:]
    @State private var architecture = ""
    @State private var icon: Data?
    @State private var appearance = ""
    @State private var designConversation: [DesignExchange] = []
    @State private var designFeedback = ""
    @State private var designProposal: AppDesignDraft?
    @State private var designFailed = false
    @State private var designApproved = false
    @State private var customization = BuildAppearance.standard
    @State private var visualDirection: BuildVisualDirection?
    @State private var brief = ""
    @State private var followUp = ""
    @State private var hasDraft = false
    @State private var suggestedTickets: [SuggestedProjectTicket] = []
    @State private var includesTickets = true
    @State private var repositoryID: String?
    @State private var starterKit = BuildStarterKit.independentNotebook
    @State private var automaticBackup = false
    var projectOnly = false
    let workflow: ProjectWorkflow
    let busy: Bool
    let signedIn: Bool
    var cancel: (() -> Void)? = nil
    let refine: (String, @escaping (AppIdeaDraft?) -> Void) -> Void
    let generateIcon: (String, @escaping (Data?) -> Void) -> Void
    let design: (String, @escaping (AppDesignDraft?) -> Void) -> Void
    let discuss: (String, @escaping (IdeaConversationReply?) -> Void) -> Void
    var cancelDiscussion: () -> Void = {}
    var restoreRepository: (String?) -> Void = { _ in }
    var openDraft: (Bool) -> Void = { _ in }
    var resetDraftUsage: () -> Void = {}
    var draftError: () -> String? = { nil }
    let finish: (String, String, String, String?, BuildStarterKit, BuildAppearance, Data?, [SuggestedProjectTicket], Bool) -> Bool
    @ViewBuilder let accountPanel: (BuildAccount) -> Accounts
    @ViewBuilder let repository: (@escaping (String?) -> Void) -> Repository
    @State private var refinementFailed = false

    var body: some View {
        NavigationStack {
            Group {
                if step == .welcome {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            Image("GitKittieMark")
                                .resizable().renderingMode(.template).scaledToFit()
                                .frame(width: 52, height: 52).foregroundStyle(Theme.accentFill)
                                .accessibilityHidden(true)
                            Text("From idea to iPhone app")
                                .font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                            Label("Connect the accounts you want to use.", systemImage: "person.crop.circle")
                            Label("Shape the idea, features, and design with Codex.", systemImage: "lightbulb")
                            Label("Pick a starter kit and where to keep your project.", systemImage: "folder")
                            NavigationLink("Privacy and Data Use") { BuildDataUseView() }
                            NavigationLink("Open Source Licenses") { OpenSourceNoticesView() }
                        }
                        .frame(maxWidth: 540, alignment: .leading).padding(24).frame(maxWidth: .infinity)
                    }
                    .background(Theme.window.ignoresSafeArea())
                } else {
                    Form {
                        Group {
                        Section { ProgressView(value: Double(step.rawValue - firstStep.rawValue + 1),
                                               total: Double(Step.repository.rawValue - firstStep.rawValue + 1)) {
                            Text("Step \(step.rawValue - firstStep.rawValue + 1) of \(Step.repository.rawValue - firstStep.rawValue + 1)")
                        } }
                        if let account = step.account {
                            Section {
                                Label(account.purpose, systemImage: account.symbol)
                            }
                            accountPanel(account)
                        } else {
                            projectStep
                            if busy, let message = draftError() { Section { Text(message).foregroundStyle(.secondary) } }
                            if let draftPersistenceError { Section { Text(draftPersistenceError).foregroundStyle(.secondary) } }
                        }
                        }
                        .themedRows()
                    }
                    .themedList()
                    .scrollDismissesKeyboard(.interactively)
                    .id(step)
                }
            }
            .navigationTitle(step.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let cancel, projectOnly {
                    ToolbarItem(placement: .confirmationAction) { Button("Save & Close", action: cancel).disabled(busy) }
                }
                if step != firstStep {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Back", systemImage: "chevron.left") {
                            if let previous = Step(rawValue: step.rawValue - 1) { step = previous }
                        }
                        .disabled(busy)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button(action: advance) {
                    Text(step == .repository ? "Create Project" : "Continue")
                        .frame(maxWidth: 480).frame(minHeight: 34)
                }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accentFill)
                    .disabled(busy || (step == .idea && idea.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                   || (step == .customize && !customization.hasValidAccent)
                                   || (step == .review && !LocalBuildProof.supportsTitle(title)))
                    .frame(maxWidth: .infinity).padding()
                    .background(Theme.bar.ignoresSafeArea(edges: .bottom))
            }
        }
        .tint(Theme.accentText)
        .preferredColorScheme(BuildOnboardingDraftScope.verificationColorScheme)
        .sheet(isPresented: $showsConversation) {
            IdeaConversationView(initialIdea: conversationDraft ?? idea, request: discuss, requestError: draftError, cancelRequest: cancelDiscussion, saveDraft: { conversationDraft = $0 }) { summary in
                conversationDraft = nil
                idea = summary
                proposedFeatures = []
                selectedFeatures = []
                architecture = ""
                brief = ""
                hasDraft = false
            }
        }
        .onAppear { restoreDraft() }
        .onChange(of: persistedDraft) { _, snapshot in
            guard restoredDraft, !finishedDraft else { return }
            draftSaveTask?.cancel()
            draftSaveTask = Task {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                saveDraft(snapshot)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background && restoredDraft && !finishedDraft { saveDraft(persistedDraft) }
        }
        .onDisappear {
            draftSaveTask?.cancel()
            if restoredDraft && !finishedDraft { saveDraft(persistedDraft) }
        }
        .confirmationDialog("Start over with a blank idea?", isPresented: $asksDiscardDraft, titleVisibility: .visible) {
            Button("Discard Draft", role: .destructive) {
                resetDraftUsage()
                applyPersistedDraft(OnboardingDraft(step: projectOnly ? Step.idea.rawValue : Step.welcome.rawValue))
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var firstStep: Step { projectOnly ? .idea : .welcome }

    @ViewBuilder private var projectStep: some View {
        switch step {
        case .idea:
            Section {
                TextField("The problem or idea you want to explore", text: $idea, axis: .vertical).lineLimit(4...9)
                    .accessibilityIdentifier("build.onboarding.idea")
                DictationButton(text: $idea, identifier: "dictateAppIdea", appName: "GitKittie Build", title: "Dictate Your Idea")
                Button(conversationDraft == nil ? "Talk Through Your Idea" : "Resume Idea Conversation", systemImage: "waveform") { showsConversation = true }
                    .disabled(busy || !signedIn)
                TextField("Working name (optional)", text: $title)
                    .accessibilityIdentifier("build.onboarding.name")
                if !idea.isEmpty || conversationDraft != nil {
                    Button("Start Over", role: .destructive) { asksDiscardDraft = true }.disabled(busy)
                }
            } header: {
                Text("Who is this for?")
            } footer: {
                Text("Think about a specific person and a moment when this app would help them. A rough idea is enough to start.")
                if !signedIn { Text("Connect ChatGPT and allow Codex data sharing to talk through your idea with Codex.") }
            }
        case .features:
            Section {
                TextField("What should someone be able to do first?", text: $features, axis: .vertical).lineLimit(4...9)
                DictationButton(text: $features, identifier: "dictateAppFeatures", appName: "GitKittie Build", title: "Dictate Features")
                Button(proposedFeatures.isEmpty ? "Explore Idea with Codex" : "Revise Feature Suggestions", systemImage: "sparkles") {
                    refinementFailed = false
                    refine("Propose a focused list of candidate features and clarification questions. Leave architecture empty until the features are approved.\n\n" + ideaNotes) { draft in
                        guard let draft else { refinementFailed = true; return }
                        if title.isEmpty, LocalBuildProof.supportsTitle(draft.name) { title = draft.name }
                        hasDraft = false
                        brief = ""
                        suggestedTickets = []
                        architecture = ""
                        proposedFeatures = uniqueSuggestions(draft.features)
                        selectedFeatures = Set(proposedFeatures)
                        openQuestions = uniqueSuggestions(draft.questions)
                    }
                }
                .disabled(busy || !signedIn)
                if busy { ProgressView("Exploring your idea…") }
                if refinementFailed { Text(draftError() ?? "Codex could not propose features. Try again.").foregroundStyle(.secondary) }
            } header: {
                Text("The First Useful Version")
            } footer: {
                Text("Describe what happens when someone opens the app, what they tap, and the result they should get.")
            }
            if !proposedFeatures.isEmpty {
                Section("Features to Include") {
                    ForEach(proposedFeatures, id: \.self) { feature in
                        Toggle(feature, isOn: Binding(get: { selectedFeatures.contains(feature) }, set: { include in
                            if include { selectedFeatures.insert(feature) } else { selectedFeatures.remove(feature) }
                            architecture = ""
                        }))
                    }
                }
            }
            if !openQuestions.isEmpty {
                Section("Clarify Your Idea") {
                    ForEach(openQuestions, id: \.self) { question in
                        VStack(alignment: .leading) {
                            Text(question).font(.subheadline)
                            TextField("Your answer", text: Binding(get: { answers[question, default: ""] }, set: {
                                answers[question] = $0
                                architecture = ""
                            }), axis: .vertical)
                        }
                    }
                }
            }
        case .architecture:
            Section("Approved Features") {
                ForEach(proposedFeatures.filter { selectedFeatures.contains($0) }, id: \.self) { feature in
                    Label(feature, systemImage: "checkmark.circle.fill").foregroundStyle(Theme.accentText)
                }
                if !features.isEmpty { Text(features) }
                if features.isEmpty && selectedFeatures.isEmpty { Text(idea) }
            }
            Section("Architecture Plan") {
                Button(architecture.isEmpty ? "Generate Architecture with Codex" : "Revise Architecture", systemImage: "sparkles") {
                    refinementFailed = false
                    refine("Generate the architecture for the approved features below. Include screen flows, data model, persistence, implementation boundaries and testable acceptance criteria. Exclude unselected features.\n\n" + ideaNotes) { draft in
                        guard let draft else { refinementFailed = true; return }
                        applyDraft(draft)
                        architecture = draft.architecture
                    }
                }
                .disabled(busy || !signedIn)
                if busy { ProgressView("Planning architecture…") }
                if refinementFailed { Text(draftError() ?? "Codex could not generate an architecture. Try again.").foregroundStyle(.secondary) }
                TextField("Screens, data, navigation, and implementation plan", text: $architecture, axis: .vertical)
                    .lineLimit(6...15)
            }
        case .appearance:
            Section {
                BuildVisualDirectionPicker(direction: $visualDirection)
            } header: {
                Text("Visual Direction")
            } footer: {
                Text("Pick a starting point or describe your own direction below.")
            }
            Section("Your Design Ideas") {
                TextField("Colors, layout, mood, or apps you like", text: $appearance, axis: .vertical).lineLimit(3...8)
                DictationButton(text: $appearance, identifier: "dictateDesignIdeas", appName: "GitKittie Build", title: "Dictate Design Ideas")
            }
            Section {
                ForEach(designConversation) { exchange in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(exchange.request).font(.subheadline).foregroundStyle(.secondary)
                        Text(exchange.response)
                        if !exchange.question.isEmpty { Text(exchange.question).font(.subheadline.weight(.semibold)) }
                    }
                }
                if let designProposal {
                    Text(designProposal.direction).font(.subheadline)
                    Text(designProposal.appearance.notes).font(.footnote)
                    Button(designApproved ? "Design Applied" : "Use This Design", systemImage: designApproved ? "checkmark.circle.fill" : "checkmark.circle") {
                        appearance = designProposal.direction
                        customization = designProposal.appearance
                        visualDirection = nil
                        designApproved = true
                    }
                    .disabled(designApproved)
                    TextField("What would you change?", text: $designFeedback, axis: .vertical)
                        .lineLimit(2...5)
                    DictationButton(text: $designFeedback, identifier: "dictateDesignFeedback", appName: "GitKittie Build", title: "Dictate Design Feedback")
                }
                Button(designProposal == nil ? "Explore Design with Codex" : "Continue Design Conversation", systemImage: "sparkles") {
                    requestDesign()
                }
                .disabled(busy || !signedIn || (designProposal != nil && designFeedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                if busy { ProgressView("Exploring design…") }
                if designFailed { Text(draftError() ?? "Codex could not prepare a design. Try again.").foregroundStyle(.secondary) }
                if !signedIn { Text("Connect ChatGPT to explore design with Codex.").font(.footnote) }
            } header: {
                Text("Design with Codex (Optional)")
            } footer: {
                Text("Discuss layouts, navigation, typography and color. Approve a proposal or continue with your own choices and SwiftUI defaults.")
            }
            if let designProposal {
                BuildAppearanceOptions(appearance: .constant(designProposal.appearance), previewOnly: true)
            }
        case .customize:
            if let visualDirection {
                Section {
                    Button("Apply Suggested Colors and Type", systemImage: "paintpalette") {
                        customization = visualDirection.suggestedAppearance
                    }
                }
            }
            BuildAppearanceOptions(appearance: $customization)
        case .icon:
            ProjectIconEditor(icon: $icon, busy: busy, signedIn: signedIn) { direction, completion in
                generateIcon(ideaNotes + "\n\nIcon direction: " + direction, completion)
            }
            .onAppear {
                if icon == nil { icon = try? ProjectIcon.defaultPNG() }
            }
        case .review:
            Section {
                Button(hasDraft ? "Revise Plan with Codex" : "Draft a Plan with Codex", systemImage: "sparkles") {
                    refinementFailed = false
                    let notes = hasDraft ? "\(ideaNotes)\n\n## Current draft\n\(brief)\n\n## User feedback\n\(followUp)" : ideaNotes
                    refine(notes) { draft in
                        guard let draft else { refinementFailed = true; return }
                        applyDraft(draft)
                        if !draft.architecture.isEmpty { architecture = draft.architecture }
                        followUp = ""
                    }
                }
                .disabled(busy || !signedIn)
                if busy { ProgressView("Codex is drafting your plan…") }
                if !signedIn { Text("Connect ChatGPT in Accounts to have Codex draft a plan.") }
                if refinementFailed { Text(draftError() ?? "Codex couldn’t draft a plan. You can try again or edit it yourself.") }
            }
            Section("Project Brief") {
                TextField("App name", text: $title)
                TextField("Project brief", text: $brief, axis: .vertical).lineLimit(6...18)
            }
            if !suggestedTickets.isEmpty {
                Section("Suggested Tickets") {
                    Toggle("Add Tickets to the Project Board", isOn: $includesTickets)
                    if includesTickets {
                        ForEach(suggestedTickets.prefix(8).enumerated(), id: \.offset) { _, ticket in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(ticket.title)
                                Text(ticket.details).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if hasDraft {
                Section("Refine the Plan") {
                    TextField("Answer open questions or describe what to change", text: $followUp, axis: .vertical)
                        .lineLimit(3...8)
                }
            }
        case .repository:
            Section {
                if BuildStarterKit.allCases.count == 1 {
                    LabeledContent("Template", value: starterKit.name)
                } else {
                    Picker("Template", selection: $starterKit) {
                        ForEach(BuildStarterKit.allCases) { Text($0.name).tag($0) }
                    }
                }
                Text(starterKit.requiresDevelopmentSDK
                     ? "Creates an editable SwiftUI and XcodeGen project. Local compilation requires a compatible iPhoneOS SDK."
                     : "Builds on this iPhone with the bundled open Swift compiler and native UI runtime. The experimental runtime supports the template's controls and navigation.")
                    .font(.footnote).foregroundStyle(.secondary)
            } header: {
                Text("Starter Kit")
            } footer: {
                #if BARISTORE_RUNTIME
                Text("After you create the project, use Build & Run at the top of its workspace to compile and install it.")
                #endif
            }
            repository { repositoryID = $0 }
            if repositoryID != nil {
                Section {
                    Toggle("Automatically Back Up to Git", isOn: $automaticBackup)
                } footer: {
                    Text("Saves the starter, project docs, and tickets to a project branch. You can choose a separate tasks repository in Agent Settings.")
                }
            }
            if let error = workflow.error { Section { Text(error) } }
        default:
            EmptyView()
        }
    }

    private struct OnboardingDraft: Codable, Equatable {
        var step: Int
        var title: String = ""
        var idea: String = ""
        var conversationDraft: String? = nil
        var features: String = ""
        var proposedFeatures: [String] = []
        var selectedFeatures: Set<String> = []
        var openQuestions: [String] = []
        var answers: [String: String] = [:]
        var architecture: String = ""
        var icon: Data? = nil
        var appearance: String = ""
        var designConversation: [DesignExchange] = []
        var designFeedback: String = ""
        var designProposal: AppDesignDraft? = nil
        var designApproved: Bool = false
        var customization: BuildAppearance = .standard
        var visualDirection: BuildVisualDirection? = nil
        var brief: String = ""
        var followUp: String = ""
        var hasDraft: Bool = false
        var suggestedTickets: [SuggestedProjectTicket] = []
        var includesTickets: Bool = true
        var repositoryID: String? = nil
        var starterKit: BuildStarterKit = .independentNotebook
        var automaticBackup: Bool = false
    }

    private func draftURL() throws -> URL {
        let files = FileManager.default
        let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = support.appending(path: "OnboardingDrafts", directoryHint: .isDirectory)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        if let verificationID = BuildOnboardingDraftScope.verificationID {
            return directory.appending(path: "ui-draft-" + verificationID.uuidString + ".json")
        }
        return directory.appending(path: projectOnly ? "new-project.json" : "initial-setup.json")
    }

    private var persistedDraft: OnboardingDraft {
        OnboardingDraft(step: step.rawValue,
                        title: title,
                        idea: idea,
                        conversationDraft: conversationDraft,
                        features: features,
                        proposedFeatures: proposedFeatures,
                        selectedFeatures: selectedFeatures,
                        openQuestions: openQuestions,
                        answers: answers,
                        architecture: architecture,
                        icon: icon,
                        appearance: appearance,
                        designConversation: designConversation,
                        designFeedback: designFeedback,
                        designProposal: designProposal,
                        designApproved: designApproved,
                        customization: customization,
                        visualDirection: visualDirection,
                        brief: brief,
                        followUp: followUp,
                        hasDraft: hasDraft,
                        suggestedTickets: suggestedTickets,
                        includesTickets: includesTickets,
                        repositoryID: repositoryID,
                        starterKit: starterKit,
                        automaticBackup: automaticBackup)
    }

    private func applyPersistedDraft(_ draft: OnboardingDraft) {
        if let savedStep = Step(rawValue: draft.step), savedStep.rawValue >= firstStep.rawValue { step = savedStep }
        else { step = firstStep }
        title = draft.title
        idea = draft.idea
        conversationDraft = draft.conversationDraft
        features = draft.features
        proposedFeatures = draft.proposedFeatures
        selectedFeatures = draft.selectedFeatures
        openQuestions = draft.openQuestions
        answers = draft.answers
        architecture = draft.architecture
        icon = draft.icon
        appearance = draft.appearance
        designConversation = draft.designConversation
        designFeedback = draft.designFeedback
        designProposal = draft.designProposal
        designApproved = draft.designApproved
        customization = draft.customization
        visualDirection = draft.visualDirection
        brief = draft.brief
        followUp = draft.followUp
        hasDraft = draft.hasDraft
        suggestedTickets = draft.suggestedTickets
        includesTickets = draft.includesTickets
        repositoryID = draft.repositoryID
        starterKit = draft.starterKit
        automaticBackup = draft.automaticBackup
        restoreRepository(repositoryID)
    }

    private func restoreDraft() {
        guard !restoredDraft else { return }
        defer { restoredDraft = true }
        step = firstStep
        openDraft(projectOnly)
        do {
            let url = try draftURL()
            if FileManager.default.fileExists(atPath: url.path) {
                applyPersistedDraft(try JSONDecoder().decode(OnboardingDraft.self, from: Data(contentsOf: url)))
            }
        } catch { draftPersistenceError = "Could not restore the saved draft. \(error.localizedDescription)" }
    }

    private func saveDraft(_ snapshot: OnboardingDraft) {
        guard !finishedDraft else { return }
        do {
            try JSONEncoder().encode(snapshot).write(to: draftURL(), options: .atomic)
            draftPersistenceError = nil
        } catch { draftPersistenceError = "Could not save this draft. \(error.localizedDescription)" }
    }

    private func uniqueSuggestions(_ suggestions: [String]) -> [String] {
        var seen = Set<String>()
        return suggestions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private var ideaNotes: String {
        let style = visualDirection.map { $0.name + ". " + $0.description } ?? ""
        let design = [style, appearance, customization.notes].filter { !$0.isEmpty }.joined(separator: "\n")
        let reviewedFeatures = proposedFeatures.filter { selectedFeatures.contains($0) }.map { "- " + $0 }.joined(separator: "\n")
        let excludedFeatures = proposedFeatures.filter { !selectedFeatures.contains($0) }.map { "- " + $0 }.joined(separator: "\n")
        let clarification = openQuestions.compactMap { question -> String? in
            guard let answer = answers[question], !answer.isEmpty else { return nil }
            return question + "\n" + answer
        }.joined(separator: "\n\n")
        return [("Idea and audience", idea), ("First features", features), ("Approved feature list", reviewedFeatures), ("Excluded features", excludedFeatures),
                ("User clarification", clarification), ("Architecture", architecture), ("Visual direction", design)]
            .filter { !$0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { "## \($0.0)\n\($0.1)" }.joined(separator: "\n\n")
    }

    private func requestDesign() {
        let feedback = designFeedback.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = feedback.isEmpty ? "Suggest a visual direction for my app." : feedback
        let history = designConversation.map { "User: \($0.request)\nCodex: \($0.response)\nQuestion: \($0.question)" }.joined(separator: "\n\n")
        designFailed = false
        design(ideaNotes + "\n\nDesign conversation:\n" + history + "\n\nUser: " + request) { draft in
            guard let draft else { designFailed = true; return }
            designConversation.append(DesignExchange(request: request, response: draft.reply, question: draft.question))
            designProposal = draft
            designApproved = false
            designFeedback = ""
        }
    }

    private func advance() {
        if step == .repository {
            let approvedBrief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = approvedBrief.isEmpty || approvedBrief == ideaNotes ? ideaNotes : ideaNotes + "\n\n## Approved brief\n" + approvedBrief
            if finish(title, notes, architecture, repositoryID, starterKit, customization, icon, includesTickets ? suggestedTickets : [], automaticBackup) {
                finishedDraft = true
                draftSaveTask?.cancel()
                if let url = try? draftURL(), FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: url) }
            }
        } else if let next = Step(rawValue: step.rawValue + 1) {
            if next == .review && brief.isEmpty { brief = ideaNotes }
            step = next
        }
    }

    private func applyDraft(_ draft: AppIdeaDraft) {
        if title.isEmpty, LocalBuildProof.supportsTitle(draft.name) { title = draft.name }
        brief = draft.brief
        suggestedTickets = draft.tickets
        hasDraft = true
    }
}

struct AppIdeaDraft: Decodable {
    let name: String
    let brief: String
    let tickets: [SuggestedProjectTicket]
    let features: [String]
    let questions: [String]
    let architecture: String
}

struct DesignExchange: Identifiable, Codable, Equatable {
    var id = UUID()
    let request: String
    let response: String
    let question: String
}

struct AppDesignDraft: Codable, Equatable {
    let reply: String
    let question: String
    let direction: String
    let appearance: BuildAppearance

    static let schema = """
        {"type":"object","properties":{"reply":{"type":"string"},"question":{"type":"string"},
        "direction":{"type":"string"},"appearance":{"type":"object","properties":{
        "accentHex":{"type":"string"},"typeface":{"type":"string","enum":["system","rounded","serif","monospaced"]},
        "mode":{"type":"string","enum":["system","light","dark"]},"sizing":{"type":"string","enum":["standard","compact","spacious"]},
        "corners":{"type":"string","enum":["standard","subtle","rounded"]}},
        "required":["accentHex","typeface","mode","sizing","corners"],"additionalProperties":false}},
        "required":["reply","question","direction","appearance"],"additionalProperties":false}
        """
}
