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
            }) {
                PairWorkspaceView(
                    manager: self.manager,
                    initialConnectingWorkspaceID: self.pairingWorkspaceID)
                {
                    if self.pairingWorkspaceID != nil { self.manager.completeOnboarding() }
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
                self.pairingWorkspaceID = try self.manager.pair(name: "Workspace", setupCode: code)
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
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .sidebar
    /// Persisted writing mode: the sidebar collapses to a slim rail so a keyboard writer
    /// keeps navigation one click away without giving up the canvas. Only explicit toggles
    /// (the rail/header buttons, ⌘\ or the system sidebar button) change it; an automatic
    /// portrait collapse does not.
    @AppStorage(WorkspaceRailState.storageKey) private var writingRail = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var showingNotificationCenter = false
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
    @AppStorage("sidebar.tools.expanded") private var toolsExpanded = false

    private var workspaceTools: some View {
        DisclosureGroup(isExpanded: self.$toolsExpanded) {
            VStack(spacing: 0) {
                Button {
                    self.showingNeedsYou = true
                } label: {
                    HStack {
                        Label("All attention items", systemImage: "hand.raised")
                        Spacer()
                        Text("\(self.store.attentionItems.count)").monospacedDigit()
                    }.padding(.vertical, 9)
                }.buttonStyle(.plain)
                HStack {
                    Button("Search", systemImage: "magnifyingglass") { showingSearch = true }
                        .keyboardShortcut("k", modifiers: .command)
                    Spacer()
                    Button("Tasks", systemImage: "checklist") { showingTasks = true }
                }.buttonStyle(.plain).padding(.bottom, 9)
                Button("Activity", systemImage: "waveform.path.ecg") { showingActivity = true }
                    .buttonStyle(.plain).frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 9)
                Button("Deliverables", systemImage: "tray.full") { self.showingDeliverables = true }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 9)
                Button {
                    showingDownloads = true
                } label: {
                    HStack {
                        Label("Downloads", systemImage: "arrow.down.circle")
                        if store.downloads.activeCount > 0 { Text("\(store.downloads.activeCount)").monospacedDigit() }
                    }
                }.buttonStyle(.plain).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 9)
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 8) {
                Text("Tools").font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                if !self.toolsExpanded, !self.store.attentionItems.isEmpty {
                    Label("\(self.store.attentionItems.count)", systemImage: "hand.raised.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("\(self.store.attentionItems.count) items need you")
                }
                if !self.toolsExpanded, self.store.downloads.activeCount > 0 {
                    Label("\(self.store.downloads.activeCount)", systemImage: "arrow.down.circle")
                        .font(.caption)
                        .accessibilityLabel("\(self.store.downloads.activeCount) active downloads")
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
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

    private var railShortcut: some View {
        Button(self.writingRail ? "Show Sidebar" : "Collapse Sidebar to Rail") {
            self.setWritingRail(!self.writingRail)
        }
        .keyboardShortcut("\\", modifiers: .command)
        .disabled(!self.railEligible)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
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
                VStack(spacing: 0) {
                    WorkspaceSwitcher(
                        manager: self.manager,
                        showingPairing: self.$showingPairing,
                        collapseToRail: { self.setWritingRail(true) })
                    Divider()
                    self.workspaceTools
                    Divider()
                    SessionListView(store: self.store, showActivity: { self.showingActivity = true }, showNeedsYou: { self.showingNeedsYou = true })
                    Divider()
                    Button("Status & updates", systemImage: "info.circle") { self.showingStatus = true }
                        .buttonStyle(.plain).padding(10)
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
                        WorkspaceRail(
                            store: self.store,
                            expand: { self.setWritingRail(false) },
                            search: { self.showingSearch = true },
                            showNeedsYou: {
                                #if os(iOS)
                                self.tab = .needsYou
                                #else
                                self.showingNeedsYou = true
                                #endif
                            })
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                }
        }
        .background { self.railShortcut }
        .onAppear {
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
            if self.horizontalSizeClass == .compact, column == .sidebar { store.selectFromSidebar(nil) }
        }
        #endif
        .modifier(SideChatInspector(store: self.store, isPresented: self.sideChatPresentation))
        #if os(macOS)
        .toolbar { self.macToolbar }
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
                #if os(iOS)
                ChatDetailPlaceholder(store: self.store)
                #else
                ContentUnavailableView {
                    Label {
                        Text("Pick a conversation")
                    } icon: {
                        CastBrandMark(size: 56)
                    }
                } description: {
                    Text("Create a chat or keep an existing conversation from Manage Chats.")
                }
                #endif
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
            ToolbarItem(placement: .automatic) {
                Button {
                    self.showingActivity = true
                } label: {
                    Label("Activity", systemImage: "waveform.path.ecg")
                }
                .help("Recent tasks, failures, and scheduled run history")
            }
            ToolbarItem(placement: .automatic) {
                ConnectionBadge(workspaceName: self.store.profile.name, state: self.store.connectionState)
            }
            ToolbarItem(placement: .automatic) {
                PresenceMenu(store: self.store)
            }
    }
    #endif

    #if os(iOS)
    /// Everything that used to live in the sidebar "Tools" disclosure, minus Needs You and
    /// Deliverables, which are now tabs.
    private var moreMenu: some View {
        Menu {
            Menu("Workspace", systemImage: "square.stack") {
                WorkspaceMenuItems(manager: self.manager, showingPairing: self.$showingPairing)
            }
            Divider()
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
            Label("More", systemImage: "ellipsis")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("chats-more-menu")
    }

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

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingDownloads) { DeliverablesView(store: store, startsWithDownloads: true) }
            .sheet(isPresented: $showingSearch) { OperationsSearchView(store: store) }
            .sheet(isPresented: $showingTasks) { TasksView(store: store) }
            .sheet(isPresented: $showingNeedsYou) { NeedsYouView(store: store) }
            .sheet(isPresented: $showingStatus) { CastStatusView(store: store) }
            .sheet(isPresented: $showingDeliverables) { DeliverablesView(store: store) }
            .sheet(isPresented: $showingNotificationCenter) { OperationsNotificationCenterView(store: store) }
            .sheet(isPresented: $showingActivity) { AutomationRunsView(store: store) }
    }
}

#if os(iOS)
/// Regular-width empty detail (iPad, large landscape phones): quiet pinned shortcuts and New
/// chat instead of an empty greeting. Opening a chat stays an explicit tap, so read state is
/// never changed just by launching.
struct ChatDetailPlaceholder: View {
    let store: ChatStore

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
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if row.key != pinned.last?.key { Divider().padding(.leading, 14) }
                    }
                }
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .frame(maxWidth: 360)
            }
            Button { self.store.newPersonalChatPresented = true } label: {
                Label("New chat", systemImage: "square.and.pencil").frame(minWidth: 44, minHeight: 44)
            }
                .buttonStyle(.bordered)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Workspace choice, pairing, setup and diagnostics, shown from the Chats title menu.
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
        Button("Cast setup & privacy…", systemImage: "questionmark.circle") { self.manager.presentOnboarding() }
        ShareLink(item: CastLifecycleDiagnostics.diagnosticsExportURL(), preview: SharePreview("Cast Diagnostics")) {
            Label("Export diagnostics…", systemImage: "square.and.arrow.up")
        }
    }
}
#endif

