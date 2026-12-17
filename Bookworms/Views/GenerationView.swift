import SwiftUI

#if os(iOS)
    import UIKit
#endif

/// The **Spines** tab, on paper: a bindery shelf of the latest designed spines
/// (`BinderyHeader`), generator progress with a gauge of the library's designs, the models that
/// made the saved designs (`SavedDesigns`), the model this device designs with and its quota,
/// and the charging preference. The toolbar opens the Hardcover account sheet, which shows where the library comes
/// from and when it last synced; on the iPhone, a gear opens it as **Settings**, with the app's
/// settings after the account. A spine on the shelf opens its book's details.
struct GenerationView: View {
    @Environment(AppModel.self) private var model
    @Environment(GenerationController.self) private var generation
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsAccount = false
    @State private var confirmsRedesignAll = false
    @AppStorage(GenerationController.redesignsReaderEditsKey) private var redesignsReaderEdits =
        false
    /// Whether **Redesign all spines** asks the reader to choose another model first, because
    /// Apple's models are chosen.
    @State private var asksForOtherModel = false
    /// The book IDs pushed onto the tab's stack. On the Mac every section's stack shares the
    /// split view's detail column, so this has Library's and Desk's type: a `NavigationPath` here
    /// makes SwiftUI trap when it compares the two after a section switch.
    @State private var path: [Int] = []
    #if os(macOS)
        @Environment(\.openSettings) private var openSettings
        @AppStorage(SettingsPane.key) private var settingsPane = SettingsPane.general
    #endif
    #if os(iOS)
        /// This app's Background App Refresh status. iOS refuses the charging task while it is
        /// off, so the view rereads it on appearance, on return to the foreground, and when it
        /// changes.
        @State private var backgroundRefresh = UIBackgroundRefreshStatus.available
        @State private var showsSettings = false
    #endif

    /// The **Solid cover spines** setting, on where `AppModel.coverEdges` is off.
    private var solidSpines: Binding<Bool> {
        Binding(get: { !model.coverEdges }, set: { model.coverEdges = !$0 })
    }

