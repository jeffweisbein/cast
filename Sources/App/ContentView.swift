import SwiftUI
import ImageIO
import PhotosUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

struct ContentView: View {
    @EnvironmentObject private var manager: WorkspaceManager
    @State private var showingPairing = false
    @State private var pairingWorkspaceID: String?
    @State private var linkedCode = ""

    var body: some View {
        Group {
            if let store = self.manager.selectedStoreIfConfigured {
                WorkspaceContentView(
                    store: store,
                    manager: self.manager,
                    showingPairing: self.$showingPairing)
                    .id(self.manager.selectedWorkspaceID)
            } else {
                UnconfiguredWorkspaceView {
                    self.manager.presentOnboarding()
                }
            }
        }
            .sheet(isPresented: self.$showingPairing, onDismiss: {
                self.pairingWorkspaceID = nil
                self.linkedCode = ""
            }) {
                PairWorkspaceView(
                    manager: self.manager,
                    initialConnectingWorkspaceID: self.pairingWorkspaceID, initialSetupCode: self.linkedCode)
                {
                    if self.pairingWorkspaceID != nil || !self.linkedCode.isEmpty { self.manager.completeOnboarding() }
                }
            }
            .sheet(isPresented: Binding(
                get: { self.manager.isOnboardingPresented },
                set: { if !$0 { self.manager.dismissOnboarding() } }))
            {
                OnboardingView(manager: self.manager)
            }
            .alert("Couldn’t use that setup link", isPresented: Binding(
                get: { self.manager.pairingError != nil },
                set: { if !$0 { self.manager.pairingError = nil } }))
            {
                Button("Open Setup") {
                    self.manager.pairingError = nil
                    self.manager.presentOnboarding()
                }
                Button("OK", role: .cancel) { self.manager.pairingError = nil }
            } message: {
                Text(self.manager.pairingError ?? "Open Cast setup and try a fresh code.")
            }
            .alert("Shared item queued", isPresented: Binding(
                get: { self.manager.pendingShareError != nil },
                set: { if !$0 { self.manager.pendingShareError = nil } }))
            {
                Button("OK") { self.manager.pendingShareError = nil }
            } message: {
                Text(self.manager.pendingShareError ?? "The shared item could not be routed.")
            }
            // One app-wide brand tint: controls, selection, links and the send button.
            .tint(CastBrand.accent)
            .onOpenURL { self.handleURL($0) }
            #if os(macOS)
            .onAppear { self.updateDockBadge(self.manager.unreadSessionCount) }
            .onChange(of: self.manager.unreadSessionCount) { _, count in
                self.updateDockBadge(count)
            }
            #endif
    }

    #if os(macOS)
    private func updateDockBadge(_ count: Int) {
        NSApplication.shared.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }
    #endif

    private func handleURL(_ url: URL) {
        guard url.scheme == "cast", let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        if url.host == "pair",
           let code = components.queryItems?.first(where: { $0.name == "setup" || $0.name == "code" })?.value {
            do {
                #if os(iOS)
                _ = try GatewaySetupPayload.decode(setupCode: code)
                guard !self.showingPairing else { return }
                self.linkedCode = code
                #else
                self.pairingWorkspaceID = try self.manager.pair(name: "Workspace", setupCode: code)
                #endif
                self.manager.dismissOnboarding()
                self.showingPairing = true
            }
            catch { self.manager.pairingError = PairingError.userFacingMessage(for: error) }
            return
        }
        #if os(iOS)
        if url.host == "share" {
            let requestID = components.queryItems?
                .first(where: { $0.name == "id" })?
                .value
                .flatMap(UUID.init(uuidString:))
            Task { await self.manager.consumePendingShares(requestID: requestID) }
            return
        }
        #endif
        if let workspace = components.queryItems?.first(where: { $0.name == "workspace" })?.value {
            self.manager.select(workspace)
        }
        if let key = components.queryItems?.first(where: { $0.name == "session" })?.value {
            self.manager.selectedStoreIfConfigured?.selectedSessionKey = key
        }
    }
}

struct UnconfiguredWorkspaceView: View {
    let startSetup: () -> Void
    @State private var showingDemo = false

    var body: some View {
        ContentUnavailableView {
            Label("Connect your OpenClaw", systemImage: "link.badge.plus")
        } description: {
            Text("Cast connects directly to an OpenClaw gateway you control. Add a workspace to begin.")
        } actions: {
            #if os(iOS)
            WorkspaceDisclosure.links
            #endif
            Button("Set Up Cast", action: self.startSetup)
                .buttonStyle(.borderedProminent)
            Button("Try Demo") { self.showingDemo = true }
                .buttonStyle(.bordered)
        }
        .sheet(isPresented: self.$showingDemo) { DemoWorkspaceView() }
    }
}

struct WorkspaceContentView: View {
    let store: ChatStore
    @ObservedObject var manager: WorkspaceManager
    @Binding var showingPairing: Bool
    private var sideChatPresentation: Binding<Bool> {
        Binding(get: { store.isSideChatPresented }, set: { store.isSideChatPresented = $0 })
    }
    @Environment(\.scenePhase) private var workspacePhase
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .sidebar
    /// Persisted writing mode: the sidebar collapses to a slim rail so a keyboard writer
    /// keeps navigation one click away without giving up the canvas. Only explicit toggles
    /// (the rail/header buttons, ⌘\ or the system sidebar button) change it; an automatic
    /// portrait collapse does not.
    @AppStorage(WorkspaceRailState.storageKey) private var writingRail = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var showingNotificationCenter = false
    @State private var dismissedPushOffer: String?
    private var pushOfferKey: String { "cast.push.offered." + store.profile.id }
    @State private var showingActivity = false
    @State private var showingNeedsYou = false
    @State private var showingDeliverables = false
    @State private var showingDownloads = false
    @State private var showingStatus = false
    @State private var showingSearch = false
    @State private var showingTasks = false
    #if os(iOS)
    /// Always launches on Chats: the user's own list is the landing, never a greeting.
    @State private var tab: CastTab = .chats
    @State private var showingUnreadInbox = false
    /// Re-evaluates time-bound attention (question/approval expiry) for the tab badge.
    @State private var badgeClock = Date()
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    #if os(macOS)
    /// Mac stand-ins for the iOS Needs You and Results tabs: the same views, one sheet away.
    @State private var showingResults = false
    /// Needs You's "results ready" link swaps sheets; the second waits for the first to go.
    @State private var pendingResultsAfterNeedsYou = false

