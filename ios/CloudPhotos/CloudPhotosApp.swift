import SwiftUI

@main
struct CloudPhotosApp: App {
    @UIApplicationDelegateAdaptor(BackgroundSessionDelegate.self) private var appDelegate
    @State private var session = SessionStore()
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            Group {
                if let credentials = session.session, let api = session.api {
                    LibraryRoot(session: session, api: api, user: credentials.user)
                        .id(credentials.user.id + credentials.server.absoluteString)
                } else {
                    LoginView(session: session)
                }
            }
            .tint(.blue)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { session.restoreIfNeeded() }
            }
        }
    }
}

final class BackgroundSessionDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundUploads.shared.restoreAll()
        PhotoBackupCenter.shared.register()
        return true
    }
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        BackgroundUploads.shared.handleEvents(identifier: identifier, completion: completionHandler)
    }
}
