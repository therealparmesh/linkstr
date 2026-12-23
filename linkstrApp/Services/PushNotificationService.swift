import Combine
import Foundation
import UIKit
@preconcurrency import UserNotifications

extension Notification.Name {
  static let linkstrPushDeviceTokenDidChange = Notification.Name(
    "linkstr.pushDeviceTokenDidChange"
  )
}

@MainActor
final class PushNotificationService: NSObject, ObservableObject {
  static let shared = PushNotificationService()

  private var registrationEnabled = false
  private(set) var deviceTokenHex: String?
  private var tokenKey: String { "lastPushToken." + apnsEnvironment }
  private var tokenVendorKey: String { "lastPushTokenVendor." + apnsEnvironment }

  // Never register with a saved token. It is only for logout before APNs calls back on this device.
  func stopReceivingNotifications() -> String? {
    guard !ProcessInfo.isTestHost else { return nil }
    registrationEnabled = false
    let token =
      deviceTokenHex
      ?? Self.savedDeviceToken(
        defaults: .standard,
        tokenKey: tokenKey,
        vendorKey: tokenVendorKey,
        currentVendorID: UIDevice.current.identifierForVendor?.uuidString
      )
    UserDefaults.standard.removeObject(forKey: tokenKey)
    UserDefaults.standard.removeObject(forKey: tokenVendorKey)
    deviceTokenHex = nil
    pendingNavigation = nil
    UIApplication.shared.unregisterForRemoteNotifications()
    UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    return token
  }

  static func saveDeviceToken(
    _ tokenHex: String,
    defaults: UserDefaults,
    tokenKey: String,
    vendorKey: String,
    currentVendorID: String?
  ) {
    guard let currentVendorID, !currentVendorID.isEmpty else {
      defaults.removeObject(forKey: tokenKey)
      defaults.removeObject(forKey: vendorKey)
      return
    }
    defaults.set(tokenHex, forKey: tokenKey)
    defaults.set(currentVendorID, forKey: vendorKey)
  }

  static func savedDeviceToken(
    defaults: UserDefaults,
    tokenKey: String,
    vendorKey: String,
    currentVendorID: String?
  ) -> String? {
    guard let currentVendorID, !currentVendorID.isEmpty,
      defaults.string(forKey: vendorKey) == currentVendorID
    else { return nil }
    return defaults.string(forKey: tokenKey)
  }

  // Keep the latest tap until the app's root view is ready, including cold launch.
  @Published private(set) var pendingNavigation: SessionNavigationRequest?

  func enqueueNavigation(userInfo: [AnyHashable: Any]) {
    guard let request = SessionNavigationRequest(notification: userInfo) else { return }
    pendingNavigation = request
  }

  func clearPendingNavigation(id: UUID) {
    guard pendingNavigation?.id == id else { return }
    pendingNavigation = nil
  }

  func clearDeliveredNotifications(sessionID: String, postID: String) async {
    await clearDeliveredNotifications(sessionID: sessionID, postIDs: [postID], through: .now) { true }
  }

  func clearDeliveredNotifications(
    sessionID: String, postIDs: Set<String>, through date: Date, stillCurrent: () -> Bool
  ) async {
    let center = UNUserNotificationCenter.current()
    let notifications = await center.deliveredNotifications()
    guard !Task.isCancelled, stillCurrent() else { return }
    let identifiers = notifications.filter {
      $0.date <= date && Self.referencesPosts($0.request.content.userInfo, sessionID: sessionID, postIDs: postIDs)
    }.map { $0.request.identifier }
    center.removeDeliveredNotifications(withIdentifiers: identifiers)
  }

  static func referencesPosts(_ userInfo: [AnyHashable: Any], sessionID: String, postIDs: Set<String>) -> Bool {
    guard !sessionID.isEmpty,
      (userInfo["conversation_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == sessionID
    else { return false }
    let field: String
    switch userInfo["type"] as? String {
    case "new_post": field = "event_id"
    case "new_emoji_reaction": field = "post_id"
    default: return false
    }
    guard let postID = (userInfo[field] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !postID.isEmpty
    else { return false }
    return postIDs.contains(postID)
  }

  var apnsEnvironment: String {
    #if DEBUG
      "sandbox"
    #else
      "production"
    #endif
  }

  func configure() {
    UNUserNotificationCenter.current().delegate = self
  }

  func registerForNotifications(requestPermission: Bool) {
    guard !ProcessInfo.isTestHost else { return }
    registrationEnabled = true
    Task {
      let center = UNUserNotificationCenter.current()
      let settings = await center.notificationSettings()
      guard registrationEnabled else { return }
      switch settings.authorizationStatus {
      case .authorized, .provisional, .ephemeral:
        break
      case .notDetermined where requestPermission:
        let granted = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
        guard granted == true, registrationEnabled else { return }
      default:
        return
      }
      UIApplication.shared.registerForRemoteNotifications()
    }
  }

  func handleRegisteredDeviceToken(_ token: Data) {
    guard registrationEnabled else { return }
    let nextTokenHex = token.map { String(format: "%02x", $0) }.joined()
    guard deviceTokenHex != nextTokenHex else { return }
    deviceTokenHex = nextTokenHex
    if !ProcessInfo.isTestHost {
      Self.saveDeviceToken(
        nextTokenHex,
        defaults: .standard,
        tokenKey: tokenKey,
        vendorKey: tokenVendorKey,
        currentVendorID: UIDevice.current.identifierForVendor?.uuidString
      )
    }
    NotificationCenter.default.post(name: .linkstrPushDeviceTokenDidChange, object: nil)
  }

  func handleRegistrationFailure(_ error: Error) {
    NSLog("APNs registration failed: \(error.localizedDescription)")
  }
}

extension PushNotificationService: UNUserNotificationCenterDelegate {
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .list, .sound])
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let userInfo = response.notification.request.content.userInfo
    guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else {
      completionHandler()
      return
    }
    Task { @MainActor in
      PushNotificationService.shared.enqueueNavigation(userInfo: userInfo)
      completionHandler()
    }
  }
}

final class LinkstrAppDelegate: NSObject, UIApplicationDelegate {
  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    PushNotificationService.shared.configure()
    return true
  }

  func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    Task { @MainActor in
      PushNotificationService.shared.handleRegisteredDeviceToken(deviceToken)
    }
  }

  func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    Task { @MainActor in
      PushNotificationService.shared.handleRegistrationFailure(error)
    }
  }
}
