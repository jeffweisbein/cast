import SwiftUI

/// How unpinned chats are listed. Pinned chats always keep the order the user chose.
enum PersonalChatOrder: String, CaseIterable, Identifiable {
    case name
    case recent

    var id: String { self.rawValue }
    var title: String { self == .name ? "Name" : "Recent activity" }
    static let storageKey = "sidebar.otherChatsOrder"

    /// Newest activity first; chats with no timestamp keep their relative name order last.
    static func ordered(_ rows: [SessionRow], by order: Self) -> [SessionRow] {
        guard order == .recent else { return rows }
        return rows.enumerated().sorted { lhs, rhs in
            switch (lhs.element.updatedDate, rhs.element.updatedDate) {
            case let (l?, r?) where l != r: return l > r
            case (.some, .none): return true
            case (.none, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    static func sectionTitle(_ order: Self, hasPinned: Bool) -> String {
        if order == .recent { return "Recent" }
        return hasPinned ? "Other chats" : "Your chats"
    }
}

/// A flat personal chat list. Gateway inventory belongs in Manage Chats, not navigation.
struct SessionListView<NavigationHeader: View, NavigationFooter: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let store: ChatStore
    var showActivity: (() -> Void)?
    var showNeedsYou: (() -> Void)?
    private let navigationHeader: NavigationHeader
    private let navigationFooter: NavigationFooter

    init(store: ChatStore, showActivity: (() -> Void)? = nil, showNeedsYou: (() -> Void)? = nil,
         @ViewBuilder navigationHeader: () -> NavigationHeader = { EmptyView() },
         @ViewBuilder navigationFooter: () -> NavigationFooter = { EmptyView() }) {
        self.store = store
        self.showActivity = showActivity
        self.showNeedsYou = showNeedsYou
        self.navigationHeader = navigationHeader()
        self.navigationFooter = navigationFooter()
    }

    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var visibleChatKeys: Set<String> = []
    private var activePreviewKeys: [String] {
        guard scenePhase == .active, case .connected = store.connectionState else { return [] }
        return visibleChatKeys.sorted()
    }
    #endif

    @State private var iconProject: String?
    @State private var iconWorkspace = ""
    private var projectSaver: ((Data) throws -> Void)? {
        guard let iconProject else { return nil }
        let workspace = iconWorkspace
        return { store.setProjectIcon(try ChatArtwork.compactProjectIcon($0), project: iconProject, workspace: workspace) }
    }
    @State private var iconPhotoKey: String?
    @State private var iconSource: ChatIconSource?
    #if os(macOS)
    @State private var pinHitTargets = MacPinHitTargets()
    #endif
    @State private var managing = false
    @State private var renaming: SessionRow?
    @State private var renameText = ""
    @State private var query = ""
    @State private var workFilter: ChatWorkFilter = .all
    @AppStorage(PersonalChatOrder.storageKey) private var otherChatsOrder: PersonalChatOrder = .name
    /// Re-evaluates time-bound states (question/approval/agent-note expiry) without a
    /// per-row timer; the sidebar is reduced once per tick.
    @State private var stateClock = Date()

    private var selection: Binding<String?> {
        Binding(get: { store.isSideChatPresented ? store.sideChat?.sessionKey : store.selectedSessionKey },
                set: { key in
                    // List can clear selection when its rows are refreshed. The
                    // compact split view owns Back, not the list's transient nil.
                    if let key { store.selectFromSidebar(key) }
                })
    }
    private var rows: [SessionRow] {
        store.personalChats.filter { query.isEmpty || store.chatTitle($0).localizedCaseInsensitiveContains(query) }
    }
    static func emptyFilterMessage(_ filter: ChatWorkFilter) -> String {
        switch filter {
        case .working: return "No chats are working right now."
        case .needsYou: return "Nothing needs you right now."
        case .review: return "No shared files are waiting for review."
        case .all: return "No chats."
        }
    }
    /// One pass per sidebar evaluation; rows read the dictionary and never touch transcripts.
    private func workStates(for rows: [SessionRow]) -> [String: ChatWorkState] {
        store.chatWorkStates(for: rows, at: max(stateClock, Date()))
    }
    private func filterCounts(_ states: [String: ChatWorkState]) -> [ChatWorkFilter: Int] {
        var counts: [ChatWorkFilter: Int] = [:]
        for state in states.values { counts[state.filter, default: 0] += 1 }
        return counts
    }
    var body: some View {
        @Bindable var store = store
        sidebar
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                stateClock = Date()
            }
        }
        .task(id: store.lastChatCleanupKey) {
            guard store.lastChatCleanupKey != nil else { return }
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            store.dismissChatCleanup()
        }
        .modifier(ChatIconPicker(iconKey: iconPhotoKey, source: $iconSource, save: projectSaver))
        .sheet(isPresented: $managing) { ManagePersonalChatsView(store: store) }
        #if os(iOS)
        // The Mac presents New chat from the window (WorkspaceContentView) so it also opens
        // while the sidebar is collapsed to the rail.
        .sheet(isPresented: $store.newPersonalChatPresented) { NewPersonalChatView(store: store) }
        #endif
        .alert("Rename chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Chat name", text: $renameText)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Save") {
                if let row = renaming { store.updatePersonalChat(row.key) { $0.title = renameText.trimmingCharacters(in: .whitespacesAndNewlines) } }
                renaming = nil
            }.disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || renameText.count > 100)
        }
    }

    @ViewBuilder private var sidebar: some View {
        #if os(iOS)
        GeometryReader { geometry in
            // The keyboard reduces available height even on a wide/regular-width phone.
            // Keep one scroll owner: fixed chrome must never squeeze the chats to zero.
            let shortHeight = geometry.size.height < 420
            let states = workStates(for: store.personalChats)
            List(selection: selection) {
                if !shortHeight { navigationHeader.sidebarChromeRow() }
                chatControls(compact: shortHeight, states: states).sidebarChromeRow()
                chatRows(compact: shortHeight, states: states)
                notices.sidebarChromeRow()
                manageButton.sidebarChromeRow()
                if shortHeight { navigationHeader.sidebarChromeRow() }
                navigationFooter.sidebarChromeRow()
            }
            .task(id: activePreviewKeys) {
                let keys = activePreviewKeys
                guard !keys.isEmpty else { return }
                // Coalesce rows appearing together and cancel work while scrolling or suspended.
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                while !Task.isCancelled {
                    await store.refreshVisibleSidebar(keys)
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                }
            }
            .listStyle(.sidebar)
            .contentMargins(.top, shortHeight ? 0 : nil, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
            // Thumb-zone actions: pinned switcher + New chat. Dropped while the keyboard
            // leaves too little height, so rows always keep the scroll space.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !shortHeight { ChatsBottomControls(store: store) }
            }
            .refreshable { await store.refreshSessions(); await store.refreshSideChats(); await store.syncChatSidebar() }
        }
        #else
        let states = workStates(for: store.personalChats)
        VStack(spacing: 0) {
            chatControls(compact: false, states: states)
            List(selection: selection) { chatRows(compact: false, states: states) }
                .listStyle(.sidebar)
                .refreshable { await store.refreshSessions(); await store.refreshSideChats(); await store.syncChatSidebar() }
            notices
            manageButton
        }
        #endif
    }

    private func chatControls(compact: Bool, states: [String: ChatWorkState]) -> some View {
        VStack(spacing: 0) {
            #if os(macOS)
            if !compact {
                HStack {
                    Text("Chats").font(.headline)
                    Spacer()
                    newChatButton
                }.padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)
            }
            #endif
            // iOS: the navigation bar already says "Chats" and New chat lives in the bottom
            // controls, so the list starts directly with search.
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search chats", text: $query).textFieldStyle(.plain)
                    .accessibilityIdentifier("personal-chat-search")
                orderMenu
                // Short heights (landscape phone, keyboard up) drop the bottom controls, so
                // New chat stays reachable inline instead.
                if compact { newChatButton }
            }.padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 12).padding(.bottom, 8)
                #if os(iOS)
                .padding(.top, compact ? 0 : 4)
                #endif
            // Counts follow the search text so a chip never promises rows the list hides.
            let searchedKeys = Set(rows.map { SessionKeyMatcher.canonical($0.key) })
            let counts = filterCounts(states.filter { searchedKeys.contains($0.key) })
            if !compact, workFilter != .all || counts.values.contains(where: { $0 > 0 }) {
                ChatFilterBar(filter: $workFilter, counts: counts).padding(.bottom, 6)
            }
        }
    }

    /// Pinned stays first and user-ordered; this only reorders the rest.
    private var orderMenu: some View {
        Menu {
            Picker("Sort other chats", selection: $otherChatsOrder) {
                ForEach(PersonalChatOrder.allCases) { order in
                    Text(order.title).tag(order)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: otherChatsOrder == .recent ? "clock" : "arrow.up.arrow.down")
                .foregroundStyle(otherChatsOrder == .recent ? AnyShapeStyle(CastBrand.accent) : AnyShapeStyle(.secondary))
                #if os(iOS)
                .frame(width: 44, height: 44)
                #endif
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        #if os(iOS)
        // Keep the search row its original height; the 44pt hit area overhangs it.
        .padding(.vertical, -11)
        #endif
        .help("Sort chats")
        .accessibilityLabel("Sort chats")
        .accessibilityValue(otherChatsOrder.title)
        .accessibilityIdentifier("personal-chat-order")
    }

    private var newChatButton: some View {
        Button { store.newPersonalChatPresented = true } label: {
            #if os(iOS)
            Image(systemName: "square.and.pencil").frame(width: 44, height: 44).contentShape(Rectangle())
            #else
            Image(systemName: "square.and.pencil").frame(width: 28, height: 28)
            #endif
        }
        .buttonStyle(.plain).help("New chat")
        .accessibilityLabel("New chat").accessibilityIdentifier("personal-new-chat")
        #if os(iOS)
        // The Mac binds ⌘N once, in the File menu (CastWorkspaceCommands).
        .keyboardShortcut("n", modifiers: .command)
        #endif
    }

    @ViewBuilder private func chatRows(compact: Bool, states: [String: ChatWorkState]) -> some View {
        let searched = self.rows
        // Filtering keeps the pinned-first, user-chosen order; it never re-sorts by state.
        let rows = ChatWorkStateReducer.filter(searched, by: compact ? .all : workFilter, states: states)
        let pinned = rows.filter { store.isSessionPinned($0.key) }
        let other = PersonalChatOrder.ordered(rows.filter { !store.isSessionPinned($0.key) }, by: otherChatsOrder)
        if compact {
            ForEach(pinned + other) { chatRow($0, state: states[SessionKeyMatcher.canonical($0.key)]) }
        } else {
            if !pinned.isEmpty {
                Section("Pinned") {
                    #if os(macOS)
                    ForEach(pinned) { row in
                        let content = chatRow(row, state: states[SessionKeyMatcher.canonical(row.key)])
                        if query.isEmpty && workFilter == .all {
                            content.modifier(MacPinnedRowDrag(key: row.key, targets: pinHitTargets) { target in
                                guard let from = pinned.firstIndex(where: { $0.key == row.key }),
                                      let to = pinned.firstIndex(where: { $0.key == target }) else { return }
                                withAnimation { store.movePinnedChat(row.key, by: to - from) }
                            })
                        } else {
                            content
                        }
                    }
                    #else
                    ForEach(pinned) { chatRow($0, state: states[SessionKeyMatcher.canonical($0.key)]) }
                        .onMove(perform: query.isEmpty && workFilter == .all ? { offsets, destination in
                            guard offsets.count == 1, let from = offsets.first else { return }
                            let to = destination > from ? destination - 1 : destination
                            store.movePinnedChat(pinned[from].key, by: to - from)
                        } : nil)
                    #endif
                }
            }
            if !other.isEmpty {
                Section(PersonalChatOrder.sectionTitle(otherChatsOrder, hasPinned: !pinned.isEmpty)) {
                    ForEach(other) { chatRow($0, state: states[SessionKeyMatcher.canonical($0.key)]) }
                }
            }
        }
        if rows.isEmpty {
            if !searched.isEmpty, workFilter != .all {
                VStack(alignment: .leading, spacing: 6) {
                    Text(query.isEmpty ? Self.emptyFilterMessage(workFilter) : "No matching chats in \(workFilter.title).")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Show all chats") { workFilter = .all }.buttonStyle(.borderless)
                }.padding(.vertical, 8)
            } else {
                Text(query.isEmpty ? "Create a chat or choose an existing one in Manage Chats." : "No matching chats.")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
            }
        }
    }

    @ViewBuilder private var notices: some View {
        if let notice = store.chatSidebarSyncNotice { VStack(alignment: .leading) { Text(notice); Button("Refresh") { Task { await store.syncChatSidebar() } } }.font(.caption).padding(10) }
        if let update = store.updateNotice { Text(update).font(.caption).foregroundStyle(.secondary).padding(10) }
        if let notice = store.sessionsSyncNotice {
            HStack {
                Image(systemName: "wifi.exclamationmark")
                Text(notice).lineLimit(2)
                Button("Retry") { store.retrySessionsNow() }.buttonStyle(.borderless)
            }.font(.caption).foregroundStyle(.secondary).padding(10)
        }
        if store.lastChatCleanupKey != nil {
            HStack {
                Text("Chat removed from list").font(.caption)
                Spacer()
                Button("Undo") { store.undoChatCleanup() }.buttonStyle(.borderless)
                    .accessibilityIdentifier("chat-cleanup-undo")
            }.padding(10)
        }
    }

    private var manageButton: some View {
        VStack(spacing: 0) {
            Divider()
            Button { managing = true } label: {
                Label("Manage Chats", systemImage: "tray").frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityIdentifier("manage-chats")
        }
    }

    @ViewBuilder private func chatRow(_ row: SessionRow, state: ChatWorkState?) -> some View {
        #if os(macOS)
        // Hover lives in each row: list-level hover state re-evaluated the whole sidebar,
        // work states included, every time the pointer crossed a row boundary.
        RowHoverReveal { hovering in self.chatRowContent(row, state: state, hovering: hovering) }
        #else
        self.chatRowContent(row, state: state, hovering: false)
            .onAppear { visibleChatKeys.insert(row.key) }
            .onDisappear { visibleChatKeys.remove(row.key) }
        #endif
    }

    private func chatRowContent(_ row: SessionRow, state: ChatWorkState?, hovering: Bool) -> some View {
        let latest = store.sidebarMessage(for: row)
        return HStack(spacing: 4) {
            Button { store.selectFromSidebar(row.key) } label: {
                PersonalChatRowLabel(
                    title: store.chatTitle(row),
                    preview: latest.text,
                    updated: latest.date,
                    unread: store.unreadCount(for: row.key) > 0 || row.isUnread,
                    state: state,
                    artwork: ChatListArtwork(workspace: store.profile.id, row: row, title: store.chatTitle(row), projectIcon: store.projectIcon(row.iconScope)))
            }.buttonStyle(.plain).accessibilityIdentifier("personal-chat-" + row.key)
            Menu { actions(row) } label: {
                #if os(macOS)
                // Hover/selection only on the Mac; the menu itself stays in place (and in the
                // accessibility tree), only its glyph fades, so the row never shifts.
                Image(systemName: "ellipsis").foregroundColor(colorScheme == .dark ? Color.white.opacity(0.8) : Color.black.opacity(0.6))
                    .opacity(hovering || isSelected(row) ? 1 : 0)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
                #else
                Image(systemName: "ellipsis").foregroundColor(colorScheme == .dark ? Color.white.opacity(0.8) : Color.black.opacity(0.6)).frame(width: 44, height: 44).contentShape(Rectangle())
                #endif
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                #if os(macOS)
                // AppKit's borderless menu ignores the SwiftUI label tint in a dark sidebar.
                .brightness(colorScheme == .dark ? 0.8 : 0)
                #endif
                .accessibilityLabel("Actions for " + store.chatTitle(row))
                .accessibilityIdentifier("personal-actions-" + row.key)
        }
        .tag(row.key)
        .padding(.horizontal, 6)
        .background(isSelected(row) ? CastBrand.selectionFill : Color.clear, in: RoundedRectangle(cornerRadius: 7))
        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
        .accessibilityAddTraits(isSelected(row) ? .isSelected : [])
        .contextMenu { actions(row) }
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Archive", systemImage: "archivebox") { store.cleanupPersonalChat(row.key, archive: true) }.tint(.orange)
        }
        #endif
    }
    private func isSelected(_ row: SessionRow) -> Bool {
        store.isSideChatPresented ? store.sideChat?.sessionKey == row.key : store.selectedSessionKey == row.key
    }
    @ViewBuilder private func actions(_ row: SessionRow) -> some View {
        Button(store.isSessionPinned(row.key) ? "Unpin" : "Pin", systemImage: "pin") { store.toggleSessionPinned(row.key) }
        if store.isSessionPinned(row.key) {
            // Moves act on the full pinned order; a filtered list would hide the neighbour.
            Button("Move up", systemImage: "arrow.up") { store.movePinnedChat(row.key, by: -1) }
                .disabled(workFilter != .all)
            Button("Move down", systemImage: "arrow.down") { store.movePinnedChat(row.key, by: 1) }
                .disabled(workFilter != .all)
        }
        // Same icon choices as a rail pin (Files, Photos, automatic), from one shared helper.
        let iconKey = ChatArtwork.key(workspace: store.profile.id, session: row.key)
        Menu(row.hasIconProject ? "Project icon" : "Chat icon", systemImage: "photo.on.rectangle") {
            ChatIconMenuItems(store: store, scope: row.iconScope, iconKey: iconKey) { source in
                iconPhotoKey = iconKey
                iconProject = row.iconScope
                iconWorkspace = store.profile.id
                iconSource = source
            }
        }
        Button("Rename", systemImage: "pencil") { renameText = store.chatTitle(row); renaming = row }
        Button(store.isSessionMuted(row.key) ? "Unmute" : "Mute", systemImage: "bell.slash") { store.setSessionMuted(!store.isSessionMuted(row.key), sessionKey: row.key) }
        Divider()
        Button("Archive", systemImage: "archivebox") { store.cleanupPersonalChat(row.key, archive: true) }
        Button("Hide", systemImage: "eye.slash") { store.cleanupPersonalChat(row.key, archive: false) }
    }
}

#if os(macOS)
/// Native list rows have separate hosting views. Keep their unshifted hit targets
/// without publishing scroll geometry or pointer movement to the entire sidebar.
private final class MacPinHitTargets {
    var frames: [String: CGRect] = [:]
}

private struct MacPinnedRowDrag: ViewModifier {
    let key: String
    let targets: MacPinHitTargets
    let move: (String) -> Void
    @GestureState private var offset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .offset(y: offset)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                targets.frames[key] = frame
            }
            .onDisappear { targets.frames.removeValue(forKey: key) }
            .simultaneousGesture(DragGesture(minimumDistance: 5, coordinateSpace: .global)
                .updating($offset) { drag, state, _ in state = drag.translation.height }
                .onEnded { drag in
                    if let target = targets.frames.first(where: { $0.value.insetBy(dx: 0, dy: -2).contains(drag.location) }),
                       target.key != key { move(target.key) }
                })
    }
}
#endif