    var body: some View {
        @Bindable var model = model
        @Bindable var generation = generation
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
                Form {
                    progress
                    // A library with no designs yet has nothing to count.
                    if model.library?.designs.isEmpty == false {
                        SavedDesigns().id(SavedDesigns.scrollID)
                    }
                    designModel
                    Section {
                        // Each book's **Spine design** card overrides these for that book.
                        Toggle("Solid cover spines", isOn: solidSpines)
                        Toggle("Match series spines", isOn: $model.matchSeriesSpines)
                    }
                    Section {
                        Toggle(isOn: $generation.generatesWhileCharging) {
                            HStack(spacing: 6) {
                                Text(Self.chargingLabel)
                                InfoButton("About \(Self.chargingLabel.lowercased())") {
                                    Text(Self.chargingFooter)
                                }
                            }
                        }
                    } footer: {
                        // A warning stays in view: it says why the toggle does nothing.
                        if generation.generatesWhileCharging, let warning = backgroundRefreshWarning
                        {
                            Text(warning)
                        }
                    }
                }
                // The first section has no header, so the default top margin reads as a gap. Share
                // uses the same margin.
                .contentMargins(.top, 4, for: .scrollContent)
                #if DEBUG
                    // `-BookwormsSpinesScroll YES` scrolls **Saved designs** to the top a second after
                    // the tab appears, for Simulator checks of the sections under the shelf.
                    .task {
                        guard UserDefaults.standard.bool(forKey: "BookwormsSpinesScroll") else {
                            return
                        }
                        try? await Task.sleep(for: .seconds(1))
                        proxy.scrollTo(SavedDesigns.scrollID, anchor: .top)
                    }
                #endif
                .scrollContentBackground(.hidden)
                .background { PaperGround().ignoresSafeArea() }
                .navigationDestination(for: Int.self) { id in
                    // Book details stand in the walnut room, which is dark in both appearances.
                    PushedBookDetail(id: id, tab: .spines)
                        .environment(\.colorScheme, .dark)
                        #if os(iOS)
                            .toolbarColorScheme(.dark, for: .navigationBar)
                        #endif
                        .tint(ShelfPalette.lamp)
                }
                .navigationTitle("Spines")
                // The tab bar already names the tab, so an inline title leaves the form more room.
                .navigationBarTitleDisplayMode(.inline)
                #if os(iOS)
                    // The Mac's sidebar holds the account in every section (`SidebarAccount`).
                    .toolbar {
                        let control = AccountControl(model)
                        // The gear opens Settings whatever the sign-in, so the prompt stands
                        // beside it.
                        if control.isPrompt {
                            ToolbarItem(placement: .topBarTrailing) { accountButton(control) }
                            ToolbarSpacer(.fixed, placement: .topBarTrailing)
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Settings", systemImage: "gearshape") { showsSettings = true }
                            .badge(control.needsAttention ? Text("!") : nil)
                            .accessibilityValue(control.needsAttention ? "Needs attention" : "")
                        }
                    }
                #endif
                .sheet(isPresented: $showsAccount) { HardcoverAccountView() }
                .task { await generation.refreshModelStatus() }
                #if os(iOS)
                    .sheet(isPresented: $showsSettings) {
                        HardcoverAccountView(showsSettings: true)
                    }
                    .task { backgroundRefresh = UIApplication.shared.backgroundRefreshStatus }
                    .onChange(of: scenePhase) { _, phase in
                        if phase == .active {
                            backgroundRefresh = UIApplication.shared.backgroundRefreshStatus
                        }
                    }
                    .onReceive(
                        NotificationCenter.default.publisher(
                            for: UIApplication.backgroundRefreshStatusDidChangeNotification)
                    ) { _ in
                        backgroundRefresh = UIApplication.shared.backgroundRefreshStatus
                    }
                #endif
                #if DEBUG
                    // For Simulator checks, `-BookwormsShowAccount YES` opens the gear's Settings
                    // on the iPhone and the account sheet on the Mac, where
                    // `-BookwormsShowSettings YES` opens the Settings window.
                    .onAppear {
                        if UserDefaults.standard.bool(forKey: "BookwormsShowAccount") {
                            #if os(iOS)
                                showsSettings = true
                            #else
                                showsAccount = true
                            #endif
                        }
                        #if os(macOS)
                            if UserDefaults.standard.bool(forKey: "BookwormsShowSettings") {
                                openSettings()
                            }
                        #endif
                    }
                #endif
            }
        }
    }

    #if os(macOS)
        private static let chargingLabel = "Generate while idle"
        /// Also the footer of the same toggle in Settings.
        static let chargingFooter =
            "Bookworms designs new spines while this Mac is idle and plugged in, even with its window closed. When this is off, it designs them only when you ask."
        private static let redesignAllAlertTitle = "Choose another model first"
        private static let redesignAllAlertMessage =
            "Redesign all spines uses Bookworms, Anthropic, OpenAI, Google Gemini, or an OpenAI-compatible endpoint. Choose one under Choose model."
    #else
        private static let chargingLabel = "Generate while charging"
        private static let chargingFooter =
            "Bookworms designs new spines while this iPhone is charging, usually overnight. When this is off, it designs them only when you ask."
        private static let redesignAllAlertTitle = "Choose a cloud model first"
        private static let redesignAllAlertMessage =
            "Redesign all spines uses Anthropic, OpenAI, Google Gemini, or an OpenAI-compatible endpoint. Choose one under Choose model."
    #endif

    /// Why the charging task cannot run, when Background App Refresh is off for this app. The
    /// Mac has no such setting.
    private var backgroundRefreshWarning: String? {
        #if os(iOS)
            switch backgroundRefresh {
            case .denied:
                "Turn on Background App Refresh for Bookworms in \(ThisDevice.settingsApp) to generate while charging."
            case .restricted:
                "Background App Refresh is restricted on this iPhone, so Bookworms designs spines only when you ask."
            default: nil
            }
        #else
            nil
        #endif
    }

    /// The **Generation** section: the run's progress or the last run's outcome and time, the
    /// gauge of the library's designs, the run's message, and the buttons that start and stop
    /// runs. The details that don't need the reader's attention wait behind an info button
    /// (`GenerationInfo`).
    private var progress: some View {
        let status = generation.status
        return Section {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                runProgress(status).frame(maxWidth: .infinity, alignment: .leading)
                GenerationInfo()
            }
            if model.library != nil { DesignGauge() }
            if let error = status.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
            if generation.canStop {
                Button("Stop", role: .destructive) { generation.stop() }
            } else {
                Button("Generate now") { generation.generateNow() }
                    .disabled(status.isRunning)
            }
            // Only a library with designs has spines to design anew.
            if model.library?.designs.isEmpty == false {
                Button("Redesign all spines…") {
                    if SpineDesigner.current.provider == .apple {
                        asksForOtherModel = true
                    } else {
                        confirmsRedesignAll = true
                    }
                }
                .disabled(status.isRunning)
                .confirmationDialog(
                    "Redesign all spines with \(Self.redesignModelName)?",
                    isPresented: $confirmsRedesignAll, titleVisibility: .visible
                ) {
                    Button("Redesign All Spines") { generation.redesignAll() }
                } message: {
                    Text(Self.redesignMessage)
                }
                .alert(Self.redesignAllAlertTitle, isPresented: $asksForOtherModel) {
                    Button("OK") {}
                } message: {
                    Text(Self.redesignAllAlertMessage)
                }
                Toggle("Redesign hand-edited books", isOn: $redesignsReaderEdits)
                    .disabled(status.isRunning)
            }
        } header: {
            // The shelf heads the section, because the Mac's grouped form draws a card behind
            // a section's rows, and an empty section of its own changes the next header's style.
            VStack(alignment: .leading, spacing: 12) {
                BinderyHeader(path: $path, showsAccount: $showsAccount)
                Text("Generation").bookHeading()
            }
        }
    }

    /// The model that **Redesign all spines** and a **Saved designs** row's redesign design
    /// with: the chosen provider's (`SpineWorker.reconcile(mode:redesigning:redesigningLibrary:)`).
    static var redesignModelName: String {
        ModelTier.backup.name(backup: SpineDesigner.current)
    }

    /// The message of a library redesign's confirmation, which says whether the spines the
    /// reader customized stay (**Redesign hand-edited books**,
    /// `GenerationController.redesignsReaderEditsKey`).
    static var redesignMessage: String {
        let edits =
            UserDefaults.standard.bool(forKey: GenerationController.redesignsReaderEditsKey)
            ? "Spines you customized are redesigned too."
            : "Spines you customized stay as they are."
        let cost =
            SpineDesigner.current.provider == .bookworms
            ? "Designs run locally on this Mac." : "Each spine costs about one request."
        return "\(edits) \(cost)"
    }

    /// The run's progress (`WorkerSnapshot.headline`): while it runs, a bar of its books, or of
    /// the books a library redesign covers (`WorkerSnapshot.batch`), the book being designed and
    /// the model designing it, and the redesign's count and the time left; then the outcome
    /// with the last run's time, and its tally. VoiceOver reads it as one element.
    private func runProgress(_ status: WorkerSnapshot) -> some View {
        let left = status.batchProgressText ?? status.timeLeftText
        let tally = status.tally
        let model = Self.modelName(status.model)
        // An absolute time stays true while the tab stays open.
        let lastRun = status.isRunning ? nil : status.lastRunAt.map { LibrarySync.time(of: $0) }
        let book = status.designingBook.map { "\($0.title), \(model)" }
        let accessibilityValue =
            ([book, left] + tally.map(Optional.some) + [lastRun.map { "Last run \($0)" }])
            .compactMap { $0 }
            .joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 6) {
            if status.isRunning {
                ProgressView(value: status.batch?.fraction ?? status.fraction) {
                    Text(status.headline)
                } currentValueLabel: {
                    if let book = status.designingBook {
                        // One line when the title and the model fit, as at most text sizes;
                        // otherwise the model goes under the title.
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 4) {
                                BookText(book.title, of: book)
                                Text("· \(model)")
                            }
                            .lineLimit(1)
                            VStack(alignment: .leading, spacing: 2) {
                                BookText(book.title, of: book).lineLimit(2)
                                Text(model)
                            }
                        }
                    }
                }
                if let parts = status.batchProgress ?? left.map({ [$0] }) {
                    DottedLine(parts: parts).font(.subheadline)
                }
            } else if let lastRun {
                // The time at the trailing edge when it fits beside the outcome, else under it.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(status.headline).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(lastRun).foregroundStyle(.secondary).lineLimit(1)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(status.headline)
                        Text(lastRun).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(status.headline)
            }
            if !tally.isEmpty {
                DottedLine(parts: tally)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.headline)
        .accessibilityValue(accessibilityValue)
    }

    /// The model's name as the **Model** row shows it. Until the first status arrives, the best
    /// tier this build could use names the model.
    private static func modelName(_ status: ModelStatus?) -> String {
        status?.designerName ?? expectedTier.name(backup: .current)
    }

    /// The run's model tier: the reader's chosen model when one is selected and ready, else
    /// Private Cloud Compute with its daily limit, Apple's on-device model, or local defaults.
    /// **Choose model** opens the model settings. A provider the reader chose but didn't set up,
    /// or that rejected its settings, says why beside it, unless the run's message already says
    /// so. The info button explains what a design costs at this tier and why the better tiers
    /// are unavailable. Builds without Private Cloud Compute (`NO_PCC`) never name it. While
    /// only Apple's on-device model or default styling can design, the footer suggests turning on
    /// Apple Intelligence when it is off, and a provider when none is chosen. The reasons come
    /// from the cached status, so the body reads no Keychain item.
    private var designModel: some View {
        let status = generation.status.model
        // Until the first status arrives, the best tier this build could use names the model.
        let tier = status?.tier ?? Self.expectedTier
        // After a lasting rejection, the run's message starts with it (`fallbackMessage`).
        let backupReason = status?.backupUnavailableReason
            .flatMap {
                generation.status.error?.contains($0) == true ? nil : $0
            }
        return Section {
            LabeledContent("Model") {
                HStack(spacing: 6) {
                    Text(Self.modelName(status))
                    InfoButton("About the model") { modelInfo(status: status, tier: tier) }
                }
            }
            if let status, !status.isAvailable, let reason = status.unavailableReason {
                LabeledContent("Unavailable") { Text(reason) }
            }
            if tier == .privateCloudCompute {
                LabeledContent("Daily limit", value: status.map(Self.quotaText) ?? "Checking")
            }
            #if os(macOS)
                Button("Choose model…") {
                    settingsPane = .backupModel
                    openSettings()
                }
                if let backupReason {
                    LabeledContent("Chosen model") { Text(backupReason) }
                }
            #else
                NavigationLink {
                    Form { SpineDesignerSettings() }
                        .navigationTitle("Design model")
                        .navigationBarTitleDisplayMode(.inline)
                } label: {
                    LabeledContent("Choose model") {
                        Text(backupReason ?? Self.choiceName)
                    }
                }
            #endif
        } header: {
            Text("Design model on this \(ThisDevice.name)").bookHeading()
        } footer: {
            if let tip = Self.tip(
                status: status, tier: tier, provider: SpineDesigner.current.provider)
            {
                Text(tip)
            }
        }
    }

    /// The **Design model** footer's tip while only Apple's on-device model or default styling
    /// can design: turn on Apple Intelligence when it is off, and choose a provider when the
    /// saved choice, `provider`, is Apple's. A chosen provider that can't design says why beside
    /// **Choose model** instead.
    static func tip(status: ModelStatus?, tier: ModelTier, provider chosen: SpineDesigner.Provider)
        -> String?
    {
        guard [.onDevice, .local].contains(tier) else { return nil }
        let appleIntelligenceOff =
            status?.onDeviceUnavailableReason == BookAnalyzer.appleIntelligenceOff
        let suggestsProvider = chosen == .apple
        let turnOn = "turn on Apple Intelligence in \(ThisDevice.settingsApp)"
        let provider = "choose Anthropic, OpenAI, or Google Gemini and add your API key"
        switch (appleIntelligenceOff, suggestsProvider) {
        case (true, true): return "For better spines, \(turnOn), or \(provider)."
        case (true, false): return "For better spines, \(turnOn)."
        case (false, true): return "For better spines, \(provider)."
        case (false, false): return nil
        }
    }

    /// The models that made `designs`, by `SpineDesignV1.madeBy`, with how many designs each
    /// made: the best tier first, then the most designs.
    static func designSources(_ designs: [SpineDesignV1]) -> [(name: String, count: Int)] {
        var counts: [String: (tier: ModelTier, count: Int)] = [:]
        for design in designs {
            counts[design.madeBy, default: (design.tier, 0)].count += 1
        }
        return
            counts.sorted {
                ($0.value.tier, $0.value.count, $1.key) > ($1.value.tier, $1.value.count, $0.key)
            }
            .map { ($0.key, $0.value.count) }
    }

    /// The saved model choice, as **Choose model** shows it: Private Cloud Compute (or Apple
    /// on-device in `NO_PCC` builds) for the default choice, or the provider's name.
    private static var choiceName: String {
        let provider = SpineDesigner.current.provider
        #if NO_PCC
            let apple = "Apple on-device"
        #else
            let apple = "Private Cloud Compute"
        #endif
        return provider == .apple ? apple : provider.name
    }

    /// The Generation info's note about books without a cover, which draw the default cover
    /// and spine; `nil` when every book has one.
    static func coverlessNote(_ count: Int) -> String? {
        switch count {
        case ..<1: nil
        case 1: "1 book has no cover, so it gets a default style."
        default: "\(count) books have no cover, so they get a default style."
        }
    }

    /// What a design costs at `tier`, and why a better Apple model can't design
    /// (`infoReason(status:tier:)`). A series copy sends no request, so a new spine
    /// costs about one request. Who bills a provider's requests shows where the reader chooses
    /// it (`SpineDesignerSettings`).
    private func modelInfo(status: ModelStatus?, tier: ModelTier) -> some View {
        let note =
            switch tier {
            case .privateCloudCompute:
                "Free within Apple's daily limit, at about one request per new spine."
            case .backup:
                (status?.designer ?? .current).provider == .bookworms
                    ? "Runs locally on this Mac (1.7 GB of disk space required)."
                    : "About one request per new spine."
            case .onDevice: "Free, with no daily limit."
            case .local: "No model is available."
            }
        let reason = Self.infoReason(status: status, tier: tier)
        return Group {
            Text(note)
            if let reason { Text(reason) }
        }
    }

    /// The info button's one reason why a better Apple model can't design: under default styling,
    /// Apple's on-device model's, which also covers Private Cloud Compute on a device that
    /// supports neither, else Private Cloud Compute's. It leaves out Private Cloud Compute's
    /// reason while the reader's chosen model designs (`.backup`), and every reason while Apple
    /// Intelligence is off, which the footer's tip (`tip(status:tier:provider:)`) says how to fix.
    /// Builds without Private Cloud Compute (`NO_PCC`) never give its reason.
    static func infoReason(status: ModelStatus?, tier: ModelTier) -> String? {
        guard let status, status.onDeviceUnavailableReason != BookAnalyzer.appleIntelligenceOff
        else { return nil }
        if let reason = status.onDeviceUnavailableReason { return reason }
        #if NO_PCC
            return nil
        #else
            return tier == .backup ? nil : status.pccUnavailableReason
        #endif
    }

    /// The best tier this build could use: the saved provider when one other than `.apple` is
    /// chosen, else Private Cloud Compute (or the on-device model in `NO_PCC` builds). It reads
    /// no Keychain item, so it doesn't know whether a chosen provider is set up.
    private static var expectedTier: ModelTier {
        if SpineDesigner.current.provider != .apple { return .backup }
        #if NO_PCC
            return .onDevice
        #else
            return .privateCloudCompute
        #endif
    }

    #if os(iOS)
        /// The toolbar's prompt for a sign-in. An iPhone's bar draws a label as its symbol
        /// alone, so the button is the control's words.
        private func accountButton(_ control: AccountControl) -> some View {
            Button(control.title) { control.open(model.account) { showsAccount = true } }
        }
    #endif

    private static func quotaText(_ status: ModelStatus) -> String {
        let reset =
            status.quotaResetDate.map {
                ", resets at \($0.formatted(date: .omitted, time: .shortened))"
            } ?? ""
        switch status.quota {
        case .belowLimit: return "Not reached"
        case .approachingLimit: return "Almost reached" + reset
        case .limitReached: return "Reached" + reset
        }
    }
}