struct WorkspaceSwitcher: View {
    @ObservedObject var manager: WorkspaceManager
    @Binding var showingPairing: Bool
    var collapseToRail: (() -> Void)? = nil
    @State private var showingUnreadInbox = false

    var body: some View {
        HStack(spacing: 10) {
            CastBrandMark(size: 22)
            Menu {
                ForEach(self.manager.profiles) { profile in
                    Button {
                        self.manager.select(profile.id)
                    } label: {
                        Label(profile.name, systemImage: profile.id == self.manager.selectedWorkspaceID ? "checkmark.circle.fill" : "circle")
                    }
                }
                Divider()
                Button("Pair workspace…", systemImage: "qrcode.viewfinder") { self.showingPairing = true }
                Button("Cast setup & privacy…", systemImage: "questionmark.circle") {
                    self.manager.presentOnboarding()
                }
                ShareLink(
                    item: CastLifecycleDiagnostics.diagnosticsExportURL(),
                    preview: SharePreview("Cast Diagnostics"))
                {
                    Label("Export diagnostics…", systemImage: "square.and.arrow.up")
                }
            } label: {
                Text(self.manager.selectedStore.profile.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel("Workspace, \(self.manager.selectedStore.profile.name)")
            Spacer()
            if self.manager.unreadSessionCount > 0 {
                AggregateUnreadButton(count: self.manager.unreadSessionCount) {
                    self.showingUnreadInbox = true
                }
                #if os(macOS)
                .popover(isPresented: self.$showingUnreadInbox, arrowEdge: .bottom) {
                    UnreadInboxView(manager: self.manager, isPresented: self.$showingUnreadInbox)
                }
                #else
                .sheet(isPresented: self.$showingUnreadInbox) {
                    UnreadInboxView(manager: self.manager, isPresented: self.$showingUnreadInbox)
                }
                #endif
            }
            if !self.manager.selectedStore.approvals.isEmpty {
                Label("\(self.manager.selectedStore.approvals.count)", systemImage: "checkmark.shield.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityLabel("\(self.manager.selectedStore.approvals.count) pending approvals")
            }
            if let collapseToRail {
                Button(action: collapseToRail) {
                    Image(systemName: "sidebar.squares.left").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Collapse sidebar to a rail for writing (⌘\\)")
                .accessibilityLabel("Collapse sidebar to rail")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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
/// the way into writing mode. Workspace switching stays in the title menu.
#if os(iOS)
struct WorkspaceSidebarHeader: View {
    let store: ChatStore
    let collapseToRail: () -> Void

    private var connection: (text: String, color: Color) {
        switch self.store.connectionState {
        case .connected: return ("Connected", .green)
        case .connecting: return ("Connecting…", .orange)
        case .waitingForApproval: return ("Approve pairing", .orange)
        case .needsCredentials: return ("Needs pairing", .orange)
        case .disconnected: return ("Offline", .red)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            CastBrandMark(size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(self.store.profile.name)
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(self.connection.color).frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(self.connection.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(self.store.profile.name), \(self.connection.text)")
            Spacer(minLength: 4)
            Button(action: self.collapseToRail) {
                Image(systemName: "sidebar.squares.left")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel("Collapse sidebar to rail")
            .accessibilityHint("Keeps pinned chats, search and new chat in a slim rail while you write.")
            .accessibilityIdentifier("sidebar-collapse-to-rail")
        }
        .padding(.vertical, 4)
    }
}
#endif

/// The collapsed sidebar: a slim, scrollable column of the actions a writer reaches for
/// without leaving the keyboard canvas. Pinned chats show project icons or monograms; everything else
/// stays in the full sidebar one tap (or ⌘\) away.
struct WorkspaceRail: View {
    let store: ChatStore
    let expand: () -> Void
    let search: () -> Void
    let showNeedsYou: () -> Void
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
                                LongPressGesture(minimumDuration: 0.45, maximumDistance: 8)
                                    .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("pin-rail")))
                                    .onChanged { phase in
                                        if case let .second(true, drag) = phase {
                                            movingPin = (row.key, drag?.translation.height ?? 0)
                                        }
                                    }
                                    .onEnded { phase in
                                        if case let .second(true, drag) = phase {
                                            finishPin(row, at: drag?.location.y ?? 0, displacement: drag?.translation.height ?? 0, pins: pinned)
                                        } else { movingPin = nil }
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
            iconMenuKey = row.key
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
        #endif
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
    }

    private func pinnedButton(_ row: SessionRow) -> some View {
        let title = self.store.chatTitle(row)
        let selected = SessionKeyMatcher.matches(self.store.selectedSessionKey, row.key)
        let unread = self.store.unreadCount(for: row.key) > 0 || row.isUnread
        return RailChatButton(workspace: store.profile.id, row: row, title: title, selected: selected, unread: unread, menuPresented: Binding(
            get: { iconMenuKey == row.key }, set: { iconMenuKey = $0 ? row.key : nil })) {
            self.store.selectFromSidebar(row.key)
        }
    }
}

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
                UserDefaults.standard.set(try ChatArtwork.thumbnail(from: source), forKey: iconKey)
            } catch {
                if !Task.isCancelled { importFailed = true }
            }
            if !Task.isCancelled { selectedPhoto = nil }
        }
        .alert("Couldn’t read that photo", isPresented: $importFailed) { Button("OK", role: .cancel) {} }
    }
}

struct ChatListArtwork: View {
    let title: String
    let category: String?
    @AppStorage private var customIcon: Data

    init(workspace: String, row: SessionRow, title: String) {
        self.title = title
        self.category = row.category
        _customIcon = AppStorage(wrappedValue: Data(), ChatArtwork.key(workspace: workspace, session: row.key))
    }

    var body: some View {
        if let icon = ChatArtwork.image(custom: customIcon, category: category, title: title) {
            icon.resizable().scaledToFill().frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 5))
        } else {
            Image(systemName: "bubble.left").foregroundStyle(.secondary)
        }
    }
}

private struct RailChatButton: View {
    let row: SessionRow
    let title: String
    let selected: Bool
    let unread: Bool
    let action: () -> Void
    @Binding var menuPresented: Bool
    @AppStorage private var customIcon: Data
    @State private var choosingIcon = false
    @State private var choosingPhoto = false
    private let iconKey: String
    @State private var importFailed = false

    init(workspace: String, row: SessionRow, title: String, selected: Bool, unread: Bool, menuPresented: Binding<Bool>, action: @escaping () -> Void) {
        self.row = row
        self.title = title
        self.selected = selected
        self.unread = unread
        self._menuPresented = menuPresented
        self.action = action
        self.iconKey = ChatArtwork.key(workspace: workspace, session: row.key)
        _customIcon = AppStorage(wrappedValue: Data(), ChatArtwork.key(workspace: workspace, session: row.key))
    }

    @ViewBuilder private var iconActions: some View {
            Button("Choose from Photos…", systemImage: "photo.on.rectangle") { choosingPhoto = true }
            Button("Choose from Files…", systemImage: "folder") { choosingIcon = true }
            if !customIcon.isEmpty {
                Button("Use automatic icon", systemImage: "arrow.counterclockwise") { customIcon = Data() }
            }
    }

    private var icon: Image? {
        ChatArtwork.image(custom: customIcon, category: row.category, title: title)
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
        #endif
        #if os(macOS)
        .contextMenu { iconActions }
        #endif
        .confirmationDialog("Chat icon", isPresented: $menuPresented) { iconActions }
        .accessibilityAction(named: "Change icon") { menuPresented = true }
        .modifier(ChatPhotoPicker(iconKey: iconKey, isPresented: $choosingPhoto))
        .fileImporter(isPresented: $choosingIcon, allowedContentTypes: [.image]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw CocoaError(.fileReadCorruptFile) }
                customIcon = try ChatArtwork.thumbnail(from: source)
            } catch {
                if (error as NSError).code != NSUserCancelledError { importFailed = true }
            }
        }
        .alert("Couldn’t read that image", isPresented: $importFailed) {
            Button("OK", role: .cancel) {}
        } message: { Text("Choose another image file.") }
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
