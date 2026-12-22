import Foundation
#if os(iOS)
import UIKit
#endif

/// Shared by the signed entitlement and Info.plist; never infer environment from Debug/Release.
public enum NativePushEnvironment {
    public static var usesAPNs: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }
    public static func resolve(_ value: String?) -> String? {
        switch value {
        case "development": return "sandbox"
        case "production": return "production"
        default: return nil
        }
    }
}

@MainActor
public final class NativePushRegistration {
    public static let shared = NativePushRegistration()
    public static let changed = Notification.Name("CastNativePushRegistrationChanged")
    public private(set) var token: String?
    public private(set) var failureMessage: String?
    public var environment: String? {
        NativePushEnvironment.resolve(Bundle.main.object(forInfoDictionaryKey: "CastAPNSEnvironment") as? String)
    }

    public func registerIfAuthorized() async {
        #if os(iOS)
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        await NativePushRelay.shared.retryPendingRevocations()
        guard self.environment != nil else {
            self.failureMessage = "This build does not support remote notifications."
            return
        }
        guard await NativeNotificationDelivery.shared.isAuthorized() else { return }
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }

    public func received(token: Data) {
        self.token = token.map { String(format: "%02x", $0) }.joined()
        self.failureMessage = nil
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    public func failed() {
        self.token = nil
        self.failureMessage = "Apple notification registration failed. Check this build’s notification support and try again."
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
}

#if os(iOS)
@MainActor
final class CastNotificationAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        NativePushRegistration.shared.received(token: deviceToken)
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // Do not log tokens or provider errors containing identity details.
        NativePushRegistration.shared.failed()
    }
}
#endif

public struct NativePushStatus: Decodable, Sendable {
    public let registered: Bool
    public let enabled: Bool
    public let configured: Bool
    public let gatewayDeviceId: String
    public let workspaceId: String?
    public let supportedKinds: [String]?
    public let supportedTransports: [String]?
    public let relayOrigin: String?
    public let gatewayPublicKey: String?
    public let transport: String?
    public let expiresAtMs: Double?

    /// Older gateways can deliver task alerts without supporting scheduled reminders.
    public var supportsReminders: Bool {
        self.supportedKinds?.contains(NativeNotificationKind.reminderDue.rawValue) == true
    }

    public func readinessMessage(workspaceID: String) -> String {
        if self.isManagedElsewhere(workspaceID: workspaceID) {
            return "Notifications are managed by another workspace on this device."
        }
        guard self.registered, self.workspaceId == workspaceID, self.enabled, self.configured else {
            return "This workspace still needs notification delivery configured."
        }
        return self.supportsReminders
            ? "Registered for reminders and finished tasks. Send a test to check delivery."
            : "Registered for task alerts. Update this workspace to enable reminder alerts."
    }

    public func isManagedElsewhere(workspaceID: String) -> Bool {
        self.registered && self.workspaceId != nil && self.workspaceId != workspaceID
    }
}

public struct NativePushRegistrationResult: Decodable, Sendable {
    public let registered: Bool
    public let enabled: Bool
    public let gatewayDeviceId: String
}
