import SwiftUI

struct CatalogView: View {
    @ObservedObject private var library = KDLibrary.shared
    @State private var query = ""
    @State private var results: [CatalogApp] = []
    @State private var isSearching = false
    @State private var errorMessage: String?
    @State private var selected: CatalogApp?
    @State private var urlText = ""
    @State private var showURLField = false
    @State private var installError: String?

    var body: some View {
        NavigationView {
            List {
                Section {
                    Button {
                        showURLField = true
                    } label: {
                        Label("Install from direct .ipa link", systemImage: "link")
                    }
                } footer: {
                    Text("The catalog is discovery only. Installing always requires a signed .ipa file.")
                }

                if isSearching {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Searching").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                } else if !results.isEmpty {
                    Section("Results") {
                        ForEach(results) { app in
                            Button {
                                selected = app
                            } label: {
                                HStack(spacing: 12) {
                                    CatalogIcon(url: app.iconURL)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(app.name).font(.body).foregroundStyle(.primary)
                                        Text(app.artist).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(app.price)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else if !query.isEmpty && !isSearching {
                    Section {
                        Text("No results for \"\(query)\".")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Catalog")
            .searchable(text: $query, prompt: "Search the App Store")
            .onSubmit(of: .search) { search() }
            .alert("Search failed", isPresented: .init(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .alert("Install from URL", isPresented: $showURLField) {
                TextField("https://example.com/app.ipa", text: $urlText)
                Button("Install") {
                    if !urlText.isEmpty {
                        let link = urlText
                        urlText = ""
                        Task {
                            do {
                                try await library.installFromURL(link)
                            } catch {
                                installError = error.localizedDescription
                                library.installPhase = nil
                            }
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Paste a direct http(s) link to an .ipa file.")
            }
            .alert("Install failed", isPresented: .init(
                get: { installError != nil },
                set: { if !$0 { installError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(installError ?? "")
            }
            .sheet(item: $selected) { app in
                CatalogDetailSheet(app: app)
            }
        }
        .navigationViewStyle(.stack)
    }

    private func search() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        isSearching = true
        Task {
            do {
                let found = try await KDITunesService.search(term: term)
                await MainActor.run {
                    results = found
                    isSearching = false
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    isSearching = false
                }
            }
        }
    }
}

struct CatalogIcon: View {
    let url: URL?
    var size: CGFloat = 44

    var body: some View {
        Group {
            if let url = url {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Image(systemName: "app")
                            .font(.system(size: size * 0.45, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(UIColor.tertiarySystemFill))
                    }
                }
            } else {
                Image(systemName: "app")
                    .font(.system(size: size * 0.45, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(UIColor.tertiarySystemFill))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2))
    }
}

struct CatalogDetailSheet: View {
    let app: CatalogApp

    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 14) {
                        CatalogIcon(url: app.iconURL, size: 64)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(app.name).font(.title3.weight(.semibold))
                            Text(app.artist).font(.subheadline).foregroundStyle(.secondary)
                            Text(app.price).font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    if let minimumOS = app.minimumOS {
                        Text("Requires iOS \(minimumOS)+")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    if !app.summary.isEmpty {
                        Text(app.summary)
                            .font(.callout)
                    }

                    if let storeURL = app.storeURL {
                        Button {
                            openURL(storeURL)
                        } label: {
                            Label("Open in App Store", systemImage: "arrow.up.forward.app")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }

                    Text("To run it inside KileDefract, import a signed .ipa of this app or open a direct link to one.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
            }
            .navigationTitle("App")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
