import AudioToolbox
import AVFoundation
import Capacitor
import Foundation
import UIKit
import UserNotifications

/// Instant notifications on iPhone without Apple push (which needs a paid developer account).
///
/// iOS suspends apps shortly after they leave the screen. An app that is playing audio is kept
/// running, so Notifye plays a silent, looping sound (mixed with other audio, so music isn't
/// interrupted) while it's in the background. That keeps this listener's streaming connection to
/// the phone's private relay channel open, and every partner tap becomes a Notifye notification
/// with sound right away. Same relay channel as the Android NotifyeListenerService.
///
/// This is not allowed on the App Store but works for sideloaded installs. It stops if the user
/// swipes Notifye away in the app switcher; NotifyeBackgroundCheck is the fallback then.
final class NotifyeLiveListener: NSObject, URLSessionDataDelegate {
    static let shared = NotifyeLiveListener()

    private static let topicKey = "notifye_listener_topic"
    private static let partnerKey = "notifye_listener_partner"
    private static let lastIdKey = "notifye_listener_last_id"

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var backoff: TimeInterval = 2
    private var running = false
    private var player: AVAudioPlayer?
    private let queue = DispatchQueue(label: "notifye.listener")

    private var topic: String {
        let t = UserDefaults.standard.string(forKey: Self.topicKey) ?? ""
        return t.range(of: "^notifye-[a-z0-9]{24}$", options: .regularExpression) != nil ? t : ""
    }

    // MARK: Lifecycle

    func configure(topic: String, partnerName: String) {
        UserDefaults.standard.set(topic, forKey: Self.topicKey)
        UserDefaults.standard.set(partnerName, forKey: Self.partnerKey)
        start()
    }

    func clear() {
        UserDefaults.standard.removeObject(forKey: Self.topicKey)
        stop()
    }

    /// Called at launch and when the app is configured; no-op if not paired.
    func start() {
        queue.async {
            guard !self.topic.isEmpty, !self.running else { return }
            self.running = true
            self.backoff = 2
            self.connect()
        }
        DispatchQueue.main.async {
            if UIApplication.shared.applicationState != .active { self.startKeepAlive() }
        }
    }

    /// Leaving the screen: keep the app running with the silent sound so taps arrive instantly.
    /// Started while still in the foreground, where iOS reliably allows audio to begin.
    func appWillResignActive() {
        guard !topic.isEmpty else { return }
        DispatchQueue.main.async { self.startKeepAlive() }
    }

    func stop() {
        queue.async {
            self.running = false
            self.task?.cancel()
            self.task = nil
        }
        DispatchQueue.main.async { self.stopKeepAlive() }
    }

    /// The app came back on screen: make sure the connection and keep-alive are healthy.
    func appBecameActive() {
        // On screen the app is awake anyway; pause the silent sound to save battery.
        DispatchQueue.main.async {
            self.player?.pause()
            self.stopWatchdog()
            self.endBgTask()
        }
        if topic.isEmpty { return }
        start()
        queue.async {
            // A connection that survived a long suspension may be dead; reconnect right away.
            if self.running, self.task?.state != .running { self.connect() }
        }
    }

    // MARK: Streaming connection

    private func connect() {
        guard running, !topic.isEmpty else { return }
        task?.cancel()
        buffer.removeAll()
        let lastId = UserDefaults.standard.string(forKey: Self.lastIdKey) ?? ""
        var urlString = "https://ntfy.sh/\(topic)/json"
        if !lastId.isEmpty { urlString += "?since=\(lastId)" }
        guard let url = URL(string: urlString) else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 90 // the relay sends a keepalive about every 45 s
        req.setValue("Notifye-iOS", forHTTPHeaderField: "User-Agent")
        if session == nil {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 90
            config.timeoutIntervalForResource = 60 * 60 * 24
            config.waitsForConnectivity = true
            session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        }
        task = session?.dataTask(with: req)
        task?.resume()
    }