struct ManagePersonalChatsView: View {
    let store: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var section = "Available"
    @State private var restoreError: String?
    @State private var restoring: String?
    private var rows: [SessionRow] {
        store.manageableChats.filter { row in
            let matches = query.isEmpty || store.chatTitle(row).localizedCaseInsensitiveContains(query)
            switch section {
            case "Archived": return matches && (store.isChatArchived(row.key) || row.archived == true)
            case "Hidden": return matches && store.isSessionHidden(row.key)
            default: return matches && !store.isChatArchived(row.key) && !store.isSessionHidden(row.key) && row.archived != true
            }
        }
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("Show", selection: $section) {
                    Text("Available").tag("Available"); Text("Archived").tag("Archived"); Text("Hidden").tag("Hidden")
                }.pickerStyle(.segmented).padding(.horizontal)
                TextField("Find an existing chat", text: $query).textFieldStyle(.roundedBorder).padding(.horizontal)
                List(rows) { row in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(store.chatTitle(row)).lineLimit(2)
                            if !store.isPersonalChat(row) { Text("Not in your sidebar").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if section != "Available" || !store.isPersonalChat(row) {
                            Button(section == "Available" ? "Keep" : "Restore") {
                                restoring = row.key; restoreError = nil
                                Task {
                                    do { try await store.restorePersonalChat(row) }
                                    catch { restoreError = error.localizedDescription }
                                    restoring = nil
                                }
                            }.disabled(restoring != nil)
                                .accessibilityIdentifier("keep-chat-" + row.key)
                        } else { Image(systemName: "checkmark").foregroundStyle(.secondary) }
                    }.padding(.vertical, 4)
                }
                if let restoreError { Text(restoreError).font(.callout).foregroundStyle(.red).padding(.horizontal) }
                if let notice = store.chatSidebarSyncNotice { VStack(alignment: .leading) { Text(notice); Button("Refresh") { Task { await store.syncChatSidebar() } } }.font(.caption).padding(.horizontal) }
                Picker("Automatically archive inactive side chats", selection: Binding(get: { store.sideChatAutoArchiveDays }, set: { store.setSideChatAutoArchiveDays($0) })) {
                    Text("Never").tag(0); Text("After 30 days").tag(30); Text("After 60 days").tag(60); Text("After 90 days").tag(90)
                }.font(.caption).padding(.horizontal)
                Text("Hiding or archiving keeps the conversation and its history. Background work is available in Activity.")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
            }
            .padding(.vertical, 12).navigationTitle("Manage Chats")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { await store.syncChatSidebar() }
        }
        #if os(macOS)
        .frame(width: 560, height: 520)
        #endif
    }
}