/// The **Saved designs** section: which models made the designs the library's books draw, with
/// a count for each (`GenerationView.designSources(_:)`), and the rule by which one model's
/// design replaces another's. Each design names its model in `provenance`, which syncs with it,
/// so every device counts the same models, such as Google Gemini's designs on a device without
/// that API key. It counts when the library or its designs change (`AppModel.designRevision`).
///
/// While a provider's model is chosen, each other model's row has a button that designs only
/// that model's spines anew with the chosen model (`GenerationController.redesignAll(madeBy:)`),
/// so the spines the chosen model already made don't cost another request. With Apple's models
/// chosen, which never redesign the library, the rows have no button.
private struct SavedDesigns: View {
    /// The section's ID in the tab's form.
    static let scrollID = "saved-designs"

    @Environment(AppModel.self) private var model
    @Environment(GenerationController.self) private var generation
    @State private var sources: [(name: String, count: Int)] = []
    /// The row whose redesign waits for the reader's confirmation.
    @State private var confirming: (name: String, count: Int)?

    var body: some View {
        Section {
            // A wide window, such as the Mac's, sets the counts in columns, so each count stays
            // near its model's name; a phone's width keeps one column.
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 240), spacing: 32, alignment: .leading)],
                alignment: .leading, spacing: 12
            ) {
                ForEach(sources, id: \.name) { source in
                    LabeledContent(source.name) {
                        HStack(spacing: 8) {
                            Text(source.count, format: .number)
                            if let chosen = chosenModel, source.name != chosen {
                                let label = "Redesign \(source.name) spines"
                                Button(label, systemImage: "arrow.triangle.2.circlepath") {
                                    confirming = source
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .help(label)
                                .disabled(generation.status.isRunning)
                            }
                        }
                    }
                }
            }
        } header: {
            Text("Saved designs").bookHeading()
        }
        .confirmationDialog(
            confirming.map(Self.title) ?? "",
            isPresented: Binding(
                get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            titleVisibility: .visible, presenting: confirming
        ) { source in
            Button("Redesign Spines") { generation.redesignAll(madeBy: source.name) }
        } message: { _ in
            Text(GenerationView.redesignMessage)
        }
        .onChange(of: model.designRevision, initial: true) {
            sources = GenerationView.designSources(model.books.compactMap(model.design(for:)))
        }
    }

    /// The chosen provider's model as its designs name it (`SpineDesignV1.madeBy`), whose row
    /// has no button because **Redesign all spines** covers it; `nil` while Apple's models are
    /// chosen.
    private var chosenModel: String? {
        SpineDesigner.current.provenance.map { ModelTier.designerName(modelToken: $0) }
    }

    /// The confirmation's title, such as "Redesign 12 Apple on-device model spines with Google
    /// Gemini with your API key?".
    private static func title(_ source: (name: String, count: Int)) -> String {
        let spines = source.count == 1 ? "spine" : "spines"
        return
            "Redesign \(source.count) \(source.name) \(spines) with \(GenerationView.redesignModelName)?"
    }
}

