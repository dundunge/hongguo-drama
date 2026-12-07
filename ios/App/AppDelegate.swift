// SPDX-License-Identifier: GPL-3.0-only
// 应用入口：配置播放型音频会话（静音键下仍出声、支持画中画与后台音频），场景由 Info.plist 绑定 SceneDelegate。
import AVFoundation
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        Self.activateAudioSession()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }

    /// .playback + .moviePlayback；回前台时再次激活（其他 App 可能抢占了会话）。
    static func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            NSLog("[Hongguo] 音频会话配置失败：%@", (error as NSError).localizedDescription)
        }
    }
}
