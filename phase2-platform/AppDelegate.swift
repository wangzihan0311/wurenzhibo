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
    private var currentItemId: String?
    private var currentItemKind = "script"
    private var advanceInProgress = false
    /// 中途插话：暂停当前句 → 播回复 → 原样续上
    private var interjecting = false
    private var pausedPlayer: AVAudioPlayer?
    private var pausedItemId: String?
    private var pausedItemKind = "script"
    private var interjectTimer: Timer?
    private var loadingSince: Date?
    private var currentItemGeneration = 0

    private var playing = false
    private var loading = false
    private var retryCount = 0
    private var remoteConfigured = false
    private var lastProgressAt = Date()
    private var lastFlagAt = Date.distantPast
    private var lastPaused = false

    /// 预取：当前段播放时，下一段已经下载好放在这里，播完无缝接上

    private var fetching = false
    /// 服务端是否有待播的弹幕回复；有就丢掉预取的话术，优先插播回复
    private var replyPending = false
    private var replyStatusInFlight = false
    private var lastReplyStatusAt = Date.distantPast


    // MARK: - 启动

    func boot() {
        log("boot build=v18")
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
        // 1.5 秒查一次"有没有可以插播的回复"：比段长快得多，接近真人反应
        // 不再做"中途插话"：VBR 音频的 duration 不准，按剩余时长判断会提前切断段落尾巴。
        // 现在一律在段落自然播完后交接（服务端把段落切短到 28 字左右，等待感依然很小）。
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
            self.applyStatus(code: code, obj: obj)
        }
    }

    private func applyStatus(code: Int, obj: [String: Any]?) {
        guard code == 200 else { return }
        let sessions = (obj?["sessions"] as? [[String: Any]]) ?? []
        guard let live = sessions.first, let id = live["id"] as? String else {
            if playing { log("no session") }
            stopPlayback()
            return
        }
        let paused = (live["paused"] as? Bool) ?? false
        replyPending = (live["replyPending"] as? Bool) ?? false
        if paused != lastPaused {
            lastPaused = paused
            log("paused=\(paused)")
        }
        if paused {
            stopPlayback()
        } else if currentSession != id || !playing {
            begin(sessionId: id)
        }
    }

    // MARK: - 播放循环

    private func begin(sessionId: String) {
        currentSession = sessionId
        lastItemId = nil
        currentItemId = nil
        currentItemKind = "script"
        advanceInProgress = false
        fetching = false
        loading = false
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
        loadingSince = Date()
        var body: [String: Any] = [:]
        if let ack = lastItemId { body["ack"] = ack }
        let data = try? JSONSerialization.data(withJSONObject: body)
        request(path: "/api/sessions/\(sid)/next", method: "POST", body: data) { [weak self] code, obj in
            guard let self else { return }
            guard self.playing else { self.loading = false; self.loadingSince = nil; return }
            if code == 401 { self.base = ""; self.token = ""; self.loading = false; self.loadingSince = nil; return }
            guard let item = obj?["item"] as? [String: Any],
                  let p = item["url"] as? String,
                  let id = item["id"] as? String else {
                self.loading = false
                self.loadingSince = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.playNext() }
                return
            }
            self.loading = false
            self.loadingSince = nil
            self.retryCount = 0
            let url = p.hasPrefix("http") ? p : self.base + p
            self.log("next id=\(id.prefix(8)) kind=\(item["kind"] as? String ?? "?")")
            self.download(url, itemId: id, kind: (item["kind"] as? String) ?? "script")
        }
    }

    /// 预取只用于"提醒服务端提前合成下一段"，客户端不再自己存一份。
    /// 之前客户端也缓存一份，和服务端的预取槽形成两套状态，ack 指针会错位（重复播/跳段/长时间空闲）。
    private func prefetch() {
        guard playing, !fetching, let sid = currentSession else { return }
        fetching = true
        request(path: "/api/sessions/\(sid)/prefetch", method: "POST", body: Data("{}".utf8)) { [weak self] code, obj in
            guard let self else { return }
            self.fetching = false
            let kind = (obj?["item"] as? [String: Any])?["kind"] as? String ?? "-"
            self.log("lookahead code=\(code) kind=\(kind)")
        }
    }
    private func download(_ url: String, itemId: String, kind: String) {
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
            self.log("downloaded id=\(itemId.prefix(8)) bytes=\(data.count)")
            DispatchQueue.main.async { self.play(data: data, itemId: itemId, kind: kind) }
        }.resume()
    }

    private func play(data: Data, itemId: String, kind: String) {
        guard playing else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            if !session.isOtherAudioPlaying { try? session.setActive(true) }
            let p = try AVAudioPlayer(data: data)
            p.delegate = self
            p.prepareToPlay()
            guard p.play() else {
                log("play returned false id=\(itemId.prefix(8))")
                retryOrNext()
                return
            }
            player = p
            currentItemId = itemId
            currentItemKind = kind
            currentItemGeneration += 1
            advanceInProgress = false
            lastProgressAt = Date()
            log("play id=\(itemId.prefix(8)) kind=\(kind) dur=\(Int(p.duration))s")
            updateNowPlaying()
            prefetch()
        } catch {
            log("decode error id=\(itemId.prefix(8)) \(error.localizedDescription)")
            retryOrNext()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        lastProgressAt = Date()
        // 插话播完了：回到刚才被打断的那句，而不是取下一段
        if interjecting {
            // 被打断的这句不再续读：直接确认掉它，进入下一段话术。
            interjecting = false
            if let id = pausedItemId { lastItemId = id }
            pausedPlayer?.stop()
            pausedPlayer = nil
            pausedItemId = nil
            log("skip interrupted segment")
            playNext()
            ensureContinuity()
            return
        }
        advance()
    }

    /// 一段播完后的推进。服务端自己会优先返回待播的弹幕回复，客户端只管 ack + 取下一段。
    private func advance() {
        // 播放中绝不推进：这是"话术被切断"的最后一道防线
        guard playing, !advanceInProgress, !interjecting, player?.isPlaying != true else { return }
        advanceInProgress = true
        // 闸门兜底：playNext 可能因为 loading 早退，不能在闸门里永久卡住
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self else { return }
            if self.advanceInProgress { self.advanceInProgress = false }
        }
        if let id = currentItemId { lastItemId = id }
        log("advance ack=\((currentItemId ?? "-").prefix(8)) kind=\(currentItemKind) rp=\(replyPending ? 1 : 0)")
        retryCount = 0
        playNext()
        ensureContinuity()
    }

    /// 插话检查：每 1.5 秒问一次服务端有没有已合成好的回复。
    /// 有就把当前这句暂停、播回复，播完原样续上——像真人被打断后接着讲。
    private func checkInterject() {
        // 只在"这句话快说完了"时才插话：中途切断会把句子尾巴切掉，
        // 听起来就是"回复弹幕时把话术最后半句吃掉"。
        guard playing, !interjecting, replyPending, !loading,
              let sid = currentSession, let p = player, p.isPlaying else { return }
        // 只在段末 0.25 秒内交接：再早就会把这句话的尾巴切掉（"读不全"的来源）
        if p.duration > 0, p.currentTime < p.duration - 0.25 { return }
        var body: [String: Any] = [:]
        let data = try? JSONSerialization.data(withJSONObject: body)
        request(path: "/api/sessions/\(sid)/interject", method: "POST", body: data) { [weak self] code, obj in
            guard let self, code == 200 else { return }
            guard let item = obj?["item"] as? [String: Any],
                  let url = item["url"] as? String,
                  let id = item["id"] as? String else { return }
            DispatchQueue.main.async {
                guard self.playing, !self.interjecting, let cur = self.player, cur.isPlaying else { return }
                self.pausedPlayer = cur
                self.pausedItemId = self.currentItemId
                self.pausedItemKind = self.currentItemKind
                cur.pause()
                self.interjecting = true
                self.log("interject begin")
                // 5 秒内没播起来就放弃插话，继续原句，避免卡住
                DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                    if self.interjecting, self.player?.isPlaying != true {
                        self.log("interject timeout, resume")
                        self.resumeAfterInterject()
                    }
                }
                let full = url.hasPrefix("http") ? url : self.base + url
                self.download(full, itemId: id, kind: "reply")
            }
        }
    }

    /// 插话结束：把暂停的那句接回去
    private func resumeAfterInterject() {
        interjecting = false
        guard let paused = pausedPlayer else { return }
        player = paused
        currentItemId = pausedItemId
        currentItemKind = pausedItemKind
        pausedPlayer = nil
        lastProgressAt = Date()
        try? AVAudioSession.sharedInstance().setActive(true)
        paused.play()
        log("resume script")
    }

    /// 段尾刷新"有没有待播回复"（只读状态，不消耗队列）
    private func refreshReplyPending() {
        let now = Date()
        guard playing, !replyStatusInFlight,
              now.timeIntervalSince(lastReplyStatusAt) > 1.0 else { return }
        replyStatusInFlight = true
        lastReplyStatusAt = now
        request(path: "/api/status", method: "GET", body: nil) { [weak self] code, obj in
            guard let self else { return }
            self.replyStatusInFlight = false
            guard code == 200 else { return }
            let sessions = (obj?["sessions"] as? [[String: Any]]) ?? []
            guard let live = sessions.first, live["id"] as? String == self.currentSession else { return }
            self.replyPending = (live["replyPending"] as? Bool) ?? false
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
            if self.playing, !self.interjecting, self.player?.isPlaying != true, !self.loading {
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
        guard playing else { return }
        // loading 卡住（请求既不成功也不回调）也要能自愈，否则整条播放链会静默停摆
        if loading {
            if let since = loadingSince, Date().timeIntervalSince(since) > 20 {
                log("loading timeout")
                loading = false
                loadingSince = nil
                advanceInProgress = false
                playNext()
            }
            return
        }
        if let p = player {
            if p.isPlaying {
                lastProgressAt = Date()
                // 一段快播完时刷新一次"有没有待播回复"，避免用 5 秒前的旧状态做判断
                if p.duration > 0, p.currentTime >= p.duration - 3.0 { refreshReplyPending() }
                return
            }
            // 只有"确实已经不在播"才推进。VBR 音频的 duration 会偏短，
            // 播放中按 duration 判断会提前跳段——这正是"话术被切断"的最后一处来源。
            if !p.isPlaying, p.duration > 0, p.currentTime >= p.duration - 0.05 {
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
        advanceInProgress = false
        if retryCount < 2, let url = currentURL {
            retryCount += 1
            log("retry \(retryCount)")
            download(url, itemId: currentItemId ?? "", kind: currentItemKind)
        } else {
            retryCount = 0
            playNext()
        }
    }

    private func stopPlayback() {
        guard playing || player != nil else { return }
        playing = false
        loading = false
        fetching = false
        currentSession = nil
        lastItemId = nil
        currentItemId = nil
        currentItemKind = "script"
        currentURL = nil
        advanceInProgress = false
        interjecting = false
        pausedPlayer?.stop()
        pausedPlayer = nil
        pausedItemId = nil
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