/// A small info button that shows `content`, details the tab keeps off the screen, in a
/// popover.
private struct InfoButton<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content
    @State private var isPresented = false

    init(_ label: String, @ViewBuilder content: @escaping () -> Content) {
        self.label = label
        self.content = content
    }

    var body: some View {
        Button(label, systemImage: "info.circle") { isPresented = true }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(label)
            .popover(isPresented: $isPresented) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) { content() }
                        .padding()
                        .frame(idealWidth: 340, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxHeight: 420)
                .presentationCompactAdaptation(.popover)
            }
    }
}

/// The Generation section's info button: the books without a cover, the background run in
/// progress, and where a run's books come from, or nothing when none applies. It counts the
/// books without a cover when the library or its designs change (`AppModel.designRevision`), so
/// only the button, not the whole tab, redraws for each saved design.
private struct GenerationInfo: View {
    @Environment(AppModel.self) private var model
    @Environment(GenerationController.self) private var generation
    /// How many books have no cover and draw no design (`AppModel.defaultStyledBookCount()`).
    @State private var coverless = 0

    var body: some View {
        let notes = [
            GenerationView.coverlessNote(coverless),
            // Names the run that dims **Generate now** on the iPhone, and that **Stop** ends on
            // the Mac.
            generation.status.isRunning && !generation.isGenerating
                ? "A background run is in progress." : nil,
            // Why a run may design books the gauge doesn't count. A worklist decides only for a
            // newer copy of this account's library
            // (`WorkSource.init(worklist:signedInAccountID:phone:)`).
            model.account.isSignedIn && !model.isPreview
                ? "When your Apple TV has a newer copy of your library, Bookworms designs from it."
                : nil,
        ]
        .compactMap { $0 }
        Group {
            if !notes.isEmpty {
                InfoButton("About generation") {
                    ForEach(notes, id: \.self) { Text($0) }
                }
            }
        }
        .onChange(of: model.designRevision, initial: true) {
            coverless = model.defaultStyledBookCount()
        }
    }
}

