import SwiftUI
import UniformTypeIdentifiers

struct IDeployView: View {
    @State private var showPicker = false
    @State private var phase: String?
    @State private var report: IDeployReport?
    @State private var errorMessage: String?
    @State private var shareItems: [Any]?

    var body: some View {
        NavigationView {
            List {
                Section {
                    Button {
                        showPicker = true
                    } label: {
                        Label("Choose an .apk file", systemImage: "arrow.down.doc")
                    }
                    if let phase = phase {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(phase).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("IDeploy converts APK metadata, icons and resources into an iOS porting package. App logic must be reimplemented in Xcode or run through Husk.")
                }

                if let report = report {
                    Section("Report") {
                        row("APK", report.apkFileName)
                        row("Package", report.info.packageName)
                        row("Label", report.info.label)
                        row("Version", report.info.versionName ?? "?")
                        row("Permissions", String(report.info.permissions.count))
                        row("Main activity", report.info.mainActivity ?? "n/a")
                        row("Files extracted", String(report.filesExtracted))
                    }

                    if !report.info.permissions.isEmpty {
                        Section("Android permissions") {
                            ForEach(report.info.permissions, id: \.self) { permission in
                                Text(permission).font(.caption)
                            }
                        }
                    }

                    Section("Warnings") {
                        ForEach(report.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section {
                        Button {
                            shareItems = [report.exportedZipURL]
                        } label: {
                            Label("Share porting package (.zip)", systemImage: "square.and.arrow.up")
                        }
                    } footer: {
                        Text("The share sheet can hand the package to Files, Xcode via AirDrop, or Husk (share the original .apk the same way).")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("IDeploy")
            .fileImporter(
                isPresented: $showPicker,
                allowedContentTypes: [UTType(filenameExtension: "apk") ?? .data, .zip],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    convert(url)
                }
            }
            .sheet(isPresented: .init(
                get: { shareItems != nil },
                set: { if !$0 { shareItems = nil } }
            )) {
                if let items = shareItems {
                    ActivityView(items: items)
                }
            }
            .alert("Conversion failed", isPresented: .init(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .navigationViewStyle(.stack)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func convert(_ url: URL) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let destination = documents.appendingPathComponent("IDeploy", isDirectory: true)
        phase = "Analyzing"
        let scoped = url.startAccessingSecurityScopedResource()
        Task.detached(priority: .userInitiated) {
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let result = try KDIDeploy.run(
                    apkAt: url,
                    destinationRoot: destination,
                    progress: { stage in
                        DispatchQueue.main.async { phase = stage }
                    }
                )
                DispatchQueue.main.async {
                    report = result
                    phase = nil
                }
            } catch {
                DispatchQueue.main.async {
                    errorMessage = error.localizedDescription
                    phase = nil
                }
            }
        }
    }
}

// UIActivityViewController wrapper for sharing files (including "Open in Husk"
// through the iOS share sheet).
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
