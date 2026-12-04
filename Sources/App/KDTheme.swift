import SwiftUI

// Design tokens. The palette is the system palette: iOS system backgrounds and
// separators, one accent, hierarchy carried by size and weight - no gradients,
// no glows, no decorative color. Icons are SF Symbols throughout.

enum KDTheme {
    static let tileFill = Color(UIColor.tertiarySystemFill)
    static let sectionFill = Color(UIColor.secondarySystemGroupedBackground)
}

struct KDCardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(KDTheme.sectionFill)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(UIColor.separator).opacity(0.5), lineWidth: 0.5)
            )
    }
}

extension View {
    func kdCard() -> some View {
        modifier(KDCardBackground())
    }
}

// Icon tile for a guest app: bitmap icon when available, SF Symbol fallback.
struct AppIconView: View {
    let app: InstalledApp
    var size: CGFloat = 44

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: app.hasExecutable ? "app" : "shippingbox")
                    .font(.system(size: size * 0.45, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(KDTheme.tileFill)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2))
        .task(id: app.id) {
            image = KDLibrary.shared.icon(for: app)
        }
    }
}
