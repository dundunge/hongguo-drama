// SPDX-License-Identifier: GPL-3.0-only
// iPadOS 16 单窗口场景：承载 MainViewController，并把前后台切换转交给它
// （通知 JS window.__nativeAppState，回前台时检查本机 HTTP 服务存活）。
import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    private var main: MainViewController? { window?.rootViewController as? MainViewController }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.backgroundColor = .black
        window.rootViewController = MainViewController()
        window.makeKeyAndVisible()
        self.window = window
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        main?.sceneDidEnterBackground()
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        AppDelegate.activateAudioSession()
        main?.sceneWillEnterForeground()
    }
}
