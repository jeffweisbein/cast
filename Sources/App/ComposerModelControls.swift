import SwiftUI

/// Whether the composer shows its model/reasoning control inline. Everyday writing stays
/// quiet by default; advanced controls are an explicit, separate opt-in (independent of
/// "Show agent's work"). People who already used Cast keep the control they had.
enum ComposerPreferences {
    static let showsModelControlsKey = "composer.showsModelControls"
    /// Written by earlier releases once someone has set up or onboarded, so their presence
    /// means this install predates the quiet composer.
    static let priorUseKeys = ["cast.workspaceProfiles.v2", "cast.selectedWorkspace", CastOnboarding.completionKey]

    /// Resolves the stored choice once, before anything else on this launch writes the
    /// prior-use keys. An explicit choice always wins and is never rewritten.
    @discardableResult
    static func migrate(defaults: UserDefaults) -> Bool {
        let existingUser = self.priorUseKeys.contains { defaults.object(forKey: $0) != nil }
        if defaults.object(forKey: "showAgentWork") == nil {
            defaults.set(existingUser, forKey: "showAgentWork")
        }
        if let stored = defaults.object(forKey: self.showsModelControlsKey) as? Bool { return stored }
        defaults.set(existingUser, forKey: self.showsModelControlsKey)
        return existingUser
    }

    /// Inline control visibility. A pending model change always stays visible, so a send
    /// never silently uses settings the writer can't see.
    static func showsInlineControl(optedIn: Bool, hasPendingChange: Bool) -> Bool {
        optedIn || hasPendingChange
    }
}

/// How tall the iOS message field may grow before it scrolls internally.
enum ComposerLayout {
    /// Short heights (landscape phone, keyboard docked) keep the transcript visible; a wide
    /// regular-width canvas (iPad, Duo, large landscape) has room for real drafting; at
    /// accessibility text sizes each line is already tall, so fewer lines fill the same space.
    static func maximumLines(verticalCompact: Bool, regularWidth: Bool, accessibilitySize: Bool) -> Int {
        if verticalCompact { return 2 }
        if accessibilitySize { return regularWidth ? 5 : 3 }
        return regularWidth ? 10 : 5
    }
}

/// The conversation's reported model, and the way into its model and reasoning settings.
/// Session metadata updates independently of the field editor and streamed transcript, so
/// this is its own view with its own observation scope.
struct ComposerModelIndicator: View {
    enum Style {
        /// A quiet line under the composer (macOS).
        case caption
        /// A compact control inside the composer's bottom row (iOS).
        case chip
        /// Model name beside the settings icon in the bottom row.
        case toolbar
    }

    let store: ChatStore
    var style: Style = .caption
    /// Lets the composer hand keyboard focus back after the sheet closes.
    var onPresentationChange: (Bool) -> Void = { _ in }
    /// The conversation the sheet was opened for. Captured on tap and never re-read, so a
    /// selection change behind the sheet cannot redirect a model request.
    @State private var settingsSession: String?

    private var isConnected: Bool {
        if case .connected = self.store.connectionState { return true }
        return false
    }

    var body: some View {
        let key = self.store.selectedSessionKey
        let session = self.store.sessions.first { SessionKeyMatcher.matches($0.key, key) }
        let status = ComposerModelStatus(model: session?.model, isConnected: self.isConnected)
        let pending = key.map { self.store.pendingModelChanges[$0] != nil } ?? false
        Button {
            self.settingsSession = key
        } label: {
            switch self.style {
            case .caption: self.captionLabel(status, pending: pending)
            case .chip: self.chipLabel(status, pending: pending)
            case .toolbar:
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 18))
                        .overlay(alignment: .topTrailing) {
                            if pending { Image(systemName: "clock.fill").font(.system(size: 9)).foregroundStyle(.orange) }
                        }
                    Text(status.chipLabel)
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .opacity(self.isConnected ? 1 : 0.6)
            }
        }
        .buttonStyle(.plain)
        .disabled(key == nil)
        .accessibilityLabel(pending ? "\(status.label), change requested for the next turn" : status.label)
        .accessibilityHint("Opens model and reasoning settings")
        .accessibilityIdentifier("composer-model-settings")
        .help("Model settings. " + status.help)
        .sheet(isPresented: Binding(
            get: { self.settingsSession != nil },
            set: { if !$0 { self.settingsSession = nil } }))
        {
            if let key = self.settingsSession { SessionModelSettingsView(store: self.store, sessionKey: key) }
        }
        .onChange(of: self.settingsSession != nil) { _, presented in
            self.onPresentationChange(presented)
        }
    }

    private func captionLabel(_ status: ComposerModelStatus, pending: Bool) -> some View {
        HStack(spacing: 5) {
            Text(status.label)
            if pending {
                Text("· next turn").foregroundStyle(.orange)
            }
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chipLabel(_ status: ComposerModelStatus, pending: Bool) -> some View {
        HStack(spacing: 5) {
            if pending {
                Circle().fill(.orange).frame(width: 6, height: 6)
            }
            Text(status.chipLabel)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
        .opacity(self.isConnected ? 1 : 0.6)
        .padding(.horizontal, 8)
        .frame(minHeight: ComposerSendGate.minimumHitTarget)
        .contentShape(Rectangle())
    }
}


/// The quiet composer hides advanced settings, not the current model.
struct ComposerModelName: View {
    let store: ChatStore

    var body: some View {
        let row = store.sessions.first { SessionKeyMatcher.matches($0.key, store.selectedSessionKey) }
        if let name = SessionModelSheetState.shortName(row?.model) {
            Text(name)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
