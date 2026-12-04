import SwiftUI
import UIKit

struct AssistantView: View {
    @AppStorage("kd.ai.token") private var token = ""
    @AppStorage("kd.ai.textModel") private var textModel = "openai"
    @AppStorage("kd.ai.imageModel") private var imageModel = "flux"

    @State private var mode = 0
    @State private var messages: [KDChatMessage] = []
    @State private var draft = ""
    @State private var chatBusy = false
    @State private var imagePrompt = ""
    @State private var imageBusy = false
    @State private var images: [UIImage] = []
    @State private var errorMessage: String?

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("Mode", selection: $mode) {
                    Text("Chat").tag(0)
                    Text("Images").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.top, 8)

                if mode == 0 {
                    chatSection
                } else {
                    imageSection
                }
            }
            .navigationTitle("Assistant")
            .alert("Request failed", isPresented: .init(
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

    private var client: KDPollinationsClient {
        KDPollinationsClient(config: KDPollinationsConfig(
            token: token,
            textModel: textModel,
            imageModel: imageModel,
            imageWidth: 1024,
            imageHeight: 1024
        ))
    }

    // MARK: - Chat

    private var chatSection: some View {
        VStack(spacing: 0) {
            if messages.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("Ask anything. Answers come from Pollinations.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(messages) { message in
                                ChatBubble(message: message)
                                    .id(message.id)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: messages.count) { _ in
                        if let last = messages.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("Message", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(sendMessage)
                Button {
                    sendMessage()
                } label: {
                    if chatBusy {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title2)
                    }
                }
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || chatBusy)
            }
            .padding(12)
        }
    }

    private func sendMessage() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !chatBusy else { return }
        draft = ""
        messages.append(KDChatMessage(role: "user", content: text))
        chatBusy = true
        let history = messages.suffix(16).map { KDChatMessage(id: $0.id, role: $0.role, content: $0.content) }
        Task {
            do {
                let reply = try await client.complete(messages: history)
                await MainActor.run {
                    messages.append(KDChatMessage(role: "assistant", content: reply))
                    chatBusy = false
                }
            } catch {
                await MainActor.run {
                    chatBusy = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Images

    private var imageSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("Describe the image", text: $imagePrompt)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(generateImage)
                Button {
                    generateImage()
                } label: {
                    if imageBusy {
                        ProgressView()
                    } else {
                        Image(systemName: "wand.and.stars")
                            .font(.title2)
                    }
                }
                .disabled(imagePrompt.trimmingCharacters(in: .whitespaces).isEmpty || imageBusy)
            }
            .padding(12)

            if images.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("Generated images appear here. Long-press to save.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 8)], spacing: 8) {
                        ForEach(images.indices, id: \.self) { index in
                            GeneratedImageCell(image: images[index])
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func generateImage() {
        let prompt = imagePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !imageBusy else { return }
        imageBusy = true
        let seed = Int.random(in: 0...999_999)
        Task {
            do {
                let image = try await client.generateImage(prompt: prompt, seed: seed)
                await MainActor.run {
                    images.insert(image, at: 0)
                    imageBusy = false
                }
            } catch {
                await MainActor.run {
                    imageBusy = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

struct ChatBubble: View {
    let message: KDChatMessage

    private var isUser: Bool { message.role == "user" }

    var body: some View {
        HStack {
            if isUser { Spacer(minLength: 48) }
            Text(message.content)
                .font(.callout)
                .textSelection(.enabled)
                .padding(10)
                .background(isUser ? Color(UIColor.systemFill) : Color(UIColor.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            if !isUser { Spacer(minLength: 48) }
        }
    }
}

struct GeneratedImageCell: View {
    let image: UIImage

    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(height: 160)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(UIColor.separator).opacity(0.5), lineWidth: 0.5)
            )
            .contextMenu {
                Button {
                    UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
                } label: {
                    Label("Save to Photos", systemImage: "square.and.arrow.down")
                }
            }
    }
}