    /// One quiet row under the header replaces the old "Tools" disclosure and the
    /// "Status & updates" footer: the two destinations that carry counts stay visible, the
    /// rest folds into More (the same contents as the iOS More menu).
    private var macDestinations: some View {
        let needsYou = CastNavigationCounts.needsYou(self.store.workAttentionItems(at: Date()))
        let results = CastNavigationCounts.results(self.store.resultArtifactCounts)
        return HStack(spacing: 6) {
            MacDestinationButton(title: "Needs You", systemImage: "hand.raised", count: needsYou,
                                 id: "sidebar-needs-you", help: "Questions, approvals and failures (⇧⌘A)") {
                self.showingNeedsYou = true
            }
            MacDestinationButton(title: "Results", systemImage: "square.grid.2x2", count: results,
                                 id: "sidebar-results", help: "Files, images and pull requests to review") {
                self.showingResults = true
            }
            Spacer(minLength: 0)
            self.moreMenu
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var isPresentingSheet: Bool {
        self.showingNotificationCenter || self.showingActivity || self.showingNeedsYou || self.showingResults
            || self.showingDeliverables || self.showingDownloads || self.showingStatus || self.showingSearch
            || self.showingTasks || self.showingPairing || self.store.newPersonalChatPresented
    }
    #endif

    /// Wide surfaces only: compact iPhone keeps its stack and tab bar untouched.
    private var railEligible: Bool {
        #if os(iOS)
        self.horizontalSizeClass == .regular
        #else
        true
        #endif
    }

    private var showsRail: Bool {
        WorkspaceRailState.showsRail(eligible: self.railEligible, visibility: self.columnVisibility)
    }

    private func setWritingRail(_ enabled: Bool) {
        self.writingRail = enabled
        withAnimation(.easeInOut(duration: 0.2)) {
            self.columnVisibility = enabled ? .detailOnly : .all
        }
    }

    /// iOS keeps ⌘\ on a hidden button (hardware keyboards); the Mac binds it in the
    /// View menu instead (`CastWorkspaceCommands`), so it works whatever has focus.
    @ViewBuilder private var railShortcut: some View {
        #if os(iOS)
        Button(self.writingRail ? "Show Sidebar" : "Collapse Sidebar to Rail") {
            self.setWritingRail(!self.writingRail)
        }
        .keyboardShortcut("\\", modifiers: .command)
        .disabled(!self.railEligible)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
        #endif
    }

    private var showsComposer: Bool {
        #if os(macOS) && DEBUG
        ProcessInfo.processInfo.environment["CAST_DISABLE_COMPOSER"] != "1"
        #else
        true
        #endif
    }

    var body: some View {
        #if os(iOS)
        let needsYouCount = CastNavigationCounts.needsYou(self.store.workAttentionItems(at: max(self.badgeClock, Date())))
        let resultsCount = CastNavigationCounts.results(self.store.resultArtifactCounts)
        TabView(selection: self.$tab) {
            Tab(CastTab.chats.title, systemImage: CastTab.chats.systemImage, value: CastTab.chats) {
                self.chatsSplitView
            }
            Tab(CastTab.needsYou.title, systemImage: CastTab.needsYou.systemImage, value: CastTab.needsYou) {
                NeedsYouTab(store: self.store, openConversation: self.openConversation, showResults: { self.tab = .results })
            }
            .badge(needsYouCount)
            Tab(CastTab.results.title, systemImage: CastTab.results.systemImage, value: CastTab.results) {
                ResultsLibraryView(store: self.store, openConversation: self.openConversation)
            }
            .badge(resultsCount)
        }
        .safeAreaInset(edge: .top) {
            if store.supportedPushRelay && !store.remotePushEnabled && !store.remotePushManagedElsewhere &&
                dismissedPushOffer != pushOfferKey && !UserDefaults.standard.bool(forKey: pushOfferKey),
                case .connected = store.connectionState {
                HStack {
                    Button {
                        UserDefaults.standard.set(true, forKey: pushOfferKey)
                        dismissedPushOffer = pushOfferKey
                        showingNotificationCenter = true
                    } label: {
                        Label("Set up reminders and task alerts", systemImage: "bell.badge")
                    }
                    Spacer()
                    Button("Not now") {
                        UserDefaults.standard.set(true, forKey: pushOfferKey)
                        dismissedPushOffer = pushOfferKey
                    }.foregroundStyle(.secondary)
                }.font(.subheadline).padding().background(.regularMaterial)
            }
        }
        // Any conversation request (Results, Needs You, notification routes) lands in Chats;
        // the split view below pushes the chat in the same update.
        .onChange(of: self.store.detailNavigationRequest) { _, _ in
            if self.tab != .chats { self.tab = .chats }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                self.badgeClock = Date()
            }
        }
        .modifier(self.sheets)
        #else
        self.chatsSplitView
            .modifier(self.sheets)
        #endif
    }

    #if os(iOS)
    private func openConversation(_ key: String) {
        self.tab = .chats
        self.store.selectFromSidebar(key)
    }
    #endif

    private var chatsSplitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $preferredCompactColumn) {
            Group {
                #if os(iOS)
                SessionListView(store: self.store,
                    showActivity: { self.showingActivity = true },
                    showNeedsYou: { self.tab = .needsYou }) {
                        if self.horizontalSizeClass == .regular {
                            WorkspaceSidebarHeader(
                                store: self.store,
                                collapseToRail: { self.setWritingRail(true) })
                        }
                    } navigationFooter: {
                        // Healthy connections stay quiet; problems and unconfirmed sends surface here.
                        ConnectionStatusView(store: store, showsWhenHealthy: false)
                    }
                #else
                // Same header as the iPad sidebar (mark, workspace, connection), then one
                // destinations row; the chat list starts right after.
                VStack(spacing: 0) {
                    WorkspaceSidebarHeader(
                        store: self.store,
                        collapseToRail: { self.setWritingRail(true) },
                        manager: self.manager,
                        showingPairing: self.$showingPairing)
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .padding(.bottom, 4)
                    self.macDestinations
                    Divider()
                    SessionListView(store: self.store, showActivity: { self.showingActivity = true }, showNeedsYou: { self.showingNeedsYou = true })
                }
                #endif
            }
                #if os(iOS)
                // One title, one place for workspace choice: the title menu replaces the old
                // workspace row + "Tools" disclosure + second "Chats" header.
                .navigationTitle(CastTab.chats.title)
                .navigationSubtitle(self.manager.selectedStore.profile.name)
                .toolbarTitleMenu { WorkspaceMenuItems(manager: self.manager, showingPairing: self.$showingPairing) }
                .toolbar {
                    if self.manager.unreadSessionCount > 0 {
                        ToolbarItem(placement: .topBarTrailing) {
                            AggregateUnreadButton(count: self.manager.unreadSessionCount) {
                                self.showingUnreadInbox = true
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) { self.moreMenu }
                }
                .sheet(isPresented: self.$showingUnreadInbox) {
                    UnreadInboxView(manager: self.manager, isPresented: self.$showingUnreadInbox)
                }
                .background { self.keyboardShortcuts }
                #else
                .navigationTitle("Cast")
                .navigationSplitViewColumnWidth(min: 250, ideal: 300, max: 380)
                #endif
        } detail: {
            self.detailColumn
                .safeAreaInset(edge: .leading, spacing: 0) {
                    if self.showsRail {
                        #if os(iOS)
                        WorkspaceRail(
                            store: self.store,
                            expand: { self.setWritingRail(false) },
                            search: { self.showingSearch = true },
                            showNeedsYou: { self.tab = .needsYou })
                        .transition(.move(edge: .leading).combined(with: .opacity))
                        #else
                        // No tab bar on the Mac, so the rail carries the Results entry too.
                        WorkspaceRail(
                            store: self.store,
                            expand: { self.setWritingRail(false) },
                            search: { self.showingSearch = true },
                            showNeedsYou: { self.showingNeedsYou = true },
                            showResults: { self.showingResults = true })
                        .transition(.move(edge: .leading).combined(with: .opacity))
                        #endif
                    }
                }
        }
        .background { self.railShortcut }
        .onAppear {
            self.store.restoreLastChatIfNeeded()
            if self.store.selectedSessionKey != nil { self.preferredCompactColumn = .detail }
            if self.writingRail, self.railEligible { self.columnVisibility = .detailOnly }
        }
        .onChange(of: self.columnVisibility) { _, visibility in
            // The system sidebar button (or ⌃⌘S) expanding the sidebar ends writing mode.
            guard self.railEligible else { return }
            if let next = WorkspaceRailState.persistedValue(current: self.writingRail, visibility: visibility) {
                self.writingRail = next
            }
        }
        #if os(iOS)
        .onChange(of: self.horizontalSizeClass) { _, sizeClass in
            // Entering regular width (rotation, Stage Manager, Duo unfold) restores the rail.
            if sizeClass == .regular, self.writingRail { self.columnVisibility = .detailOnly }
        }
        #endif
        .onChange(of: store.detailNavigationRequest) { _, _ in
            preferredCompactColumn = .detail
        }
        #if os(iOS)
        .onChange(of: preferredCompactColumn) { _, column in
            if self.workspacePhase == .active, self.tab == .chats,
               self.horizontalSizeClass == .compact, column == .sidebar {
                store.selectFromSidebar(nil)
            }
        }
        .onChange(of: self.workspacePhase) { _, phase in
            if phase == .active, self.tab == .chats, store.selectedSessionKey != nil {
                self.preferredCompactColumn = .detail
            }
        }
        #endif
        .modifier(SideChatInspector(store: self.store, isPresented: self.sideChatPresentation))
        #if os(macOS)
        .toolbar { self.macToolbar }
        // New chat is presented from the window, not the sidebar: in rail mode the sidebar
        // is collapsed and a sheet attached there would never appear (⌘N, placeholder).
        .sheet(isPresented: Binding(get: { self.store.newPersonalChatPresented },
                                    set: { self.store.newPersonalChatPresented = $0 })) {
            NewPersonalChatView(store: self.store)
        }
        .background {
            CastCommandsPublisher(
                store: self.store,
                isPresentingSheet: self.isPresentingSheet,
                writingRail: self.writingRail,
                newChat: { self.store.newPersonalChatPresented = true },
                search: { self.showingSearch = true },
                needsYou: { self.showingNeedsYou = true },
                results: { self.showingResults = true },
                toggleRail: { self.setWritingRail(!self.writingRail) })
                .equatable()
        }
        #endif
    }

    @ViewBuilder
    private var detailColumn: some View {
            if self.store.selectedSessionKey != nil {
                #if os(iOS)
                ChatView(store: self.store, showsComposer: self.showsComposer, showingSideChat: self.sideChatPresentation)
                    // Keep primary destinations reachable without backing out of this chat.
                    // Tab switching leaves the selected conversation and its draft intact.
                    .toolbar {
                        if self.horizontalSizeClass == .compact,
                           self.store.personalChats.contains(where: { self.store.isSessionPinned($0.key) }) {
                            ToolbarItem(placement: .topBarLeading) { PinnedSwitcherToolbarButton(store: self.store) }
                        }
                    }
                #else
                ChatView(store: self.store, showsComposer: self.showsComposer, showingSideChat: self.sideChatPresentation)
                #endif
            } else {
                // Same quiet pinned shortcuts + New chat on iPad and Mac.
                ChatDetailPlaceholder(store: self.store)
            }
    }

    #if os(macOS)
    @ToolbarContentBuilder
    private var macToolbar: some ToolbarContent {
            ToolbarItem(placement: .automatic) {
                Button {
                    self.showingNotificationCenter = true
                } label: {
                    Label("Notification Center", systemImage: "bell")
                }
                .badge(self.store.notificationRecords.lazy.filter { $0.state == .failed }.count)
            }
            // Activity lives in the sidebar More menu only; a second toolbar copy was noise.
            ToolbarItem(placement: .automatic) {
                ConnectionBadge(workspaceName: self.store.profile.name, state: self.store.connectionState)
            }
            ToolbarItem(placement: .automatic) {
                PresenceMenu(store: self.store)
            }
    }
    #endif

    /// Everything that used to live in the sidebar "Tools" disclosure, minus Needs You and
    /// Deliverables, which are now tabs (iOS) or the destinations row (Mac).
    private var moreMenu: some View {
        Menu {
            #if os(iOS)
            // The Mac sidebar header already carries the workspace menu.
            Menu("Workspace", systemImage: "square.stack") {
                WorkspaceMenuItems(manager: self.manager, showingPairing: self.$showingPairing)
            }
            Divider()
            #endif
            Button("Search", systemImage: "magnifyingglass") { self.showingSearch = true }
            Button("Tasks", systemImage: "checklist") { self.showingTasks = true }
            Button("Activity", systemImage: "waveform.path.ecg") { self.showingActivity = true }
            Button(self.store.downloads.activeCount > 0 ? "Downloads (\(self.store.downloads.activeCount))" : "Downloads",
                   systemImage: "arrow.down.circle") { self.showingDownloads = true }
            Button("All files & links", systemImage: "tray.full") { self.showingDeliverables = true }
            Divider()
            let failed = self.store.notificationRecords.lazy.filter { $0.state == .failed }.count
            Button(failed > 0 ? "Notification Center (\(failed) failed)" : "Notification Center", systemImage: "bell") {
                self.showingNotificationCenter = true
            }
            Button("Status & updates", systemImage: "info.circle") { self.showingStatus = true }
        } label: {
            #if os(iOS)
            Label("More", systemImage: "ellipsis")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            #else
            Label("More", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
            #endif
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Search, tasks, activity, downloads and status")
        #endif
        .accessibilityLabel("More")
        .accessibilityIdentifier("chats-more-menu")
    }

    #if os(iOS)

    /// Hardware-keyboard shortcuts for items that moved into the More menu.
    private var keyboardShortcuts: some View {
        Group {
            Button("Search") { self.showingSearch = true }.keyboardShortcut("k", modifiers: .command)
            Button("Chats") { self.tab = .chats }.keyboardShortcut("1", modifiers: .command)
            Button("Needs You") { self.tab = .needsYou }.keyboardShortcut("2", modifiers: .command)
            Button("Results") { self.tab = .results }.keyboardShortcut("3", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
    #endif

    private var sheets: WorkspaceSheets {
        #if os(macOS)
        WorkspaceSheets(
            store: self.store,
            showingDownloads: self.$showingDownloads,
            showingSearch: self.$showingSearch,
            showingTasks: self.$showingTasks,
            showingNeedsYou: self.$showingNeedsYou,
            showingStatus: self.$showingStatus,
            showingDeliverables: self.$showingDeliverables,
            showingNotificationCenter: self.$showingNotificationCenter,
            showingActivity: self.$showingActivity,
            showingResults: self.$showingResults,
            pendingResultsAfterNeedsYou: self.$pendingResultsAfterNeedsYou)
        #else
        WorkspaceSheets(
            store: self.store,
            showingDownloads: self.$showingDownloads,
            showingSearch: self.$showingSearch,
            showingTasks: self.$showingTasks,
            showingNeedsYou: self.$showingNeedsYou,
            showingStatus: self.$showingStatus,
            showingDeliverables: self.$showingDeliverables,
            showingNotificationCenter: self.$showingNotificationCenter,
            showingActivity: self.$showingActivity)
        #endif
    }
}

/// Every secondary screen stays one sheet away on both platforms.
private struct WorkspaceSheets: ViewModifier {
    let store: ChatStore
    @Binding var showingDownloads: Bool
    @Binding var showingSearch: Bool
    @Binding var showingTasks: Bool
    @Binding var showingNeedsYou: Bool
    @Binding var showingStatus: Bool
    @Binding var showingDeliverables: Bool
    @Binding var showingNotificationCenter: Bool
    @Binding var showingActivity: Bool
    #if os(macOS)
    @Binding var showingResults: Bool
    @Binding var pendingResultsAfterNeedsYou: Bool
    #endif

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingDownloads) { DeliverablesView(store: store, startsWithDownloads: true) }
            .sheet(isPresented: $showingSearch) { OperationsSearchView(store: store) }
            .sheet(isPresented: $showingTasks) { TasksView(store: store) }
            #if os(macOS)
            // The iOS Needs You and Results tabs, as sheets. Opening a conversation selects it
            // first and then dismisses, so the chat is already there when the sheet slides away.
            .sheet(isPresented: $showingNeedsYou, onDismiss: {
                guard pendingResultsAfterNeedsYou else { return }
                pendingResultsAfterNeedsYou = false
                showingResults = true
            }) {
                MacSheetChrome(title: "Needs You", id: "needs-you-sheet", dismiss: { showingNeedsYou = false }) {
                    NeedsYouTab(store: store, openConversation: { key in
                        store.selectFromSidebar(key)
                        showingNeedsYou = false
                    }, showResults: {
                        pendingResultsAfterNeedsYou = true
                        showingNeedsYou = false
                    })
                }
            }
            .sheet(isPresented: $showingResults) {
                MacSheetChrome(title: "Results", id: "results-sheet", dismiss: { showingResults = false }) {
                    ResultsLibraryView(store: store, openConversation: { key in
                        store.selectFromSidebar(key)
                        showingResults = false
                    })
                }
            }
            #else
            .sheet(isPresented: $showingNeedsYou) { NeedsYouView(store: store) }
            #endif
            .sheet(isPresented: $showingStatus) { CastStatusView(store: store) }
            .sheet(isPresented: $showingDeliverables) { DeliverablesView(store: store) }
            .sheet(isPresented: $showingNotificationCenter) { OperationsNotificationCenterView(store: store) }
            .sheet(isPresented: $showingActivity) { AutomationRunsView(store: store) }
    }
}

#if os(macOS)
/// Sheet frame for views built as iOS tabs (their own NavigationStack, no Done button): a
/// title bar with Done (Esc) so the sheet can always be dismissed with mouse or keyboard.
struct MacSheetChrome<Content: View>: View {
    let title: String
    let id: String
    let dismiss: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(self.title).font(.headline)
                Spacer()
                Button("Done", action: self.dismiss)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(self.id + "-done")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            self.content
        }
        .frame(minWidth: 620, idealWidth: 720, minHeight: 520, idealHeight: 640)
        .accessibilityIdentifier(self.id)
    }
}

/// A sidebar destination with a count: a compact pill, brand-tinted only when it has items.
private struct MacDestinationButton: View {
    let title: String
    let systemImage: String
    let count: Int
    let id: String
    let help: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: self.action) {
            HStack(spacing: 5) {
                Image(systemName: self.count > 0 ? self.systemImage + ".fill" : self.systemImage)
                    .foregroundStyle(self.count > 0 ? AnyShapeStyle(CastBrand.accent) : AnyShapeStyle(.secondary))
                Text(self.title)
                if self.count > 0 {
                    Text("\(self.count)")
                        .font(.caption.weight(.bold)).monospacedDigit()
                        .foregroundStyle(CastBrand.onAccent)
                        .padding(.horizontal, 5)
                        .background(Capsule().fill(CastBrand.accent))
                }
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7)
                .fill(self.hovered ? AnyShapeStyle(CastBrand.selectionFill) : AnyShapeStyle(.quaternary.opacity(0.5))))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { self.hovered = $0 }
        .help(self.help)
        .accessibilityLabel(self.title)
        .accessibilityValue(self.count > 0 ? "\(self.count)" : "")
        .accessibilityIdentifier(self.id)
    }
}