struct NewPersonalChatView: View {
    let store: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var message = ""
    @State private var sending = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                TextField("Chat name", text: $name).textFieldStyle(.roundedBorder).accessibilityIdentifier("new-chat-name")
                HStack {
                    ForEach(["Cast", "Cackles", "RunPR", "General"], id: \.self) { title in
                        Button(title) { name = title }.buttonStyle(.borderless)
                    }
                }.font(.callout)
                Text("First message").font(.headline)
                TextEditor(text: $message).frame(minHeight: 140).accessibilityIdentifier("new-chat-message")
                if let error { Text(error).foregroundStyle(.red).font(.callout) }
                if !store.canCreatePersonalChat { Text(store.chatSidebarSyncNotice ?? "Connect to your gateway to send and create this chat.").font(.caption).foregroundStyle(.secondary) }
                Text("A chat is created only when you send. Cancelling creates nothing.").font(.caption).foregroundStyle(.secondary)
            }.padding(20).navigationTitle("New Chat")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(sending) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(sending ? "Creating…" : "Send") {
                        sending = true; error = nil
                        Task {
                            do { _ = try await store.createNamedChat(title: name, firstMessage: message); dismiss() }
                            catch { self.error = error.localizedDescription }
                            sending = false
                        }
                    }.disabled(sending || !store.canCreatePersonalChat || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 100 || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(sending)
        #if os(macOS)
        .frame(width: 540, height: 420)
        #endif
    }
}

