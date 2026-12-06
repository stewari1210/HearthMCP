import SwiftUI

enum AppTab: Hashable {
    case chat
    case mcpServers
    case settings
}

@main
struct LocalMCPApp: App {
    @State private var viewModel = LocalMCPViewModel()
    @State private var selectedTab: AppTab = .chat

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedTab) {
                ChatView(viewModel: viewModel, selectedTab: $selectedTab)
                    .tabItem {
                        Label("Chat", systemImage: "bubble.left.and.bubble.right")
                    }
                    .tag(AppTab.chat)

                MCPServersView(viewModel: viewModel)
                    .tabItem {
                        Label("MCP Servers", systemImage: "server.rack")
                    }
                    .tag(AppTab.mcpServers)

                ModelSettingsView(viewModel: viewModel)
                    .tabItem {
                        Label("Settings", systemImage: "slider.horizontal.3")
                    }
                    .tag(AppTab.settings)
            }
            .task {
                await viewModel.connectEnabledServersOnLaunch()
            }
        }
    }
}