/// Everything the menu bar may do in the focused workspace window. Published from
/// `WorkspaceContentView` with `focusedSceneValue`, so shortcuts no longer depend on a
/// button that happens to be in the view tree (a collapsed disclosure or a hidden sidebar
/// used to swallow ⌘K and ⌘N).
struct CastWorkspaceCommandActions {
    var newChat: () -> Void
    var search: () -> Void
    var needsYou: () -> Void
    var results: () -> Void
    var toggleRail: () -> Void
    var railTitle: String
    /// Pinned chats in rail order, already capped at `PinnedShortcut.limit`.
    var pinned: [(key: String, title: String)]
    var selectPinned: (String) -> Void
    var isPresentingSheet: Bool
}

/// Publishes the window's menu actions from its own small view. Pinned chats and titles
/// are read here, so the menu follows the sidebar without making `WorkspaceContentView`
/// rebuild them on every redraw; equality on the inputs that matter keeps parent redraws
/// from reaching this body at all.
private struct CastCommandsPublisher: View, Equatable {
    let store: ChatStore
    let isPresentingSheet: Bool
    let writingRail: Bool
    let newChat: () -> Void
    let search: () -> Void
    let needsYou: () -> Void
    let results: () -> Void
    let toggleRail: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.isPresentingSheet == rhs.isPresentingSheet
            && lhs.writingRail == rhs.writingRail
    }

    var body: some View {
        let pinned = self.store.personalChats.filter { self.store.isSessionPinned($0.key) }
        let titles = Dictionary(pinned.map { ($0.key, self.store.chatTitle($0)) }, uniquingKeysWith: { first, _ in first })
        let store = self.store
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .focusedSceneValue(\.castWorkspaceCommands, CastWorkspaceCommandActions(
                newChat: self.newChat,
                search: self.search,
                needsYou: self.needsYou,
                results: self.results,
                toggleRail: self.toggleRail,
                railTitle: self.writingRail ? "Show Sidebar" : "Collapse Sidebar to Rail",
                pinned: PinnedShortcut.targets(pinned.map(\.key)).map { (key: $0, title: titles[$0] ?? $0) },
                selectPinned: { store.selectFromSidebar($0) },
                // A second sheet can't stack on the first; menu items wait until it closes.
                isPresentingSheet: self.isPresentingSheet))
    }
}

