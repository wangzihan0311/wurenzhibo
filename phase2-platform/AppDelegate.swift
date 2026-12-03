// 阶段 2：原生播放引擎（v4 加固版）
//
// 相对 v3 补的稳定性：
//   1. 电话/其他 App 打断后自动恢复播放（interruption / route change）；
//   2. 单段音频加载失败自动重试（失败 2 次才跳过，不会整条链停住）；
//   3. 锁屏遥控按钮只注册一次（v3 每次播放都加，会重复触发）；
//   4. 看门狗：45 秒没有任何进展就重新拉取，防止卡死；
//   5. 401 时丢弃缓存的 token，回网页重新取，自动恢复；
//   6. 网页"让位"标记只在需要时补打，不再每 3 秒都执行 JS。

import UIKit
import Capacitor
import AVFoundation
import MediaPlayer

final class XCNativeAudio: NSObject {

    static let shared = XCNativeAudio()

    private var player: AVPlayer?
    private var currentItem: AVPlayerItem?
    private var pollTimer: Timer?
    private var watchdog: Timer?
    private var progressTimer: Timer?

    private var base = ""
    private var token = ""
    private var currentSession: String?
    private var lastItemId: String?
    private var currentURL: String?
    private var retryCount = 0

    private var playing = false
    private var remoteConfigured = false
    private var lastProgressAt = Date()
    private var lastFlagAt = Date.distantPast
    private var lastPaused = false

    // MARK: - 生命周期

