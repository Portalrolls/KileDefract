import SwiftUI

struct KDRootView: View {
    var body: some View {
        TabView {
            LibraryView()
                .tabItem { Label("Library", systemImage: "square.grid.2x2") }
            CatalogView()
                .tabItem { Label("Catalog", systemImage: "magnifyingglass") }
            IDeployView()
                .tabItem { Label("IDeploy", systemImage: "arrow.down.doc") }
            AssistantView()
                .tabItem { Label("Assistant", systemImage: "sparkles") }
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }
}
