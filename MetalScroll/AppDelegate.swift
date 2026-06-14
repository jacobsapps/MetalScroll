import UIKit
import os

/// Marks user actions on the Points of Interest track in Instruments, so a
/// hitch's timestamp can be matched to what was happening on screen.
let pointsOfInterest = OSSignposter(subsystem: "MetalScroll", category: .pointsOfInterest)

@main final class AppDelegate: UIResponder, UIApplicationDelegate {}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = PhotosViewController()
        window.makeKeyAndVisible()
        self.window = window
    }
}