private struct CastWorkspaceCommandsKey: FocusedValueKey {
    typealias Value = CastWorkspaceCommandActions
}

extension FocusedValues {
    var castWorkspaceCommands: CastWorkspaceCommandActions? {
        get { self[CastWorkspaceCommandsKey.self] }
        set { self[CastWorkspaceCommandsKey.self] = newValue }
    }
}

/// App menu commands for the workspace window. ⌘F stays with ChatView's Find bar.
/// Lives here rather than in CastApp.swift because the UI-test fixture app compiles this
/// file but not CastApp, and can adopt the same commands.
struct CastWorkspaceCommands: Commands {
    @FocusedValue(\.castWorkspaceCommands) private var actions

    private var idle: CastWorkspaceCommandActions? {
        self.actions.flatMap { $0.isPresentingSheet ? nil : $0 }
    }

    /// Runs a menu action only while the window has no sheet up. Sheets opened inside the
    /// chat or sidebar (questions, library, rename, icon pickers…) aren't in
    /// `isPresentingSheet`, so the key window is checked at the moment of use: a sheet's
    /// window is key while it is shown.
    private func perform(_ action: (CastWorkspaceCommandActions) -> Void) {
        guard let actions = self.idle,
              NSApp.modalWindow == nil,
              NSApp.keyWindow.map({ $0.sheetParent == nil && $0.attachedSheet == nil }) ?? true
        else { NSSound.beep(); return }
        action(actions)
    }

