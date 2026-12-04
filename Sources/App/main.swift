import UIKit
import SwiftUI

// Entry point. The app intentionally uses a plain UIApplicationDelegate lifecycle:
// no scene manifest, one window, SwiftUI content hosted inside.

final class KDAppDelegate: NSObject, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        KDLibrary.shared.loadIfNeeded()

        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: KDRootView())
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    // Files app / share sheet hand-off: opening an .ipa or .apk in KileDefract.
    func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        guard url.isFileURL else { return false }
        DispatchQueue.main.async {
            KDIncomingFile.shared.url = url
        }
        return true
    }
}

// Lightweight bus for incoming files handed over by iOS.
final class KDIncomingFile: ObservableObject {
    static let shared = KDIncomingFile()
    @Published var url: URL?
    private init() {}
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(KDAppDelegate.self))
