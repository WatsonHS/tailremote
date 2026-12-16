import SwiftUI

struct ActiveRemoteTarget: Identifiable {
    let id = UUID()
    let name: String
    let url: String
    let displays: [DisplayInfo]
}

struct RootView: View {
    @StateObject private var client = TailBridgeClient.shared
    @State private var activeTarget: ActiveRemoteTarget?
    @State private var autoStarted = false

    private var shouldShowHostList: Bool {
        if client.nodeStatus.isRunning {
            return true
        }
        // Returning users go straight to HostListView while tsnet silently reconnects in the background.
        // Only drop back to TailnetSetupView if auth is required or startup actually errored.
        return client.hasSignedInBefore && !client.nodeStatus.needsLogin && client.nodeStatus.state != "error"
    }

    var body: some View {
        Group {
            if shouldShowHostList {
                HostListView(client: client) { name, url, displays in
                    activeTarget = ActiveRemoteTarget(name: name, url: url, displays: displays)
                }
            } else {
                TailnetSetupView(client: client)
            }
        }
        .task {
            guard !autoStarted else { return }
            autoStarted = true
            await client.startNode()
        }
        .sheet(item: Binding(
            get: { client.authURLToPresent.map { IdentifiableURL(url: $0) } },
            set: { if $0 == nil { client.authURLToPresent = nil } }
        )) { item in
            SafariSheet(url: item.url)
                .ignoresSafeArea()
        }
        .fullScreenCover(item: $activeTarget) { target in
            RemoteDesktopView(
                client: client,
                hostName: target.name,
                hostURL: target.url,
                initialDisplays: target.displays,
                onDismiss: { activeTarget = nil }
            )
        }
    }
}

private struct IdentifiableURL: Identifiable {
    let id: String
    let url: URL

    init(url: URL) {
        self.id = url.absoluteString
        self.url = url
    }
}