    var body: some Commands {
        // Replaces File › New Window: ⌘N means a new chat here, as in Messages or Mail.
        CommandGroup(replacing: .newItem) {
            Button("New Chat") { self.perform { $0.newChat() } }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(self.idle == nil)
        }
        CommandGroup(after: .sidebar) {
            Button(self.actions?.railTitle ?? "Collapse Sidebar to Rail") { self.actions?.toggleRail() }
                .keyboardShortcut("\\", modifiers: .command)
                .disabled(self.actions == nil)
        }
        CommandMenu("Chats") {
            Button("Search…") { self.perform { $0.search() } }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(self.idle == nil)
            Button("Needs You") { self.perform { $0.needsYou() } }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(self.idle == nil)
            Button("Results") { self.perform { $0.results() } }
                .disabled(self.idle == nil)
            if let pinned = self.idle?.pinned, !pinned.isEmpty {
                Divider()
                ForEach(Array(pinned.enumerated()), id: \.element.key) { index, chat in
                    if let key = PinnedShortcut.keyEquivalent(forIndex: index) {
                        Button(chat.title) { self.perform { $0.selectPinned(chat.key) } }
                            .keyboardShortcut(key, modifiers: .command)
                    }
                }
            }
        }
    }
}
#endif

/// Regular-width empty detail (iPad, large landscape phones, the Mac): quiet pinned shortcuts
/// and New chat instead of an empty greeting. Opening a chat stays an explicit tap, so read
/// state is never changed just by launching.
struct ChatDetailPlaceholder: View {
    let store: ChatStore

    /// Mouse rows don't need the 44-pt touch target.
    private var rowHeight: CGFloat {
        #if os(macOS)
        34
        #else
        44
        #endif
    }

    var body: some View {
        let pinned = self.store.personalChats.filter { self.store.isSessionPinned($0.key) }.prefix(6)
        VStack(spacing: 18) {
            CastBrandMark(size: 56)
            Text("Choose a chat").font(.title3.weight(.semibold))
            if !pinned.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(pinned)) { row in
                        Button { self.store.selectFromSidebar(row.key) } label: {
                            HStack {
                                Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary)
                                Text(self.store.chatTitle(row)).lineLimit(1)
                                Spacer()
                                #if os(macOS)
                                // The Chats menu binds ⌘1…⌘9 to the same pinned order.
                                if let index = pinned.firstIndex(where: { $0.key == row.key }),
                                   let hint = PinnedShortcut.label(forIndex: index - pinned.startIndex) {
                                    Text(hint).font(.caption).monospacedDigit().foregroundStyle(.tertiary)
                                }
                                #else
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                                #endif
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: self.rowHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("placeholder-pinned-" + row.key)
                        if row.key != pinned.last?.key { Divider().padding(.leading, 14) }
                    }
                }
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .frame(maxWidth: 360)
            }
            Button { self.store.newPersonalChatPresented = true } label: {
                Label("New chat", systemImage: "square.and.pencil").frame(minWidth: 44, minHeight: self.rowHeight)
            }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("placeholder-new-chat")
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Workspace choice, pairing, setup and diagnostics, shown from the Chats title menu (iOS)
/// or the sidebar header's workspace name (Mac).
private struct WorkspaceMenuItems: View {
    @ObservedObject var manager: WorkspaceManager
    @Binding var showingPairing: Bool

    var body: some View {
        ForEach(self.manager.profiles) { profile in
            Button {
                self.manager.select(profile.id)
            } label: {
                Label(profile.name, systemImage: profile.id == self.manager.selectedWorkspaceID ? "checkmark.circle.fill" : "circle")
            }
        }
        Divider()
        Button("Pair workspace…", systemImage: "qrcode.viewfinder") { self.showingPairing = true }
        #if os(iOS)
        WorkspaceDisclosure.links
        Button("Pause All Workspaces", systemImage: "pause.circle") {
            manager.pauseSharing()
        }
        #endif
        Button("Cast setup & privacy…", systemImage: "questionmark.circle") { self.manager.presentOnboarding() }
        ShareLink(item: CastLifecycleDiagnostics.diagnosticsExportURL(), preview: SharePreview("Cast Diagnostics")) {
            Label("Export diagnostics…", systemImage: "square.and.arrow.up")
        }
    }
}

/// Pure rules for the collapsible writing rail, kept out of views so they are testable.
enum WorkspaceRailState {
    static let storageKey = "workspace.writingRail"

    static func showsRail(eligible: Bool, visibility: NavigationSplitViewVisibility) -> Bool {
        eligible && visibility == .detailOnly
    }

    /// What an observed column-visibility change means for the persisted writing mode.
    /// Expanding the sidebar (system button, ⌃⌘S, swipe) ends writing mode. Observed
    /// collapses never start it: the system also collapses on its own (portrait, narrow
    /// windows), so only the explicit rail toggles persist `true`.
    static func persistedValue(current: Bool, visibility: NavigationSplitViewVisibility) -> Bool? {
        // In a two-column split, .doubleColumn can be identical to .automatic
        // (including on macOS 27). Persist only an unambiguous full expansion.
        current && visibility == .all ? false : nil
    }
}

/// Regular-width sidebar header: the Cast mark, the workspace and its connection state, and
/// the way into writing mode. On iOS workspace switching stays in the title menu; the Mac has
/// no title menu, so the workspace name itself opens it, and unread/approval badges sit here.
struct WorkspaceSidebarHeader: View {
    let store: ChatStore
    let collapseToRail: () -> Void
    #if os(macOS)
    @ObservedObject var manager: WorkspaceManager
    @Binding var showingPairing: Bool
    @State private var showingUnreadInbox = false
    #endif

    private var connection: (text: String, color: Color) {
        switch self.store.connectionState {
        case .connected: return ("Connected", .green)
        case .connecting: return ("Connecting…", .orange)
        case .waitingForApproval: return ("Approve pairing", .orange)
        case .needsCredentials: return ("Needs pairing", .orange)
        case .disconnected: return ("Offline", .red)
        }
    }

