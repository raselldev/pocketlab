import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            tab(DashboardView(), "Server", "server.rack")
            tab(ProjectsView(), "Projects", "shippingbox")
            tab(LogsView(), "Logs", "list.bullet.rectangle")
            tab(SettingsView(), "Settings", "gearshape")
        }
        .tint(Theme.ok)
    }

    private func tab(_ view: some View, _ title: String, _ symbol: String) -> some View {
        view
            .toolbarBackground(Theme.surface, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
            .tabItem { Label(title, systemImage: symbol) }
    }
}

#Preview {
    ContentView()
        .environmentObject(AppState())
}