/// The top of the Spines tab: the latest designed spines, newest at the right, standing edge to
/// edge across the window on a bare board, with no card around them. A book joins the shelf only
/// once its design is saved: it slides in from the right, pushing the others left and the oldest
/// off the left edge, or under Reduce Motion fades in. Without a library, the bookcase stands
/// empty with **Connect Hardcover**. A spine opens its book's details.
///
/// The shelf stands in the Generation section's header, and it spans the scroll view's width
/// (`containerRelativeFrame`), not the form's inset width. The latest designs are prepared when
/// the books' designs change (`AppModel.designRevision`), not in the body, which takes as many of
/// the newest as fill the width. Nothing a run's progress changes reaches the header, so `==`
/// lets SwiftUI skip it for each progress update.
private struct BinderyHeader: View, Equatable {
    /// The tab's navigation path, which a spine pushes its book's details onto.
    @Binding var path: [Int]
    @Binding var showsAccount: Bool

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The latest designed books, oldest first, up to `pool`.
    @State private var designed: [CloudBook] = []
    /// The shelf's width: the scroll view's.
    @State private var width: CGFloat = 0

    /// The books' size.
    static let scale: CGFloat = 128
    /// How many of the latest designs the shelf keeps ready: more than the widest window holds.
    static let pool = 60

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { true }