    private var connectionRow: some View {
        HStack(spacing: 5) {
            Circle().fill(self.connection.color).frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(self.connection.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            CastBrandMark(size: 36)
            #if os(iOS)
            VStack(alignment: .leading, spacing: 2) {
                Text(self.store.profile.name)
                    .font(.headline)
                    .lineLimit(1)
                self.connectionRow
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(self.store.profile.name), \(self.connection.text)")
            #else
            VStack(alignment: .leading, spacing: 2) {
                // AppKit menus flatten rich labels, so only the name is the menu button; the
                // connection line stays a plain view under it.
                Menu {
                    WorkspaceMenuItems(manager: self.manager, showingPairing: self.$showingPairing)
                } label: {
                    Text(self.store.profile.name).font(.headline).lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Switch workspace, pair, or export diagnostics")
                .accessibilityLabel("Workspace, \(self.store.profile.name)")
                .accessibilityIdentifier("sidebar-workspace-menu")
                self.connectionRow
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Connection, \(self.connection.text)")
            }
            #endif
            Spacer(minLength: 4)
            #if os(macOS)
            self.macBadges
            #endif
            Button(action: self.collapseToRail) {
                Image(systemName: "sidebar.squares.left")
                    #if os(iOS)
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    #else
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #if os(iOS)
            .hoverEffect(.highlight)
            #else
            .help("Collapse sidebar to a rail for writing (⌘\\)")
            #endif
            .accessibilityLabel("Collapse sidebar to rail")
            .accessibilityHint("Keeps pinned chats, search and new chat in a slim rail while you write.")
            .accessibilityIdentifier("sidebar-collapse-to-rail")
        }
        .padding(.vertical, 4)
    }

    #if os(macOS)
    /// Cross-workspace unread and this workspace's approvals, carried over from the old
    /// Mac header so neither signal is lost.
    @ViewBuilder private var macBadges: some View {
        if self.manager.unreadSessionCount > 0 {
            AggregateUnreadButton(count: self.manager.unreadSessionCount) {
                self.showingUnreadInbox = true
            }
            .popover(isPresented: self.$showingUnreadInbox, arrowEdge: .bottom) {
                UnreadInboxView(manager: self.manager, isPresented: self.$showingUnreadInbox)
            }
        }
        if !self.store.approvals.isEmpty {
            Label("\(self.store.approvals.count)", systemImage: "checkmark.shield.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(CastBrand.accent)
                .accessibilityLabel("\(self.store.approvals.count) pending approvals")
        }
    }
    #endif
}

/// The collapsed sidebar: a slim, scrollable column of the actions a writer reaches for
/// without leaving the keyboard canvas. Pinned chats show project icons or monograms; everything else
/// stays in the full sidebar one tap (or ⌘\) away.
struct WorkspaceRail: View {
    let store: ChatStore
    let expand: () -> Void
    let search: () -> Void
    let showNeedsYou: () -> Void
    /// Mac only: iOS reaches Results through its tab bar.
    var showResults: (() -> Void)? = nil
    @ScaledMetric(relativeTo: .body) private var scaledWidth: CGFloat = 60
    @State private var showingNewChat = false

    @State private var movingPin: (key: String, offset: CGFloat)?
    @State private var iconMenuKey: String?
    @State private var pinFrames: [String: CGRect] = [:]

    static func monogram(for title: String) -> String {
        let words = title.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" })
        let letters = words.prefix(2).compactMap { $0.first(where: { $0.isLetter || $0.isNumber }) }
        let text = String(letters).uppercased()
        return text.isEmpty ? "#" : text
    }

    var body: some View {
        let pinned = self.store.personalChats.filter { self.store.isSessionPinned($0.key) }
        let attention = CastNavigationCounts.needsYou(self.store.workAttentionItems(at: Date()))
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 4) {
                Button(action: self.expand) {
                    CastBrandMark(size: 30).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show sidebar (⌘\\)")
                .accessibilityLabel("Show sidebar")
                .accessibilityIdentifier("rail-expand-sidebar")
                .padding(.bottom, 4)
                self.railButton("New chat", systemImage: "square.and.pencil", id: "rail-new-chat") {
                    self.showingNewChat = true
                }
                self.railButton("Search", systemImage: "magnifyingglass", id: "rail-search", action: self.search)
                if attention > 0 {
                    self.railButton("Needs you", systemImage: "hand.raised.fill", id: "rail-needs-you", action: self.showNeedsYou)
                        .overlay(alignment: .topTrailing) {
                            Text("\(attention)")
                                .font(.caption2.weight(.bold)).monospacedDigit()
                                .foregroundStyle(CastBrand.onAccent)
                                .padding(.horizontal, 4)
                                .background(Capsule().fill(CastBrand.accent))
                                .accessibilityHidden(true)
                        }
                        .accessibilityValue("\(attention)")
                }
                if let showResults {
                    self.railButton("Results", systemImage: "square.grid.2x2", id: "rail-results", action: showResults)
                }
                if !pinned.isEmpty {
                    Divider().frame(width: 28).padding(.vertical, 6)
                    ForEach(pinned) { row in
                        self.pinnedButton(row)
                            .offset(y: movingPin?.key == row.key ? movingPin?.offset ?? 0 : 0)
                            .background {
                                GeometryReader { proxy in
                                    Color.clear.preference(key: RailPinFrames.self, value: [row.key: proxy.frame(in: .named("pin-rail"))])
                                }
                            }
                            .zIndex(movingPin?.key == row.key ? 1 : 0)
                            #if os(iOS)
                            .overlay {
                                RailPinTouch(tap: { store.selectFromSidebar(row.key) }) { phase, delta in
                                    switch phase {
                                    case .began, .changed: movingPin = (row.key, delta)
                                    case .ended:
                                        let center = pinFrames[row.key]?.midY ?? 0
                                        finishPin(row, at: center + delta, displacement: delta, pins: pinned)
                                    default: movingPin = nil
                                    }
                                }
                                .accessibilityHidden(true)
                            }
                            #else
                            .simultaneousGesture(
                                // A primary-button drag moves the pin; scroll-wheel events
                                // (including two-finger scrolling) stay with the ScrollView.
                                DragGesture(minimumDistance: 5, coordinateSpace: .named("pin-rail"))
                                    .onChanged { drag in
                                        movingPin = (row.key, drag.translation.height)
                                    }
                                    .onEnded { drag in
                                        finishPin(row, at: drag.location.y, displacement: drag.translation.height, pins: pinned)
                                    })
                            #endif
                    }
                }
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
        }
        .coordinateSpace(name: "pin-rail")
        .onPreferenceChange(RailPinFrames.self) { pinFrames = $0 }
        .frame(width: min(max(self.scaledWidth, 60), 84))
        .background(.bar)
        .overlay(alignment: .trailing) { Divider() }
        .sheet(isPresented: self.$showingNewChat) { NewPersonalChatView(store: self.store) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace rail")
    }

    private func finishPin(_ row: SessionRow, at y: CGFloat, displacement: CGFloat, pins: [SessionRow]) {
        movingPin = nil
        guard abs(displacement) >= 10 else {
            // A touch hold is the only way to icon actions on iPad. A Mac mouse has the
            // right-click menu, and a hold that didn't move was just a slow click.
            #if os(iOS)
            iconMenuKey = row.key
            #endif
            return
        }
        guard let from = pins.firstIndex(where: { $0.key == row.key }),
              let to = pins.firstIndex(where: { pin in
                  guard pin.key != row.key, let frame = pinFrames[pin.key] else { return false }
                  return abs(frame.midY - y) <= frame.height / 2 + 2
              }) else { return }
        withAnimation { store.movePinnedChat(row.key, by: to - from) }
    }

    private func railButton(_ title: String, systemImage: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .hoverEffect(.highlight)
        #else
        .modifier(MacHoverHighlight())
        #endif
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
    }

    private func pinnedButton(_ row: SessionRow) -> some View {
        let title = self.store.chatTitle(row)
        let selected = SessionKeyMatcher.matches(self.store.selectedSessionKey, row.key)
        let unread = self.store.unreadCount(for: row.key) > 0 || row.isUnread
        let pinnedKeys = self.store.personalChats.filter { self.store.isSessionPinned($0.key) }.map(\.key)
        let position = pinnedKeys.firstIndex(of: row.key)
        return RailChatButton(store: store, workspace: store.profile.id, row: row, title: title, selected: selected, unread: unread, menuPresented: Binding(
            get: { iconMenuKey == row.key }, set: { iconMenuKey = $0 ? row.key : nil }),
            pinActions: RailPinActions(
                canMoveUp: (position ?? 0) > 0,
                canMoveDown: position.map { $0 < pinnedKeys.count - 1 } ?? false,
                move: { offset in withAnimation { self.store.movePinnedChat(row.key, by: offset) } },
                unpin: { withAnimation { self.store.toggleSessionPinned(row.key) } })) {
            self.store.selectFromSidebar(row.key)
        }
    }
}

/// The sidebar row's pin actions, offered from the rail's context menu too.
struct RailPinActions {
    let canMoveUp: Bool
    let canMoveDown: Bool
    let move: (Int) -> Void
    let unpin: () -> Void
}

#if os(macOS)
/// Mouse hover feedback for rail buttons: the same soft brand fill a selected row uses.
private struct MacHoverHighlight: ViewModifier {
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 9).fill(self.hovered ? CastBrand.selectionFill : .clear))
            .onHover { self.hovered = $0 }
    }
}
#endif

#if os(iOS)
/// UIKit's discrete hold fails as soon as the finger starts swiping, leaving the scroll
/// view's pan recognizer in charge. Only a recognized hold can move or drop a pin.
private struct RailPinTouch: UIViewRepresentable {
    let tap: () -> Void
    let update: (UIGestureRecognizer.State, CGFloat) -> Void

    final class Coordinator: NSObject {
        var parent: RailPinTouch
        private var startY: CGFloat = 0
        init(_ parent: RailPinTouch) { self.parent = parent }
        @objc func tapped() { parent.tap() }
        @objc func held(_ hold: UILongPressGestureRecognizer) {
            let y = hold.location(in: hold.view?.window).y
            if hold.state == .began { startY = y }
            parent.update(hold.state, y - startY)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.held(_:)))
        hold.minimumPressDuration = 0.45
        hold.allowableMovement = 8
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        tap.require(toFail: hold)
        view.addGestureRecognizer(hold)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.parent = self }
}
#endif

private struct RailPinFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, newer in newer })
    }
}

