// 阶段 2 v8：原生播放核心（AVAudioPlayer + 主动下载，替换 AVPlayer 流式播放）
//
// 为什么换：
//   v6/v7 用 AVPlayer 边下边播，实测「播完一段后卡住、系统不回调结束」，
//   http 分段 + 音频会话被网页抢夺时都会出现。改成：
//     1. 用 URLSession 把整段音频下发到内存（每段约 100~200KB）；
//     2. 用 AVAudioPlayer 播（有可靠的 didFinishPlaying 回调、duration 确定）；
//     3. 三段式保护：didFinish 回调 + 3 秒进度检查 + 25 秒看门狗，任一条都能推进；
//     4. 每次播放前重新激活音频会话；来电/耳机切换后自动恢复。
//
// 网页侧：检测到 window.__xcNativeAudio 就不再自己播、不再暂停/删除会话。

import UIKit
import Capacitor
import AVFoundation
import MediaPlayer

final class XCNativeAudio: NSObject, AVAudioPlayerDelegate {

    static let shared = XCNativeAudio()

    private var player: AVAudioPlayer?
    private var pollTimer: Timer?
    private var tickTimer: Timer?

    private var base = ""
    private var token = ""
    private var currentSession: String?
    private var lastItemId: String?
    private var currentURL: String?

    private var playing = false
    private var loading = false
    private var retryCount = 0
    private var remoteConfigured = false
    private var lastProgressAt = Date()
    private var lastFlagAt = Date.distantPast
    private var lastPaused = false

    /// 预取：当前段播放时，下一段已经下载好放在这里，播完无缝接上
    private var buffered: (id: String, data: Data, kind: String)?
    private var fetching = false
    /// 服务端是否有待播的弹幕回复；有就丢掉预取的话术，优先插播回复
    private var replyPending = false
    private var ackOverride: String?

    // MARK: - 启动

    func boot() {
        configureSession()
        observeSystemEvents()
        startTimers()
        log("boot")
    }

