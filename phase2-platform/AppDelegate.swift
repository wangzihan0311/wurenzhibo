// ⚠️ 草稿，尚未在 Xcode 里编译验证过 —— 阶段 1 跑通后再启用，届时在 CI 上迭代。
// 阶段 2 用：把播放交给原生 AVPlayer，App 切后台/锁屏也能一直播。
// 用法：等阶段 1 的包能装能登录之后，再用这份文件覆盖 ios/App/App/AppDelegate.swift。
//
// 原理：
//  - AVAudioSession 设成 .playback，配合 Info.plist 的 UIBackgroundModes=audio，系统才允许后台出声；
//  - 网页侧通过 window.webkit.messageHandlers.xcAudio.postMessage({action:'play', url}) 触发；
//  - 原生拉一条不结束的 MP3 流，网页 JS 被冻结也不影响播放。

import UIKit
import Capacitor
import AVFoundation
import MediaPlayer

@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate, WKScriptMessageHandler {

    var window: UIWindow?
    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            print("[audio] session 配置失败: \(error)")
        }
        return true
    }

    // Capacitor 6 通过 scene 或 viewController 挂载，这里在 viewController 就绪后注入桥
    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        config.delegateClass = nil
        return config
    }

    /// 在 Capacitor 的 WebView 里注册 JS -> 原生消息通道
    func attachAudioBridge(to webView: WKWebView) {
        webView.configuration.userContentController.add(self, name: "xcAudio")
        let js = """
        (function(){
          if (window.__xcNativeAudio) return;
          window.__xcNativeAudio = {
            play: function(url){ try{ window.webkit.messageHandlers.xcAudio.postMessage({action:'play',url:url}) }catch(e){} },
            stop: function(){ try{ window.webkit.messageHandlers.xcAudio.postMessage({action:'stop'}) }catch(e){} }
          };
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        switch action {
        case "play":
            guard let urlString = body["url"] as? String, let url = URL(string: urlString) else { return }
            play(url: url)
        case "stop":
            stop()
        default:
            break
        }
    }

    private func play(url: URL) {
        do { try AVAudioSession.sharedInstance().setActive(true) } catch {}
        let item = AVPlayerItem(url: url)
        playerItem = item
        if player == nil {
            player = AVPlayer(playerItem: item)
        } else {
            player?.replaceCurrentItem(with: item)
        }
        player?.play()
        setupRemoteCommands()
        updateNowPlaying()
        // 流意外中断时自动重连
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.play(url: url) }
        }
    }

    private func stop() {
        player?.pause()
        player = nil
        playerItem = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in self?.player?.play(); return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.player?.pause(); return .success }
    }

    private func updateNowPlaying() {
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = "云声助播"
        info[MPMediaItemPropertyArtist] = "直播中"
        info[MPNowPlayingInfoPropertyIsLiveStream] = true
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
