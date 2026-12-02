// 阶段 2：原生播放循环（不是套壳）
//
// 设计要点：
//  1. 原生自己轮询 /api/status，发现"有直播会话且没暂停"就接管播放；
//  2. 每次 POST /api/sessions/:id/next 拿下一段音频 URL，用 AVPlayer 播，播完再取；
//     —— 弹幕回复就是 next 返回的另一段（kind=reply），天然按顺序插进来；
//  3. AVAudioSession(.playback) + UIBackgroundModes=audio，所以锁屏/切后台循环不会停；
//  4. 锁屏和控制中心显示「云声助播 · 直播中」，支持暂停/继续。
//
// 网页侧只负责 UI：开播/停播/改话术。为避免双份声音，网页的播放循环在检测到
// window.__xcNativeAudio 时会自行让位（见 pages-feedback-feedback 的补丁）。

import UIKit
import Capacitor
import AVFoundation
import MediaPlayer

final class XCNativeAudio: NSObject {

    static let shared = XCNativeAudio()

    private var player: AVPlayer?
    private var pollTimer: Timer?
    private var lastItemId: String?
    private var currentSession: String?
    private var base: String = ""
    private var token: String = ""
    private var playing = false

    // MARK: - 启动

    func boot() {
        configureSession()
        startPolling()
    }

    private func configureSession() {
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playback, mode: .default, options: [])
            try s.setActive(true)
        } catch {
            NSLog("[xc] audio session 失败: \(error)")
        }
    }

    /// 回前台后强制重新从网页取一次登录信息（可能刚重新登录过）
    func invalidateCredentials() {
        base = ""
        token = ""
    }

    // MARK: - 轮询服务端状态（谁是权威：服务端）

    private func startPolling() {
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.sync()
        }
    }

    private func sync() {
        // 每次轮询都重新打标记：网页刷新（登录跳转）后 window 会重置，标记会丢，
        // 丢了网页就会自己播，和原生形成双份声音。
        if let webView = Self.findWebView() {
            DispatchQueue.main.async {
                webView.evaluateJavaScript("window.__xcNativeAudio = true;", completionHandler: nil)
            }
        }
        if !base.isEmpty, !token.isEmpty { fetchStatus(); return }
        readStorage { [weak self] base, token in
            guard let self, let base, let token, !base.isEmpty, !token.isEmpty else { return }
            self.base = base
            self.token = token
            self.fetchStatus()
        }
    }

    /// 从 WKWebView 的 localStorage 里取登录信息（只在登录后才有）
    private func readStorage(_ done: @escaping (String?, String?) -> Void) {
        guard let webView = Self.findWebView() else { return done(nil, nil) }
        let js = """
        (function(){try{return JSON.stringify({b:localStorage.getItem('serviceBase')||'',t:localStorage.getItem('serviceToken')||''})}catch(e){return ''}})()
        """
        DispatchQueue.main.async {
            webView.evaluateJavaScript(js) { result, _ in
                guard let str = result as? String, let d = str.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                    return done(nil, nil)
                }
                done(obj["b"] as? String, obj["t"] as? String)
            }
        }
    }

    private func fetchStatus() {
        request(path: "/api/status", method: "GET", body: nil) { [weak self] obj in
            guard let self else { return }
            let sessions = (obj?["sessions"] as? [[String: Any]]) ?? []
            guard let live = sessions.first, let id = live["id"] as? String else {
                self.stopPlayback()
                return
            }
            let paused = (live["paused"] as? Bool) ?? false
            if paused {
                self.stopPlayback()
            } else if self.currentSession != id || !self.playing {
                self.begin(sessionId: id)
            }
        }
    }

    // MARK: - 播放循环

    private func begin(sessionId: String) {
        currentSession = sessionId
        lastItemId = nil
        playing = true
        updateNowPlaying(live: true)
        playNext()
    }

    private func playNext() {
        guard playing, let sid = currentSession else { return }
        var body: [String: Any] = [:]
        if let ack = lastItemId { body["ack"] = ack }
        let data = try? JSONSerialization.data(withJSONObject: body)
        request(path: "/api/sessions/\(sid)/next", method: "POST", body: data) { [weak self] obj in
            guard let self, self.playing else { return }
            guard let item = obj?["item"] as? [String: Any],
                  let path = item["url"] as? String else {
                // 没有可播内容（在生成中），稍后再试
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.playNext() }
                return
            }
            self.lastItemId = item["id"] as? String
            let url = path.hasPrefix("http") ? path : self.base + path
            DispatchQueue.main.async { self.play(url: url) }
        }
    }

    private func play(url: String) {
        guard let u = URL(string: url) else { return }
        let item = AVPlayerItem(url: u)
        if player == nil {
            player = AVPlayer(playerItem: item)
        } else {
            player?.replaceCurrentItem(with: item)
        }
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            self?.playNext()
        }
        player?.play()
        updateNowPlaying(live: true)
    }

    private func stopPlayback() {
        guard playing || player != nil else { return }
        playing = false
        currentSession = nil
        lastItemId = nil
        player?.pause()
        player = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: - 网络

    private func request(path: String, method: String, body: Data?, done: @escaping ([String: Any]?) -> Void) {
        guard let url = URL(string: base + path) else { return done(nil) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if body != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return done(nil)
            }
            done(obj)
        }.resume()
    }

    // MARK: - 锁屏 / 控制中心

    private func updateNowPlaying(live: Bool) {
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = "云声助播"
        info[MPMediaItemPropertyArtist] = live ? "直播中" : ""
        info[MPNowPlayingInfoPropertyIsLiveStream] = live
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            self?.player?.play()
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            self?.player?.pause()
            return .success
        }
    }

    // MARK: - 找到 Capacitor 的 WebView

    static func findWebView() -> WKWebView? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for w in scene.windows {
                if let bridge = w.rootViewController as? CAPBridgeViewController {
                    return bridge.webView
                }
                if let v = findWebView(in: w.rootViewController) { return v }
            }
        }
        return nil
    }

    private static func findWebView(in vc: UIViewController?) -> WKWebView? {
        guard let vc else { return nil }
        if let bridge = vc as? CAPBridgeViewController { return bridge.webView }
        for child in vc.children {
            if let v = findWebView(in: child) { return v }
        }
        if let presented = vc.presentedViewController, let v = findWebView(in: presented) { return v }
        return nil
    }
}

@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        XCNativeAudio.shared.boot()
        // 给网页暴露一个标记：有原生播放时，网页自己不再播放，避免双份声音
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if let webView = XCNativeAudio.findWebView() {
                webView.evaluateJavaScript("window.__xcNativeAudio = true;", completionHandler: nil)
            }
        }
        return true
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        XCNativeAudio.shared.invalidateCredentials()
        if let webView = XCNativeAudio.findWebView() {
            webView.evaluateJavaScript("window.__xcNativeAudio = true;", completionHandler: nil)
        }
    }
}