    private func configureSession() {
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playback, mode: .default, options: [])
            try s.setActive(true)
        } catch {
            log("session error \(error.localizedDescription)")
        }
    }

    private func observeSystemEvents() {
        let c = NotificationCenter.default
        c.addObserver(self, selector: #selector(handleInterruption(_:)),
                      name: AVAudioSession.interruptionNotification, object: nil)
        c.addObserver(self, selector: #selector(handleRouteChange(_:)),
                      name: AVAudioSession.routeChangeNotification, object: nil)
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if type == .began {
            log("interruption began")
            player?.pause()
        } else {
            log("interruption ended")
            try? AVAudioSession.sharedInstance().setActive(true)
            if playing { player?.play() }
        }
    }

    @objc private func handleRouteChange(_ note: Notification) {
        guard playing else { return }
        log("route change")
        try? AVAudioSession.sharedInstance().setActive(true)
        if player?.isPlaying == false { player?.play() }
    }

    // MARK: - 定时器

    private func startTimers() {
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.sync()
        }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    /// 从后台回到前台时调用：重新激活音频会话并检查是否还在播
    func wakeUp() {
        try? AVAudioSession.sharedInstance().setActive(true)
        sync()
        if playing, player?.isPlaying != true, !loading {
            log("wake resume")
            playNext()
            ensureContinuity()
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

    private func ensureWebYields() {
        guard Date().timeIntervalSince(lastFlagAt) > 20, let webView = Self.findWebView() else { return }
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
            guard let live = sessions.first, let id = live["id"] as? String else {
                if self.playing { self.log("no session") }
                self.stopPlayback()
                return
            }
            let paused = (live["paused"] as? Bool) ?? false
            self.replyPending = (live["replyPending"] as? Bool) ?? false
            if paused != self.lastPaused {
                self.lastPaused = paused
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
        log("begin \(sessionId.prefix(8))")
        DispatchQueue.main.async {
            self.setupRemoteCommands()
            self.updateNowPlaying()
        }
        playNext()
    }

    private func playNext() {
        guard playing, let sid = currentSession, !loading else { return }
        loading = true
        var body: [String: Any] = [:]
        if let ack = ackOverride ?? lastItemId { body["ack"] = ack }
        ackOverride = nil
        let data = try? JSONSerialization.data(withJSONObject: body)
        request(path: "/api/sessions/\(sid)/next", method: "POST", body: data) { [weak self] code, obj in
            guard let self else { return }
            guard self.playing else { self.loading = false; return }
            if code == 401 { self.base = ""; self.token = ""; self.loading = false; return }
            guard let item = obj?["item"] as? [String: Any], let p = item["url"] as? String else {
                self.loading = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.playNext() }
                return
            }
            self.lastItemId = item["id"] as? String
            self.retryCount = 0
            self.loading = false
            let url = p.hasPrefix("http") ? p : self.base + p
            self.log("next ok")
            self.download(url)
        }
    }

    /// 预取下一段：当前段在播的时候就把下一段拿到内存，消除段间空档
    private func prefetch() {
        guard playing, !fetching, buffered == nil, let sid = currentSession else { return }
        fetching = true
        var body: [String: Any] = [:]
        if let ack = lastItemId { body["ack"] = ack }
        let data = try? JSONSerialization.data(withJSONObject: body)
        request(path: "/api/sessions/\(sid)/next", method: "POST", body: data) { [weak self] code, obj in
            guard let self else { return }
            guard self.playing else { self.fetching = false; return }
            guard let item = obj?["item"] as? [String: Any],
                  let p = item["url"] as? String,
                  let id = item["id"] as? String else {
                // 内容还没合成好，半秒后再试（此时当前段还在播，不着急）
                self.fetching = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.prefetch() }
                return
            }
            let url = p.hasPrefix("http") ? p : self.base + p
            guard let u = URL(string: url) else { self.fetching = false; return }
            var req = URLRequest(url: u)
            req.timeoutInterval = 20
            URLSession.shared.dataTask(with: req) { d, resp, _ in
                guard let d, d.count > 1000 else {
                    self.fetching = false
                    return
                }
                self.buffered = (id, d, (item["kind"] as? String) ?? "script")
                self.fetching = false
                self.log("prefetched \(d.count)B")
            }.resume()
        }
    }

    /// 预取队列是否就绪
    private func takeBuffered() -> (id: String, data: Data, kind: String)? {
        guard let b = buffered else { return nil }
        buffered = nil
        return b
    }
    private func download(_ url: String) {
        guard let u = URL(string: url) else { return }
        currentURL = url
        var req = URLRequest(url: u)
        req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            guard self.playing else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            guard let data, data.count > 1000, code == 200 || code == 206 else {
                self.log("download fail code=\(code) err=\(err?.localizedDescription ?? "-")")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.retryOrNext() }
                return
            }
            self.log("downloaded \(data.count)B")
            DispatchQueue.main.async { self.play(data: data) }
        }.resume()
    }

    private func play(data: Data) {
        guard playing else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(data: data)
            p.delegate = self
            p.prepareToPlay()
            guard p.play() else {
                log("play returned false")
                retryOrNext()
                return
            }
            player = p
            lastProgressAt = Date()
            log("play dur=\(Int(p.duration))s")
            updateNowPlaying()
            prefetch()
        } catch {
            log("decode error \(error.localizedDescription)")
            retryOrNext()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        lastProgressAt = Date()
        advance()
    }

    /// 一段播完后的推进：弹幕回复优先插播，否则接预取好的下一段
    private func advance() {
        guard playing else { return }
        log("advance buf=\(buffered != nil ? 1 : 0) rp=\(replyPending ? 1 : 0)")
        if replyPending, buffered?.kind != "reply" {
            if let b = buffered {
                ackOverride = b.id      // 通知服务端丢掉这段预取的话术
                buffered = nil
            }
            log("reply first")
            playNext()
            ensureContinuity()
            return
        }
        if let b = takeBuffered() {
            lastItemId = b.id
            retryCount = 0
            log("finish→buffered")
            play(data: b.data)
        } else {
            playNext()
            ensureContinuity()
        }
    }

    /// 段尾刷新"有没有待播回复"（只读状态，不消耗队列）
    private func refreshReplyPending() {
        guard !loading, !fetching else { return }
        request(path: "/api/status", method: "GET", body: nil) { [weak self] code, obj in
            guard let self, code == 200 else { return }
            let sessions = (obj?["sessions"] as? [[String: Any]]) ?? []
            if let live = sessions.first {
                self.replyPending = (live["replyPending"] as? Bool) ?? false
            }
        }
    }

    /// 空档兜底：2 秒内还没出声就再催一次，并申请后台时间，避免被 iOS 挂起
    private func ensureContinuity() {
        var task: UIBackgroundTaskIdentifier = .invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "xc-gap") {
            UIApplication.shared.endBackgroundTask(task)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            if self.playing, self.player?.isPlaying != true, !self.loading {
                self.log("gap retry")
                self.playNext()
            }
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        log("decode error \(error?.localizedDescription ?? "-")")
        retryOrNext()
    }

    /// 3 秒检查：正常播放就推进计时，未在播且非加载中就恢复或重试
    private func tick() {
        guard playing, !loading else { return }
        if let p = player {
            if p.isPlaying {
                lastProgressAt = Date()
                // 一段快播完时刷新一次"有没有待播回复"，避免用 5 秒前的旧状态做判断
                if p.duration > 0, p.currentTime >= p.duration - 3.0 { refreshReplyPending() }
                return
            }
            // 已经到结尾但回调没来
            if p.duration > 0, p.currentTime >= p.duration - 0.03 {
                log("tick ended")
                advance()
                return
            }
            let idle = Date().timeIntervalSince(lastProgressAt)
            if idle > 8 {
                try? AVAudioSession.sharedInstance().setActive(true)
                if !p.play() { log("tick resume fail") }
            }
            if idle > 25 {
                log("tick stuck idle=\(Int(idle))")
                retryOrNext()
            }
        } else {
            let idle = Date().timeIntervalSince(lastProgressAt)
            if idle > 8 {
                log("tick empty idle=\(Int(idle))")
                playNext()
            }
        }
    }

    private func retryOrNext() {
        guard playing else { return }
        if retryCount < 2, let url = currentURL {
            retryCount += 1
            log("retry \(retryCount)")
            download(url)
        } else {
            retryCount = 0
            playNext()
        }
    }

    private func stopPlayback() {
        guard playing || player != nil else { return }
        playing = false
        loading = false
        buffered = nil
        fetching = false
        currentSession = nil
        lastItemId = nil
        currentURL = nil
        player?.stop()
        player = nil
        log("stop")
        DispatchQueue.main.async {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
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
            done(code, obj)
        }.resume()
    }

    func log(_ msg: String) {
        NSLog("[xc] \(msg)")
        guard !base.isEmpty, let url = URL(string: base + "/xc-log") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 8
        let payload: [String: Any] = ["t": Date().timeIntervalSince1970, "msg": String(msg.prefix(280))]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: - 锁屏

    private func setupRemoteCommands() {
        guard !remoteConfigured else { return }
        remoteConfigured = true
        UIApplication.shared.beginReceivingRemoteControlEvents()
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            guard let p = self?.player else { return .commandFailed }
            try? AVAudioSession.sharedInstance().setActive(true)
            return p.play() ? .success : .commandFailed
        }
        c.pauseCommand.addTarget { [weak self] _ in
            self?.player?.pause()
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let p = self?.player else { return .commandFailed }
            if p.isPlaying { p.pause(); return .success }
            return p.play() ? .success : .commandFailed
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

    // 从后台/锁屏回来：立即对齐一次状态，避免“回来还是没声”
    func applicationDidBecomeActive(_ application: UIApplication) {
        XCNativeAudio.shared.wakeUp()
    }
}