    var body: some View {
        Group {
            if model.library != nil { shelf } else { emptyShelf }
        }
        .textCase(nil)
        .onChange(of: model.designRevision, initial: true) { old, new in
            prepare(animated: old != new)
        }
    }

    /// The shelf's height: the tallest book, the space above it, and the board below.
    static let height =
        CGFloat(BookShape.longest) * scale + 12 + FloatingShelfBoard.height
        - Bookcase.surface * 0.55

    /// The shelf, laid out at the header's width and drawn across the scroll view's, so its width
    /// leaves the form's layout of the header, and the next section's, as it is.
    private var shelf: some View {
        Color.clear
            .frame(height: Self.height)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottom) { wideShelf }
    }

    private var wideShelf: some View {
        VStack(spacing: -Bookcase.surface * 0.55) {
            // Trailing, so the newest book stands at the right edge and the shelf overflows
            // to the left, where the scroll view cuts it off.
            HStack(alignment: .bottom, spacing: 1) {
                ForEach(shelfBooks, id: \.book.id) { item in
                    // A navigation link would add a disclosure chevron.
                    Button {
                        path.append(item.book.id)
                    } label: {
                        UprightSpineView(
                            book: item.book, look: item.look, height: item.size.height,
                            thickness: item.size.width
                        )
                        .frame(width: item.size.width, height: item.size.height)
                        .background(alignment: .bottom) { ContactShadow(width: item.size.width) }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(item.book.title), by \(item.book.author)")
                    .accessibilityHint("Opens the book's details.")
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(insertion: .move(edge: .trailing), removal: .opacity))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .zIndex(1)
            FloatingShelfBoard()
        }
        .containerRelativeFrame(.horizontal)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            width = $0
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Latest designs")
    }

    private var emptyShelf: some View {
        VStack(spacing: 16) {
            EmptyBookcase()
            Text("No library yet").font(.title3.weight(.semibold)).bookHeading()
            if !model.isPreview {
                Button("Connect Hardcover") { showsAccount = true }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// The newest designed books that fill the shelf's width, oldest first; the oldest may stand
    /// partly past the left edge.
    private var shelfBooks: [(book: CloudBook, look: SpineLook, size: CGSize)] {
        var shown: [(book: CloudBook, look: SpineLook, size: CGSize)] = []
        var used: CGFloat = 0
        for book in designed.reversed() where used < width {
            let size = book.shelfSpineSize(scale: Self.scale)
            shown.append((book, model.look(for: book), size))
            used += size.width + 1
        }
        return shown.reversed()
    }

    /// Gathers the latest designs, animating the change when it follows a saved design rather
    /// than the tab's appearance.
    private func prepare(animated: Bool) {
        let latest = (model.library.map { Array($0.designs.values) } ?? [])
            .sorted { $0.generatedAt > $1.generatedAt }
            .prefix(Self.pool)
        let books = latest.reversed().compactMap { model.book(id: $0.bookID) }
        let animation: Animation? =
            animated ? (reduceMotion ? .easeInOut(duration: 0.3) : .snappy(duration: 0.6)) : nil
        withAnimation(animation) { designed = books }
    }
}

/// How much of the library has a design: the count, and a gauge of one sliver per book, the
/// designed books' in their spines' colors from the left, and the books without a cover, which
/// no run designs (`AppModel.defaultStyledBookCount()`), in solid grey at the right, as a row of
/// the Generation section. The grey slivers count toward the total, as those books stay in the
/// library, and say "No cover found" on hover on the Mac and on a tap on iPhone. It gathers the
/// colors when the books' designs change (`AppModel.designRevision`), and the canvas draws again
/// only when they change.
private struct DesignGauge: View {
    @Environment(AppModel.self) private var model
    /// The designed books' spine colors, in the library's order.
    @State private var colors: [ColorValue] = []
    /// How many books have no cover and draw no design.
    @State private var withoutCover = 0
    @State private var explainsGrey = false

    var body: some View {
        let total = model.books.count
        VStack(alignment: .leading, spacing: 8) {
            Text("\(colors.count) of \(total) books designed")
            GaugeSlivers(colors: colors, withoutCover: withoutCover, total: total)
                .frame(height: 12)
                .overlay(alignment: .trailing) {
                    if withoutCover > 0 {
                        GeometryReader { proxy in
                            noCoverTarget.frame(
                                width:
                                    GaugeSlivers.greyRect(
                                        in: proxy.size, withoutCover: withoutCover, total: total
                                    )
                                    .width
                            )
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityRepresentation {
            ProgressView(
                "Books designed", value: Double(colors.count), total: Double(max(total, 1)))
        }
        .onChange(of: model.designRevision, initial: true) {
            colors = model.books.compactMap {
                model.design(for: $0).flatMap { ColorValue(hex: $0.backgroundHex) }
            }
            withoutCover = model.defaultStyledBookCount()
        }
    }

    /// The grey slivers' hit area, which explains them.
    @ViewBuilder private var noCoverTarget: some View {
        let target = Color.clear.contentShape(Rectangle())
        #if os(macOS)
            target.help(Self.noCover)
        #else
            target
                .onTapGesture { explainsGrey = true }
                .popover(isPresented: $explainsGrey) {
                    Text(Self.noCover)
                        .padding()
                        .presentationCompactAdaptation(.popover)
                }
        #endif
    }

    private static let noCover = "No cover found"
}

/// The gauge's slivers: `colors` from the left, then empty slots, then `withoutCover` solid grey
/// slots up to `total`, in a capsule.
private struct GaugeSlivers: View, Equatable {
    let colors: [ColorValue]
    let withoutCover: Int
    let total: Int

    var body: some View {
        Canvas { context, size in
            let capsule = Path(
                roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
            context.fill(capsule, with: .color(.secondary.opacity(0.18)))
            context.clip(to: capsule)
            let width = size.width / CGFloat(max(total, 1))
            for (index, color) in colors.enumerated() {
                // A little wider than its slot, so no seams show between slivers.
                let rect = CGRect(
                    x: CGFloat(index) * width, y: 0, width: width + 0.5, height: size.height)
                context.fill(Path(rect), with: .color(color.color))
            }
            let grey = Self.greyRect(in: size, withoutCover: withoutCover, total: total)
            context.fill(Path(grey), with: .color(.gray))
        }
    }

    /// The grey slots of the books without a cover, at the right of a gauge of `size`, which
    /// `DesignGauge` also makes the hit area that explains them.
    static func greyRect(in size: CGSize, withoutCover: Int, total: Int) -> CGRect {
        let width = size.width / CGFloat(max(total, 1))
        return CGRect(
            x: CGFloat(total - withoutCover) * width, y: 0,
            width: CGFloat(withoutCover) * width, height: size.height)
    }
}

/// A line of parts, such as "222 redesigned · 1 unchanged": joined by middle dots on one line
/// when they fit, else one part per line, so that no wrapped line ends on a dot.
private struct DottedLine: View {
    let parts: [String]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(parts.joined(separator: " · ")).lineLimit(1)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(parts.indices, id: \.self) { Text(parts[$0]) }
            }
        }
    }
}
