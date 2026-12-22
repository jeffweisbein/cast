import SwiftUI

struct OperationsNotificationCenterView: View {
    let store: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var authorizationMessage: String?
    @State private var testing = false
    @State private var receipt: String?

    private var records: [NotificationDeliveryRecord] {
        let query = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return self.store.notificationRecords }
        return self.store.notificationRecords.filter { record in
            record.dedupeID.localizedCaseInsensitiveContains(query)
                || record.linkage.sessionKey.localizedCaseInsensitiveContains(query)
                || record.state.label.localizedCaseInsensitiveContains(query)
                || self.title(for: record).localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Reminders and task alerts") {
                    #if os(iOS)
                    if self.store.supportedPushRelay || self.store.remotePushEnabled {
                        Text("Cast sends generic alerts through its relay and Apple. Your chat text stays out of notifications.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Toggle("Notify me about reminders and finished tasks", isOn: Binding(
                            get: { self.store.remotePushEnabled },
                            set: { enabled in Task { await self.store.setRemotePushEnabled(enabled) } }))
                        if self.store.remotePushManagedElsewhere {
                            Button("Use this workspace for notifications") {
                                Task { await self.store.setRemotePushEnabled(true) }
                            }
                        }
                        if store.remotePushReady && store.gatewayMethods.contains("push.native.test") {
                            Button(testing ? "Sending…" : "Send Test Notification") {
                                testing = true
                                receipt = nil
                                Task {
                                    receipt = await store.sendPushTest()
                                    testing = false
                                }
                            }.disabled(testing)
                            if let receipt { Text(receipt).font(.footnote) }
                        }
                        Text(self.store.remotePushStatus)
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Connect to a workspace with Cast Push enabled. If you manage the gateway, install the Cast Push plugin. You can still check updates here.")
                    }
                    #else
                    Text("Get an alert when a reminder arrives or a task finishes while you are away from its chat. Keep Cast running and connected. Reminder alerts require a compatible workspace. Muted chats do not send alerts.")
                    #endif
                }
                if let authorizationMessage {
                    Section {
                        Label(authorizationMessage, systemImage: "bell")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if self.records.isEmpty {
                    ContentUnavailableView(
                        self.query.isEmpty ? "No notifications yet" : "No matching notifications",
                        systemImage: "bell.slash",
                        description: Text("Reminders, task completions and delivery outcomes appear here."))
                } else {
                    ForEach(self.records) { record in
                        Button {
                            self.store.selectedSessionKey = record.linkage.sessionKey
                            self.dismiss()
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: record.state.symbol)
                                    .foregroundStyle(record.state == .failed ? .red : .blue)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(self.title(for: record))
                                            .font(.subheadline.weight(.semibold))
                                        Spacer()
                                        Text(record.state.label)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(record.linkage.sessionKey)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                    if let timestamp = record.transitions.last?.timestamp {
                                        Text(timestamp, style: .relative)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .searchable(text: self.$query, prompt: "Search notification history")
            .navigationTitle("Notification Center")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { self.dismiss() }
                }
                #if os(macOS)
                ToolbarItem(placement: .automatic) {
                    Button("Enable Notifications") {
                        Task {
                            let granted = await self.store.requestNotificationAuthorization()
                            self.authorizationMessage = granted
                                ? "System notification permission is granted. Delivery still requires an active connection."
                                : "Notification permission was not granted. In-app history remains available."
                        }
                    }
                }
                #endif
            }
        }
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 480)
        #endif
    }

    private func title(for record: NotificationDeliveryRecord) -> String {
        guard let row = self.store.sessions.first(where: {
            SessionKeyMatcher.matches($0.key, record.linkage.sessionKey)
        }) else { return "Agent reply" }
        return SidebarGrouper.displayTitle(for: row, mainSessionKey: self.store.mainSessionKey)
    }
}

private extension NotificationDeliveryState {
    var label: String {
        switch self {
        case .observed: return "Observed"
        case .eligible: return "Eligible"
        case .delivered: return "Delivered"
        case .suppressed: return "In app"
        case .failed: return "Delivery failed"
        case .read: return "Read"
        }
    }

    var symbol: String {
        switch self {
        case .observed: return "eye"
        case .eligible: return "bell"
        case .delivered: return "bell.badge.fill"
        case .suppressed: return "bell.slash"
        case .failed: return "exclamationmark.triangle.fill"
        case .read: return "checkmark.circle"
        }
    }
}