struct SessionRowView: View {
    let session: SessionRow
    let category: SessionCategory
    let mainSessionKey: String?
    let subtitle: String?
    let unreadCount: Int
    let failureAcknowledged: Bool
    let acknowledgeFailure: () -> Void
    // Defaulted so surfaces that reuse the row (Activity, search) can skip the mute
    // affordance until stage 3 decides their placement.
    var isMuted: Bool = false
    var toggleMute: (() -> Void)? = nil
    var isPinned: Bool = false
    var isHidden: Bool = false
    var togglePin: (() -> Void)? = nil
    var toggleHidden: (() -> Void)? = nil
    /// Non-nil when a progress card exists for this session with at least one step.
    var progressSteps: (completed: Int, total: Int)? = nil

    private var title: String {
        SidebarGrouper.displayTitle(for: self.session, mainSessionKey: self.mainSessionKey)
    }

    private var preview: String? {
        SidebarGrouper.cleanPreview(self.session.lastMessagePreview)
    }

    private var accent: SessionAccent {
        SidebarGrouper.accent(for: self.session, mainSessionKey: self.mainSessionKey)
    }

    private var operationalStatus: SessionOperationalStatus {
        SidebarGrouper.operationalStatus(
            for: self.session,
            mainSessionKey: self.mainSessionKey,
            now: Date(),
            acknowledgedFailures: self.failureAcknowledged
                ? Set([SessionAttentionIdentifier(
                    sessionKey: self.session.key,
                    updatedAt: self.session.updatedAt)].compactMap { $0 })
                : [])
    }

