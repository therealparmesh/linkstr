import SwiftUI

enum AppTab: String, Hashable {
  case sessions
  case contacts
  case you

  var title: String {
    switch self {
    case .sessions: return "sessions"
    case .contacts: return "contacts"
    case .you: return "you"
    }
  }

  var systemImage: String {
    switch self {
    case .sessions: return "bubble.left.and.bubble.right.fill"
    case .contacts: return "person.2.fill"
    case .you: return "person.crop.circle"
    }
  }
}

struct MainTabView: View {
  @EnvironmentObject private var session: AppSession
  let ownerPubkey: String
  let relaySettingsRequest: UUID?

  @State private var selectedTab: AppTab = .sessions
  @State private var isPresentingNewSession = false
  @State private var isPresentingAddContact = false
  @State private var isShowingArchivedSessions = false
  @State private var navigationPath: [AppRoute] = []
  @State private var navigationID = UUID()

  var body: some View {
    NavigationStack(path: $navigationPath) {
      tabs
    }
    .id(navigationID)
    .onChange(of: selectedTab) { oldValue, newValue in
      if oldValue == .sessions, newValue != .sessions {
        isShowingArchivedSessions = false
      }
    }
    .onAppear {
      consumePendingSessionNavigation()
    }
    .onReceive(session.pendingSessionNavigationDidChange.receive(on: RunLoop.main)) {
      consumePendingSessionNavigation()
    }
    .onChange(of: relaySettingsRequest) { _, request in
      guard let request else { return }
      navigate(to: [.settings(showRelays: true)], tab: .you, id: request)
    }
  }

  private var tabs: some View {
    TabView(selection: $selectedTab) {
      tabContent(.sessions)
        .tag(AppTab.sessions)
        .tabItem {
          Label(AppTab.sessions.title, systemImage: AppTab.sessions.systemImage)
        }

      tabContent(.contacts)
        .tag(AppTab.contacts)
        .tabItem {
          Label(AppTab.contacts.title, systemImage: AppTab.contacts.systemImage)
        }

      tabContent(.you)
        .tag(AppTab.you)
        .tabItem {
          Label(AppTab.you.title, systemImage: AppTab.you.systemImage)
        }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .toolbarVisibility(.hidden, for: .navigationBar)
    .navigationDestination(for: AppRoute.self) { route in
      switch route {
      case .session(let sessionID, let postID):
        SessionPostsView(
          ownerPubkey: ownerPubkey, sessionID: sessionID, scrollToPostID: postID
        )
      case .addedYou:
        AddedYouView(ownerPubkey: ownerPubkey, discovery: session.contactDiscovery)
          .background(LinkstrBackgroundView())
          .toolbarVisibility(.hidden, for: .navigationBar)
      case .settings(let showRelays):
        SettingsView(showRelays: showRelays)
          .toolbarVisibility(.hidden, for: .navigationBar, .tabBar)
      }
    }
    .linkstrBarChrome()
    .sheet(isPresented: $isPresentingNewSession) {
      NewSessionSheet(ownerPubkey: ownerPubkey)
    }
    .sheet(isPresented: $isPresentingAddContact) {
      AddContactSheet()
    }
  }

  @ViewBuilder
  private func tabContent(_ tab: AppTab) -> some View {
    switch tab {
    case .sessions:
      ConversationsView(
        ownerPubkey: ownerPubkey,
        isShowingArchivedSessions: $isShowingArchivedSessions,
        createSession: { isPresentingNewSession = true },
        openSession: openSession
      )
    case .contacts:
      ContactsView(
        ownerPubkey: ownerPubkey,
        openAddedYou: { navigationPath = [.addedYou] },
        nostrService: session.nostrService,
        addContact: { isPresentingAddContact = true }
      )
    case .you:
      YouView { navigationPath = [.settings()] }
    }
  }

  private func openSession(_ sessionID: String) {
    selectedTab = .sessions
    navigationPath = [.session(sessionID)]
  }

  private func consumePendingSessionNavigation() {
    guard let request = session.pendingSessionNavigationRequest else { return }
    navigate(to: request.path, tab: .sessions, id: request.id)
    if session.pendingSessionNavigationRequest?.id == request.id {
      session.clearPendingSessionNavigationRequest()
    }
  }

  private func navigate(to path: [AppRoute], tab: AppTab, id: UUID) {
    selectedTab = tab
    isPresentingNewSession = false
    isPresentingAddContact = false
    isShowingArchivedSessions = false
    navigationPath = path
    // Replace the stack identity to dismiss any child sheet, even for the same destination.
    navigationID = id
  }
}