enum ChatArtwork {
    static func thumbnail(from source: CGImageSource) throws -> Data {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 128
        ]
        let data = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileReadCorruptFile) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileReadCorruptFile) }
        return data as Data
    }

    static func compactProjectIcon(_ data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw CocoaError(.fileReadCorruptFile) }
        for size in [96, 64, 48, 32] {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: size]
            let bytes = NSMutableData()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
            if CGImageDestinationFinalize(destination), bytes.length <= 3000 { return bytes as Data }
        }
        throw CocoaError(.fileWriteUnknown)
    }

    static func key(workspace: String, session: String) -> String {
        "cast.railIcon." + Data(workspace.utf8).base64EncodedString() + "." + Data(session.utf8).base64EncodedString()
    }

    static func asset(category: String?, title: String) -> String? {
        for name in [category, title].compactMap({ $0 }) {
            let normalized = name.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            switch normalized {
            case "cast": return "CastMark"
            case "cackles": return "RailCackles"
            case "runpr", "run pr": return "RailRunPR"
            case "sidebrain", "side brain": return "RailSidebrain"
            case "paper pal", "paperpal": return "RailPaperPal"
            case "hype lab", "hypelab": return "RailHypeLab"
            default: continue
            }
        }
        return nil
    }

    static func image(custom: Data, category: String?, title: String) -> Image? {
        if !custom.isEmpty,
           let source = CGImageSourceCreateWithData(custom as CFData, nil),
           let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return Image(decorative: cg, scale: 1)
        }
        return asset(category: category, title: title).map { Image($0) }
    }
}

struct ChatPhotoPicker: ViewModifier {
    let iconKey: String?
    @Binding var isPresented: Bool
    var save: ((Data) throws -> Void)? = nil
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var importFailed = false

    func body(content: Content) -> some View {
        content
        .photosPicker(isPresented: $isPresented, selection: $selectedPhoto, matching: .images)
        .task(id: selectedPhoto) {
            guard let photo = selectedPhoto, let iconKey else { return }
            do {
                guard let bytes = try await photo.loadTransferable(type: Data.self),
                      let source = CGImageSourceCreateWithData(bytes as CFData, nil)
                else { throw CocoaError(.fileReadCorruptFile) }
                try Task.checkCancellation()
                let data = try ChatArtwork.thumbnail(from: source)
                if let save { try save(data) } else { UserDefaults.standard.set(data, forKey: iconKey) }
            } catch {
                if !Task.isCancelled { importFailed = true }
            }
            if !Task.isCancelled { selectedPhoto = nil }
        }
        .alert("Couldn’t read that photo", isPresented: $importFailed) { Button("OK", role: .cancel) {} }
    }
}

/// Where a new chat icon comes from. Shared by rail pins and sidebar rows so both offer the
/// same choices in the same order.
enum ChatIconSource: Equatable {
    case photos, files
}

/// The icon actions for one chat: Files first on the Mac (where images live in folders),
/// Photos first on iOS; reset only when a custom icon exists.
struct ChatIconMenuItems: View {
    let choose: (ChatIconSource) -> Void
    @AppStorage private var customIcon: Data

    let store: ChatStore
    let scope: String

    init(store: ChatStore, scope: String, iconKey: String, choose: @escaping (ChatIconSource) -> Void) {
        self.store = store
        self.scope = scope
        self.choose = choose
        _customIcon = AppStorage(wrappedValue: Data(), iconKey)
    }

    var body: some View {
        #if os(macOS)
        Button("Choose from Files…", systemImage: "folder") { self.choose(.files) }
        Button("Choose from Photos…", systemImage: "photo.on.rectangle") { self.choose(.photos) }
        #else
        Button("Choose from Photos…", systemImage: "photo.on.rectangle") { self.choose(.photos) }
        Button("Choose from Files…", systemImage: "folder") { self.choose(.files) }
        #endif
        if !customIcon.isEmpty, store.projectIcon(scope) == nil {
            Button(scope.hasPrefix("chat:") ? "Sync This Icon Across Devices" : "Use This Chat Icon for Project") {
                do { store.setProjectIcon(try ChatArtwork.compactProjectIcon(customIcon), project: scope, workspace: store.profile.id) }
                catch { store.showError("Could not read this chat icon.") }
            }
        }
        if !customIcon.isEmpty || store.projectIcon(scope) != nil {
            Button("Use automatic icon", systemImage: "arrow.counterclockwise") {
                store.setProjectIcon(Data(), project: scope, workspace: store.profile.id)
                customIcon = Data()
            }
        }
    }
}

/// Presents whichever picker a `ChatIconMenuItems` choice asked for and stores the
/// thumbnail under `iconKey`. One instance can serve a whole list: set the key, then the source.
struct ChatIconPicker: ViewModifier {
    let iconKey: String?
    @Binding var source: ChatIconSource?
    var save: ((Data) throws -> Void)? = nil
    @State private var importFailed = false