    private var icon: String {
        switch self.accent {
        case .spark: return "sparkle"
        case .channel: return self.channelIcon
        case .task: return "point.3.connected.trianglepath.dotted"
        case .cron: return "clock.arrow.circlepath"
        case .dreaming: return "moon.zzz.fill"
        case .terminal: return "terminal.fill"
        }
    }

    private var channelIcon: String {
        switch self.session.channel {
        case "imessage": return "message.fill"
        case "telegram", "signal", "whatsapp": return "paperplane.fill"
        case "discord": return "gamecontroller.fill"
        default: return "bubble.left.fill"
        }
    }

    /// One tint per session kind (spec 4): subtle tinted symbol on a soft circle,
    /// consistent across macOS and iOS.
    private var iconColor: Color {
        switch self.accent {
        case .spark: return .orange
        case .channel: return .blue
        case .task: return .purple
        case .cron: return .teal
        case .dreaming: return .indigo
        case .terminal: return .gray
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: self.icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(self.iconColor)
                .frame(width: 26, height: 26)
                .background(Circle().fill(self.iconColor.opacity(0.14)))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(self.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if self.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Pinned chat")
                    }
                    if self.isHidden {
                        Image(systemName: "eye.slash")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Hidden chat")
                    }
                    if let subtitle = self.subtitle {
                        Text(subtitle)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(.quaternary.opacity(0.6)))
                    }
                    if self.session.hasActiveRun == true {
                        Circle()
                            .fill(.green)
                            .frame(width: 6, height: 6)
                    }
                    if self.category == .task || self.category == .automation {
                        Text(self.operationalStatus.label)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(self.statusColor)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if self.unreadCount > 0 {
                        Text("\(self.unreadCount)")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.blue))
                            .accessibilityLabel("Unread conversation")
                    }
                    if let steps = self.progressSteps, steps.total > 0 {
                        ProgressCardPill(completed: steps.completed, total: steps.total)
                    }
                    if let date = self.session.updatedDate {
                        Text(date, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                if let preview = self.preview {
                    Text(preview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(self.category == .automation ? 1 : 2)
                }
            }
        }
        .padding(.vertical, 3)
        .contextMenu {
            if let togglePin = self.togglePin {
                Button(self.isPinned ? "Unpin Chat" : "Pin Chat",
                       systemImage: self.isPinned ? "pin.slash" : "pin", action: togglePin)
            }
            if let toggleHidden = self.toggleHidden {
                Button(self.isHidden ? "Show in Sidebar" : "Hide from Sidebar",
                       systemImage: self.isHidden ? "eye" : "eye.slash", action: toggleHidden)
            }
            if self.operationalStatus == .needsAttention,
               SidebarGrouper.hasFailureSignal(self.session)
            {
                Button("Dismiss Failure", systemImage: "checkmark.circle", action: self.acknowledgeFailure)
            }
            if let toggleMute = self.toggleMute {
                Button(
                    self.isMuted ? "Unmute Notifications" : "Mute Notifications",
                    systemImage: self.isMuted ? "bell" : "bell.slash",
                    action: toggleMute)
            }
            // Minimal context-fill surfacing (stage 3 owns the real treatment): a session
            // nearing its window is about to compact, which explains sudden memory loss.
            if let fill = self.session.contextFillFraction {
                Text("Context \(Int((fill * 100).rounded()))% full")
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if let toggleHidden = self.toggleHidden {
                Button(self.isHidden ? "Show" : "Hide",
                       systemImage: self.isHidden ? "eye" : "eye.slash", action: toggleHidden)
                    .tint(.gray)
            }
            if self.operationalStatus == .needsAttention,
               SidebarGrouper.hasFailureSignal(self.session)
            {
                Button("Dismiss", action: self.acknowledgeFailure)
                    .tint(.orange)
            }
        }
    }

    private var statusColor: Color {
        switch self.operationalStatus {
        case .needsAttention: return .orange
        case .running: return .green
        case .failed: return .red
        case .done, .healthy, .idle: return .secondary
        }
    }
}

#if os(iOS)
private extension View {
    func sidebarChromeRow() -> some View {
        self.listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}
#endif

#if os(macOS)
/// Tracks the pointer for one row only, so hovering redraws that row and nothing else.
private struct RowHoverReveal<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var hovering = false

    var body: some View {
        self.content(self.hovering)
            .onHover { inside in if self.hovering != inside { self.hovering = inside } }
    }
}
#endif