    func boot() {
        configureSession()
        observeSystemEvents()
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

    private func observeSystemEvents() {
        let c = NotificationCenter.default
        // 来电 / 闹钟 / 其他 App 抢占
        c.addObserver(self, selector: #selector(handleInterruption(_:)),
                      name: AVAudioSession.interruptionNotification, object: nil)
        // 拔耳机、切蓝牙
        c.addObserver(self, selector: #selector(handleRouteChange(_:)),
                      name: AVAudioSession.routeChangeNotification, object: nil)
        // 单段播放失败
        c.addObserver(self, selector: #selector(handleItemFailed(_:)),
                      name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            player?.pause()
        case .ended:
            let opts = (info[AVAudioSessionInterruptionOptionKey] as? UInt).map {
                AVAudioSession.InterruptionOptions(rawValue: $0)
            }
            if opts?.contains(.shouldResume) ?? true {
                try? AVAudioSession.sharedInstance().setActive(true)
                player?.play()
                lastProgressAt = Date()
            }
        @unknown default:
            break
        }
    }

    @objc private func handleRouteChange(_ note: Notification) {
        // 设备切换后如果还在播放态，确保继续出声
        if playing, player?.rate == 0 {
            try? AVAudioSession.sharedInstance().setActive(true)
            player?.play()
        }
    }

    @objc private func handleItemFailed(_ note: Notification) {
        let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription ?? "?"
        log("item failed: \(err)")
        guard playing else { return }
        retryCurrent()
    }

    // MARK: - 轮询服务端（服务端是权威）

    private func startPolling() {
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.sync()
        }
        watchdog = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.checkStall()
        }
        // 3 秒一次主动检查播放进度：不依赖系统"播放结束"回调
        progressTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.tickPlayback()
        }
    }

    /// 主动推进播放：播完就取下一段，卡住就重试
    private func tickPlayback() {
        guard playing, let p = player, let item = p.currentItem else { return }
        let rate = p.rate
        let cur = p.currentTime().seconds
        let dur = item.duration.seconds
        let idle = Date().timeIntervalSince(lastProgressAt)

        if rate > 0 {
            lastProgressAt = Date()
            return
        }

        // 已经播到结尾 → 取下一段
        if dur.isFinite, dur > 0, cur.isFinite, cur >= dur - 0.25 {
            log("tick ended cur=\(Int(cur)) dur=\(Int(dur))")
            playNext()
            return
        }

        // 没在播也没到结尾：先尝试恢复播放，长时间不动就重试本段
        if idle > 6 {
            p.play()
        }
        if idle > 20 {
            log("tick stuck cur=\(Int(cur)) dur=\(Int(dur)) idle=\(Int(idle))")
            lastProgressAt = Date()
            retryCurrent()
        }
    }

    private func sync() {
        ensureWebYields()
        if base.isEmpty || token.isEmpty {
            readStorage { [weak self] b, t in
                guard let self, let b, let t, !b.isEmpty, !t.isEmpty else { return }
                self.base = b
                self.token = t
                self.log("token ok")
                self.fetchStatus()
            }
        } else {
            fetchStatus()
        }
    }

    /// 让网页让位（网页那边检测到 window.__xcNativeAudio 就不自己播了）
    private func ensureWebYields() {
        guard Date().timeIntervalSince(lastFlagAt) > 20 else { return }
        guard let webView = Self.findWebView() else { return }
        lastFlagAt = Date()
        DispatchQueue.main.async {
            webView.evaluateJavaScript("window.__xcNativeAudio = true;", completionHandler: nil)
        }
    }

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
        request(path: "/api/status", method: "GET", body: nil) { [weak self] code, obj in
            guard let self else { return }
            if code == 401 { self.base = ""; self.token = ""; return }
            let sessions = (obj?["sessions"] as? [[String: Any]]) ?? []
            self.log("status code=\(code) sessions=\(sessions.count)")
            guard let live = sessions.first, let id = live["id"] as? String else {
                self.stopPlayback()
                return
            }
            let paused = (live["paused"] as? Bool) ?? false
            if paused != lastPaused {
                lastPaused = paused
                self.log("paused=\(paused)")
            }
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
        retryCount = 0
        playing = true
        lastProgressAt = Date()
        self.log("begin session=\(sessionId)")
        DispatchQueue.main.async {
            self.setupRemoteCommands()
            self.updateNowPlaying()
        }
        playNext()
    }

    private func playNext() {
        guard playing, let sid = currentSession else { return }
        var body: [String: Any] = [:]
        if let ack = lastItemId { body["ack"] = ack }
        let data = try? JSONSerialization.data(withJSONObject: body)
        request(path: "/api/sessions/\(sid)/next", method: "POST", body: data) { [weak self] code, obj in
            guard let self, self.playing else { return }
            if code == 401 { self.base = ""; self.token = ""; return }
            guard let item = obj?["item"] as? [String: Any],
                  let path = item["url"] as? String else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.playNext() }
                return
            }
            self.lastItemId = item["id"] as? String
            self.log("next ok code=\(code)")
            self.retryCount = 0
            let url = path.hasPrefix("http") ? path : self.base + path
            DispatchQueue.main.async { self.play(url: url) }
        }
    }

    private func play(url: String) {
        guard let u = URL(string: url) else { return }
        currentURL = url
        let item = AVPlayerItem(url: u)
        currentItem = item
        if player == nil {
            player = AVPlayer(playerItem: item)
        } else {
            player?.replaceCurrentItem(with: item)
        }
        player?.play()
        lastProgressAt = Date()
        self.log("play url=\(url.suffix(36))")
        updateNowPlaying()
    }

    /// 当前段失败：重试 2 次，仍失败就跳过，保证整条链不断
    private func retryCurrent() {
        guard playing, let url = currentURL else { return }
        if retryCount < 2 {
            retryCount += 1
            NSLog("[xc] 重试第 \(retryCount) 次: \(url)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.play(url: url) }
        } else {
            retryCount = 0
            playNext()
        }
    }

    /// 看门狗：长时间没有任何进展视为卡死
    private func checkStall() {
        guard playing, player != nil else { return }
        let idle = Date().timeIntervalSince(lastProgressAt)
        if idle > 45, player?.rate == 0 {
            NSLog("[xc] 看门狗触发，重新拉取")
            lastProgressAt = Date()
            retryCurrent()
        }
    }

    private func stopPlayback() {
        guard playing || player != nil else { return }
        playing = false
        currentSession = nil
        lastItemId = nil
        currentURL = nil
        player?.pause()
        player = nil
        currentItem = nil
        DispatchQueue.main.async {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    // MARK: - 诊断日志（发到服务端，便于排查播放链路）

    func log(_ msg: String) {
        guard !base.isEmpty, let url = URL(string: base + "/xc-log") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 8
        let payload: [String: Any] = ["t": Date().timeIntervalSince1970, "msg": String(msg.prefix(300))]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: - 网络

    private func request(path: String, method: String, body: Data?,
                         done: @escaping (Int, [String: Any]?) -> Void) {
        guard let url = URL(string: base + path) else { return done(-1, nil) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 20
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if body != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            var obj: [String: Any]?
            if let data { obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] }
            if code == 200 { self.markProgress() }
            done(code, obj)
        }.resume()
    }

    private func markProgress() {
        DispatchQueue.main.async { self.lastProgressAt = Date() }
    }

    // MARK: - 锁屏

    private func setupRemoteCommands() {
        guard !remoteConfigured else { return }
        remoteConfigured = true
        UIApplication.shared.beginReceivingRemoteControlEvents()
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in self?.player?.play(); return .success }
        c.pauseCommand.addTarget { [weak self] _ in self?.player?.pause(); return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let p = self?.player else { return .commandFailed }
            if p.rate == 0 { p.play() } else { p.pause() }
            return .success
        }
    }

    private func updateNowPlaying() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.updateNowPlaying() }
            return
        }
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = "云声助播"
        info[MPMediaItemPropertyArtist] = "直播中"
        info[MPNowPlayingInfoPropertyIsLiveStream] = true
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - 找 WebView

    static func findWebView() -> WKWebView? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for w in scene.windows {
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
        if let p = vc.presentedViewController, let v = findWebView(in: p) { return v }
        return nil
    }
}

@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        XCNativeAudio.shared.boot()
        return true
    }
}
