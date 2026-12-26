import Foundation
import SwiftUI
import UIKit
import XCTest

@testable import linkstr

extension AppSessionTestCase {
  func makeIncomingMessage(
    eventID: String,
    transportEventID: String? = nil,
    senderPubkey: String,
    createdAt: Date,
    payload: LinkstrPayload,
    source: DirectMessageIngestSource = .live
  ) -> ReceivedDirectMessage {
    return ReceivedDirectMessage(
      eventID: eventID,
      transportEventID: transportEventID,
      senderPubkey: senderPubkey,
      payload: payload,
      createdAt: createdAt,
      source: source
    )
  }

  func makeIncomingProfileMetadata(
    eventID: String,
    authorPubkey: String,
    createdAt: Date,
    chosenName: String?,
    rawContent: String? = nil
  ) throws -> ReceivedProfileMetadata {
    let resolvedContent: String
    if let rawContent {
      resolvedContent = rawContent
    } else {
      resolvedContent = try NostrProfileMetadata.mergedContent(
        existingContent: nil,
        chosenName: chosenName
      )
    }

    return ReceivedProfileMetadata(
      eventID: eventID,
      authorPubkey: authorPubkey,
      chosenName: chosenName,
      rawContent: resolvedContent,
      createdAt: createdAt
    )
  }

  func showHostedView(_ content: some View) throws -> UIViewController {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKeyWindow = scene.windows.first { !$0.isHidden && $0.windowLevel == .normal }
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: content)
    window.rootViewController = host
    window.makeKeyAndVisible()
    window.layoutIfNeeded()
    addTeardownBlock { @MainActor [weak host] in
      // Let UIKit finish releasing SwiftData queries before the test drops its store.
      if host?.presentedViewController != nil {
        if host?.presentedViewController?.isBeingDismissed == false {
          host?.dismiss(animated: false)
        }
        await self.waitUntil { host?.presentedViewController == nil }
      }
      window.isHidden = true
      window.rootViewController = nil
      window.windowScene = nil
      previousKeyWindow?.makeKeyAndVisible()
      await self.waitUntil { host == nil }
    }
    return host
  }

  func navigationController(in controller: UIViewController?) -> UINavigationController? {
    guard let controller else { return nil }
    if let navigation = controller as? UINavigationController { return navigation }
    return controller.children.lazy.compactMap { self.navigationController(in: $0) }.first
  }

  func waitUntil(
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () -> Bool
  ) async {
    let deadline = Date().addingTimeInterval(5)
    while !condition(), Date() < deadline {
      try? await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertTrue(condition(), file: file, line: line)
  }
}

// Exercise the same status update and alert refresh used by relay callbacks.
extension AppSession {
  func simulateRuntimeRelayStatusForTesting(
    relayURL: String,
    status: RelayHealthStatus,
    message: String? = nil
  ) {
    updateRuntimeRelayStatus(relayURL: relayURL, status: status, message: message)
    try? refreshRelayConnectivityAlert()
  }
}