    private func scheduleReconnect() {
        guard running else { return }
        let delay = backoff
        backoff = min(backoff * 2, 60)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        queue.async {
            self.backoff = 2
            self.buffer.append(data)
            while let nl = self.buffer.firstIndex(of: 0x0A) {
                let line = self.buffer.subdata(in: self.buffer.startIndex..<nl)
                self.buffer.removeSubrange(self.buffer.startIndex...nl)
                self.handle(line: line)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        queue.async {
            guard task === self.task else { return }
            self.scheduleReconnect()
        }
    }

    private func handle(line: Data) {
        guard
            let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            obj["event"] as? String == "message"
        else { return }
        if let id = obj["id"] as? String { UserDefaults.standard.set(id, forKey: Self.lastIdKey) }
        let time = (obj["time"] as? Double) ?? Date().timeIntervalSince1970
        if Date().timeIntervalSince1970 - time > 600 { return } // stale replay after long offline
        let title = (obj["title"] as? String) ?? "Notifye"
        let body = (obj["message"] as? String) ?? "Your partner wants your attention"
        let urgent = ((obj["priority"] as? Int) ?? 3) >= 5
        DispatchQueue.main.async {
            // On screen, the in-app banner + chime already show the tap.
            guard UIApplication.shared.applicationState != .active else { return }
            NotifyeLiveListener.notify(title: urgent ? "⚠️ \(title)" : title, body: body)
        }
    }

    static func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if #available(iOS 15.0, *) { content.interruptionLevel = .timeSensitive }
        let req = UNNotificationRequest(identifier: "notifye-live-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
        // Explicit buzz: the notification sound alone doesn't vibrate when the phone is on silent
        // (unless "Play Haptics in Silent Mode" is on).
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        NotifyeBackgroundCheck.markSeen() // the background check must not repeat this tap
    }

    // MARK: Background keep-alive (silent audio)
    //
    // iOS keeps Notifye running in the background only while its (silent) sound is playing. Anything
    // that stops the sound (a call, Siri, an alarm, a video in another app, headphones unplugged, the
    // audio system restarting) lets iOS suspend the app and later kill it for memory. The old code
    // only restarted on "interruption ended", which iOS often never sends, so the app died after a
    // while. Now: every known stop is handled, and a watchdog restarts the sound if it stopped anyway.

    private var observersAdded = false
    private var watchdog: Timer?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    private func activateSession() {
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, options: [.mixWithOthers])
        try? audio.setActive(true)
    }

    private func startKeepAlive() {
        guard !topic.isEmpty else { return }
        activateSession()
        if player == nil {
            player = try? AVAudioPlayer(data: Self.silentWav())
            player?.numberOfLoops = -1
            player?.volume = 0.01 // the samples are silent; a non-zero volume keeps the stream "live"
            player?.prepareToPlay()
        }
        if player?.isPlaying != true { player?.play() }
        addObserversOnce()
        startWatchdog()
    }

    private func stopKeepAlive() {
        player?.stop()
        stopWatchdog()
    }

    private func addObserversOnce() {
        guard !observersAdded else { return }
        observersAdded = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(audioInterrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(mediaServicesReset), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        nc.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
    }

    private var inBackground: Bool { UIApplication.shared.applicationState != .active }

    /// Restarts the sound if it stopped, and the connection if it dropped (background only).
    private func restartIfNeeded() {
        guard !topic.isEmpty, inBackground else { return }
        if player?.isPlaying != true {
            activateSession()
            player?.play()
        }
        queue.async {
            if self.running, self.task == nil || self.task?.state == .completed || self.task?.state == .canceling {
                self.connect()
            }
        }
    }

    private func startWatchdog() {
        guard watchdog == nil else { return }
        let t = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.restartIfNeeded() }
        t.tolerance = 5 // lets iOS batch the wake-ups (battery)
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
    }

    private func stopWatchdog() {
        watchdog?.invalidate()
        watchdog = nil
    }

    /// While interrupted the app gets ~30 s of grace (background task) to win the sound back.
    private func retryAfterInterruption() {
        if bgTask == .invalid {
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "notifye-audio-retry") { [weak self] in
                self?.endBgTask()
            }
        }
        for delay in [0.5, 2.0, 5.0, 10.0, 20.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.restartIfNeeded()
                if self.player?.isPlaying == true || delay == 20.0 { self.endBgTask() }
            }
        }
    }

    private func endBgTask() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    /// Calls, Siri, alarms, other apps' audio: try to restart right away and keep retrying,
    /// whether or not iOS reports that the interruption ended.
    @objc private func audioInterrupted(_ note: Notification) {
        DispatchQueue.main.async { self.retryAfterInterruption() }
    }

    /// The audio system restarted: all players are dead and must be recreated.
    @objc private func mediaServicesReset() {
        DispatchQueue.main.async {
            self.player = nil
            if self.inBackground { self.startKeepAlive() }
        }
    }

    /// Headphones / Bluetooth disconnected can pause playback.
    @objc private func routeChanged() {
        DispatchQueue.main.async { self.restartIfNeeded() }
    }

    /// 10 seconds of 8 kHz mono 16-bit silence as a WAV file (longer loop = fewer wake-ups).
    private static func silentWav() -> Data {
        let sampleRate: UInt32 = 8000
        let samples = Int(sampleRate) * 10
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + samples * 2))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(samples * 2))
        d.append(Data(count: samples * 2))
        return d
    }
}

/// JS bridge, same name and methods as the Android plugin (src/utils/backgroundListener.ts).
@objc(NotifyeListenerPlugin)
public class NotifyeListenerPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "NotifyeListenerPlugin"
    public let jsName = "NotifyeListener"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "start", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openBatterySettings", returnType: CAPPluginReturnPromise),
    ]

    @objc func start(_ call: CAPPluginCall) {
        let topic = call.getString("topic") ?? ""
        guard topic.range(of: "^notifye-[a-z0-9]{24}$", options: .regularExpression) != nil else {
            call.reject("Invalid topic")
            return
        }
        NotifyeLiveListener.shared.configure(topic: topic, partnerName: call.getString("partnerName") ?? "")
        call.resolve()
    }

    @objc func stop(_ call: CAPPluginCall) {
        NotifyeLiveListener.shared.clear()
        call.resolve()
    }

    @objc func openBatterySettings(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        }
        call.resolve()
    }
}