    private func presenting(_ kind: ChatIconSource) -> Binding<Bool> {
        Binding(get: { self.source == kind }, set: { if !$0, self.source == kind { self.source = nil } })
    }

    func body(content: Content) -> some View {
        content
            .modifier(ChatPhotoPicker(iconKey: self.iconKey, isPresented: self.presenting(.photos), save: save))
            .fileImporter(isPresented: self.presenting(.files), allowedContentTypes: [.image]) { result in
                guard let iconKey = self.iconKey else { return }
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw CocoaError(.fileReadCorruptFile) }
                    let data = try ChatArtwork.thumbnail(from: source)
                if let save { try save(data) } else { UserDefaults.standard.set(data, forKey: iconKey) }
                } catch {
                    if (error as NSError).code != NSUserCancelledError { self.importFailed = true }
                }
            }
            .alert("Couldn’t read that image", isPresented: self.$importFailed) {
                Button("OK", role: .cancel) {}
            } message: { Text("Choose another image file.") }
    }
}

struct ChatListArtwork: View {
    let title: String
    let category: String?
    let projectIcon: Data?
    @AppStorage private var customIcon: Data

    init(workspace: String, row: SessionRow, title: String, projectIcon: Data? = nil) {
        self.projectIcon = projectIcon
        self.title = title
        self.category = row.category
        _customIcon = AppStorage(wrappedValue: Data(), ChatArtwork.key(workspace: workspace, session: row.key))
    }

    var body: some View {
        if let icon = ChatArtwork.image(custom: projectIcon ?? customIcon, category: category, title: title) {
            icon.resizable().scaledToFill().frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 5))
        } else {
            Image(systemName: "bubble.left").foregroundStyle(.secondary)
        }
    }
}

private struct RailChatButton: View {
    let store: ChatStore
    let row: SessionRow
    let title: String
    let selected: Bool
    let unread: Bool
    let action: () -> Void
    let pinActions: RailPinActions
    @Binding var menuPresented: Bool
    @AppStorage private var customIcon: Data
    @State private var iconSource: ChatIconSource?
    private let iconKey: String

    init(store: ChatStore, workspace: String, row: SessionRow, title: String, selected: Bool, unread: Bool, menuPresented: Binding<Bool>,
         pinActions: RailPinActions, action: @escaping () -> Void) {
        self.row = row
        self.title = title
        self.store = store
        self.selected = selected
        self.unread = unread
        self._menuPresented = menuPresented
        self.pinActions = pinActions
        self.action = action
        self.iconKey = ChatArtwork.key(workspace: workspace, session: row.key)
        _customIcon = AppStorage(wrappedValue: Data(), ChatArtwork.key(workspace: workspace, session: row.key))
    }

    @ViewBuilder private var iconActions: some View {
        ChatIconMenuItems(store: store, scope: row.iconScope, iconKey: iconKey) { iconSource = $0 }
    }

    #if os(macOS)
    /// Right-click is the Mac's whole pin menu: the sidebar row's pin actions, then icons.
    @ViewBuilder private var contextActions: some View {
        Button("Unpin", systemImage: "pin.slash", action: pinActions.unpin)
        Button("Move up", systemImage: "arrow.up") { pinActions.move(-1) }
            .disabled(!pinActions.canMoveUp)
        Button("Move down", systemImage: "arrow.down") { pinActions.move(1) }
            .disabled(!pinActions.canMoveDown)
        Divider()
        iconActions
    }
    #endif

    private var projectSaver: ((Data) throws -> Void)? {
        let category = row.iconScope
        let workspace = store.profile.id
        return { store.setProjectIcon(try ChatArtwork.compactProjectIcon($0), project: category, workspace: workspace) }
    }

    private var icon: Image? {
        ChatArtwork.image(custom: store.projectIcon(row.iconScope) ?? customIcon, category: row.category, title: title)
    }

    var body: some View {
        Button(action: action) {
            Group {
                if let icon {
                    icon.resizable().scaledToFill()
                        .frame(width: 34, height: 34)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? CastBrand.accent : .clear, lineWidth: 2))
                } else {
                    Text(WorkspaceRail.monogram(for: title))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(selected ? AnyShapeStyle(CastBrand.onAccent) : AnyShapeStyle(.primary))
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(selected ? AnyShapeStyle(CastBrand.accent) : AnyShapeStyle(.quaternary)))
                }
            }
                .overlay(alignment: .topTrailing) {
                    if unread {
                        Circle().fill(CastBrand.accent).frame(width: 8, height: 8)
                            .overlay(Circle().stroke(.background, lineWidth: 1.5))
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .hoverEffect(.highlight)
        #else
        .modifier(MacHoverHighlight())
        .contextMenu { contextActions }
        #endif
        .confirmationDialog(row.hasIconProject ? "Project icon" : "Chat icon", isPresented: $menuPresented) { iconActions }
        .accessibilityAction(named: "Change icon") { menuPresented = true }
        .modifier(ChatIconPicker(iconKey: iconKey, source: $iconSource, save: projectSaver))
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(unread ? "Unread" : "")
        .accessibilityHint("Pinned chat")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }


}

/// Opens the unread notifications panel, which lists every chat carrying unread state (across
/// workspaces) and lets the reader jump to one or mark everything read at once.
private struct AggregateUnreadButton: View {
    let count: Int
    let action: () -> Void
    #if os(macOS)
    @State private var isHovered = false
    #endif

    var body: some View {
        #if os(iOS)
        self.button
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .hoverEffect(.highlight)
        #else
        self.button
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(self.isHovered ? CastBrand.selectionFill : .clear)
            }
            .onHover { self.isHovered = $0 }
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .help("Show unread notifications (⇧⌘U)")
        #endif
    }

    private var button: some View {
        Button(action: self.action) {
            Label("\(self.count)", systemImage: "bell.badge.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.blue)
                .monospacedDigit()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Unread conversations")
        .accessibilityValue("\(self.count)")
        .accessibilityHint("Opens the unread notifications panel.")
    }
}

struct ConnectionBadge: View {
    let workspaceName: String
    let state: GatewayConnectionState

    private var label: (text: String, color: Color) {
        switch self.state {
        case .connected: return (self.workspaceName, .green)
        case .connecting: return ("connecting…", .orange)
        case .waitingForApproval: return ("approve pairing", .orange)
        case .needsCredentials: return ("pair", .orange)
        case let .disconnected(reason): return (reason ?? "offline", .red)
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(self.label.color)
                .frame(width: 8, height: 8)
            Text(self.label.text)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: 220)
        .fixedSize()
    }
}

struct PresenceMenu: View {
    let store: ChatStore

    var body: some View {
        Menu {
            if self.store.presence.isEmpty {
                Text("No devices reporting presence")
            } else {
                ForEach(self.store.presence.prefix(12)) { entry in
                    Label(entry.host ?? entry.deviceFamily ?? "Device", systemImage: "circle.fill")
                }
            }
            Divider()
            Button("Rotate device token") { self.store.rotateDeviceToken() }
        } label: {
            Image(systemName: self.store.presence.isEmpty ? "person.crop.circle.badge.questionmark" : "person.2.circle.fill")
        }
        .accessibilityLabel("Connected devices and security")
    }
}
