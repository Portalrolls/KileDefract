import SwiftUI

struct SettingsView: View {
    @AppStorage("kd.ai.token") private var token = ""
    @AppStorage("kd.ai.textModel") private var textModel = "openai"
    @AppStorage("kd.ai.imageModel") private var imageModel = "flux"

    @ObservedObject private var library = KDLibrary.shared
    @State private var connectionState: String?
    @State private var testingConnection = false
    @State private var confirmClear = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    SecureField("Pollinations API token", text: $token)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("Text model", text: $textModel)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("Image model", text: $imageModel)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button {
                        testConnection()
                    } label: {
                        HStack(spacing: 8) {
                            if testingConnection { ProgressView() }
                            Text("Test connection")
                        }
                    }
                    if let state = connectionState {
                        Text(state)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Pollinations AI")
                } footer: {
                    Text("A token from enter.pollinations.ai raises rate limits. Leave empty to use the free tier. The key is stored only on this device.")
                }

                Section {
                    row("Installed apps", String(library.apps.count))
                    row("Library size", ByteCountFormatter.string(fromByteCount: library.librarySize(), countStyle: .file))
                    Button("Remove all apps", role: .destructive) {
                        confirmClear = true
                    }
                } header: {
                    Text("Library")
                }

                Section {
                    row("Version", Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                    row("Build", Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1")
                    row("Minimum iOS", "15.0")
                } header: {
                    Text("About")
                } footer: {
                    Text("KileDefract is a container launcher, not an emulator. Guest apps run as their own processes and must be signed with the same certificate as this app. APK packages cannot be turned into runnable iOS binaries automatically; IDeploy converts their metadata and resources, and Husk runs supported Android apps through its translation layer.")
                }
            }
            .navigationTitle("Settings")
            .confirmationDialog("Remove all installed apps?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Remove all", role: .destructive) {
                    for app in library.apps {
                        library.delete(app)
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .navigationViewStyle(.stack)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }

    private func testConnection() {
        testingConnection = true
        connectionState = nil
        Task {
            do {
                let models = try await client.listTextModels()
                await MainActor.run {
                    testingConnection = false
                    connectionState = models.isEmpty
                        ? "Connected, but the model list could not be parsed."
                        : "Connected. \(models.count) text models available."
                }
            } catch {
                await MainActor.run {
                    testingConnection = false
                    connectionState = "Failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private var client: KDPollinationsClient {
        KDPollinationsClient(config: KDPollinationsConfig(
            token: token,
            textModel: textModel,
            imageModel: imageModel,
            imageWidth: 1024,
            imageHeight: 1024
        ))
    }
}
