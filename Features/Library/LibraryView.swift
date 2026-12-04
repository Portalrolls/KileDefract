import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @ObservedObject private var library = KDLibrary.shared
    @State private var searchText = ""
    @State private var showImporter = false
    @State private var showURLField = false
    @State private var urlText = ""
    @State private var selectedApp: InstalledApp?

    private var filteredApps: [InstalledApp] {
        if searchText.isEmpty { return library.apps }
        return library.apps.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.bundleIdentifier.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationView {
            Group {
                if library.apps.isEmpty && library.installPhase == nil {
                    emptyState
                } else {
                    appList
                }
            }
            .navigationTitle("Library")
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button {
                        showURLField = true
                    } label: {
                        Image(systemName: "link")
                    }
                    .accessibilityLabel("Install from URL")

                    Button {
                        showImporter = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Import .ipa file")
                }
            }
            .searchable(text: $searchText, prompt: "Search installed apps")
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .zip, .zip],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    runInstall { try await library.installIPA(at: url) }
                }
            }
            .alert("Install from URL", isPresented: $showURLField) {
                TextField("https://example.com/app.ipa", text: $urlText)
                Button("Install") {
                    if !urlText.isEmpty {
                        let link = urlText
                        urlText = ""
                        runInstall { try await library.installFromURL(link) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Paste a direct http(s) link to an .ipa file.")
            }
            .alert("Install failed", isPresented: .init(
                get: { library.lastError != nil },
                set: { if !$0 { library.lastError = nil } }
            ), presenting: library.lastError) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .sheet(item: $selectedApp) { app in
                AppDetailSheet(app: app)
            }
        }
        .navigationViewStyle(.stack)
        .onReceive(KDIncomingFile.shared.$url) { url in
            guard let url = url else { return }
            KDIncomingFile.shared.url = nil
            runInstall { try await library.installIPA(at: url) }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "shippingbox")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text("No apps installed")
                .font(.headline)
            Text("Import an .ipa file, open one from the Files app,\nor paste a direct download link.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
    }

    private var appList: some View {
        List {
            if let phase = library.installPhase {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(phase).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                ForEach(filteredApps) { app in
                    Button {
                        selectedApp = app
                    } label: {
                        HStack(spacing: 12) {
                            AppIconView(app: app)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(app.name)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text(app.version + (app.hasExecutable ? "" : "  -  resources only"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .onDelete { indexes in
                    for index in indexes {
                        library.delete(filteredApps[index])
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func runInstall(_ body: @escaping () async throws -> Void) {
        Task {
            do {
                try await body()
            } catch {
                library.lastError = error.localizedDescription
                library.installPhase = nil
            }
        }
    }
}

// MARK: - Detail sheet

struct AppDetailSheet: View {
    let app: InstalledApp

    @ObservedObject private var library = KDLibrary.shared
    @Environment(\.presentationMode) private var presentationMode
    @State private var showLaunchInfo = false
    @State private var launchError: String?

    var body: some View {
        NavigationView {
            List {
                Section {
                    HStack(spacing: 14) {
                        AppIconView(app: app, size: 64)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(app.name).font(.title3.weight(.semibold))
                            Text(app.bundleIdentifier).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        showLaunchInfo = true
                    } label: {
                        Label("Launch", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!app.hasExecutable)
                    .buttonStyle(.borderedProminent)
                    .listRowInsets(EdgeInsets())
                    .padding(.horizontal)
                }

                Section("Details") {
                    detailRow("Version", app.version)
                    detailRow("Size", ByteCountFormatter.string(fromByteCount: app.sizeBytes, countStyle: .file))
                    detailRow("Executable", app.executableName ?? "none")
                    detailRow("Architecture", app.architectureIsArm64 ? "arm64" : "not arm64 (will not launch)")
                    detailRow("Installed", app.installedAt.formatted(date: .abbreviated, time: .shortened))
                    detailRow("Container", app.containerRelativePath)
                }

                if !app.architectureIsArm64 && app.hasExecutable {
                    Section {
                        Label("This binary does not target arm64. iOS devices will refuse to execute it.", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("App")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { presentationMode.wrappedValue.dismiss() }
                }
            }
            .confirmationDialog(
                "Launch \(app.name)?",
                isPresented: $showLaunchInfo,
                titleVisibility: .visible
            ) {
                Button("Launch") {
                    do {
                        try library.launch(app)
                    } catch {
                        launchError = error.localizedDescription
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The guest app runs as its own process. It must be signed with the same certificate as KileDefract - side-load tools re-sign the whole bundle automatically.")
            }
            .alert("Launch failed", isPresented: .init(
                get: { launchError != nil },
                set: { if !$0 { launchError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(launchError ?? "")
            }
        }
        .navigationViewStyle(.stack)
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}
