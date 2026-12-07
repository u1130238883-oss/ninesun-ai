import AVFoundation
import UIKit
import UserNotifications

/// 回答寫到一半時使用者切到別的 App 或鎖螢幕：透過背景音訊保持執行並把完整回答寫完，寫完後送出單一通知（不顯示系統進度彈窗）。
final class BackgroundWork {
    private static let replyNotificationID = "ninesun.reply.done"
    private static let silence = SilentAudio()
    private static let notificationDelegate = NotificationDelegate()
    private static var current: BackgroundWork?

    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var ended = false

    private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
        func userNotificationCenter(_ center: UNUserNotificationCenter,
                                    willPresent notification: UNNotification,
                                    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
            // 只在背景／鎖螢幕提醒，不在前景彈橫幅打擾
            if UIApplication.shared.applicationState == .active {
                completionHandler([])
            } else {
                completionHandler([.banner, .sound, .list])
            }
        }
    }

    /// App 啟動時註冊前景／背景狀態監聽與通知權限
    static func setUp() {
        UNUserNotificationCenter.current().delegate = notificationDelegate
        requestNotificationPermissionIfNeeded()
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            LocalBrain.shared.setRunState(.inactive)
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            LocalBrain.shared.setRunState(.background)
            if current != nil { silence.ensurePlaying() }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            LocalBrain.shared.setRunState(.active)
        }
        LocalBrain.shared.setRunState(UIApplication.shared.applicationState == .active ? .active : .background)
    }

    /// 開始寫一則回答（先掛上新的再結束舊的，避免切換期間靜音音訊中斷）
    static func start() -> BackgroundWork {
        let w = BackgroundWork()
        let setup = {
            let prev = current
            current = w
            w.taskID = UIApplication.shared.beginBackgroundTask(withName: "NineSun answer") { [weak w] in
                w?.endBackgroundTime()
            }
            silence.start()
            requestNotificationPermissionIfNeeded()
            prev?.end()
        }
        if Thread.isMainThread { setup() } else { DispatchQueue.main.async(execute: setup) }
        return w
    }

    /// 寫完了（任何執行緒）；在背景時延遲 1.5 秒再關閉保活，確保通知與存檔已完整送達系統
    func end() {
        let finish = {
            guard !self.ended else { return }
            self.ended = true
            let teardown = {
                self.endBackgroundTime()
                if BackgroundWork.current === self {
                    BackgroundWork.current = nil
                    BackgroundWork.silence.stop()
                }
            }
            if UIApplication.shared.applicationState == .active || BackgroundWork.current !== self {
                teardown()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: teardown)
            }
        }
        if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
    }

    private func endBackgroundTime() {
        if taskID != .invalid {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
    }

    static func requestNotificationPermissionIfNeeded() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }
    }

    /// 只有在背景或鎖螢幕完成時才發一則完成通知，不在前景打擾
    static func notifyReplyReady(_ text: String) {
        let post = {
            guard UIApplication.shared.applicationState != .active else { return }
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [replyNotificationID])
            center.removeDeliveredNotifications(withIdentifiers: [replyNotificationID])

            let c = UNMutableNotificationContent()
            switch UILang.current {
            case .en: c.title = "NineSun finished replying"
            case .es: c.title = "NineSun terminó de responder"
            case .it: c.title = "NineSun ha finito di rispondere"
            case .zh: c.title = "NineSun 已完成回答"
            }
            let flat = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if flat.isEmpty {
                c.body = UILang.current == .zh ? "點開查看完整回覆" : "Tap to view reply"
            } else {
                c.body = flat.count > 80 ? String(flat.prefix(80)) + "…" : flat
            }
            c.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.2, repeats: false)
            center.add(UNNotificationRequest(identifier: replyNotificationID, content: c, trigger: trigger))
        }
        if Thread.isMainThread { post() } else { DispatchQueue.main.async(execute: post) }
    }
}

/// 無聲的音訊（使用 AVAudioPlayer 循環播放人耳聽不到的微弱背景 WAV，穩定保持 iOS 背景 CPU 持續運作直到答完，且不打斷音樂）
final class SilentAudio {
    private var player: AVAudioPlayer?
    private var running = false

    init() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, self.running,
                  let info = note.userInfo,
                  let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self.ensurePlaying()
        }
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            self.ensurePlaying()
        }
    }

    func start() {
        guard !running else { ensurePlaying(); return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let p = try AVAudioPlayer(data: Self.silentWavData)
            p.numberOfLoops = -1
            p.volume = 0.01
            p.prepareToPlay()
            if p.play() {
                player = p
                running = true
            }
        } catch {
            return
        }
    }

    func ensurePlaying() {
        guard running else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        if let p = player, !p.isPlaying {
            p.play()
        }
    }

    func stop() {
        guard running else { return }
        running = false
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 1 秒 8000Hz 16-bit 單聲道 WAV（振幅 ±1 / 32767，人耳完全聽不到，但 CoreAudio 會維持有效音訊流）
    private static let silentWavData: Data = {
        let sampleRate: UInt32 = 8000
        let numSamples: UInt32 = 8000
        let dataSize: UInt32 = numSamples * 2
        let chunkSize: UInt32 = 36 + dataSize
        var d = Data(capacity: Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        d.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))       // PCM subchunk size
        appendLE(UInt16(1))        // PCM format
        appendLE(UInt16(1))        // Mono
        appendLE(sampleRate)
        appendLE(sampleRate * 2)   // ByteRate
        appendLE(UInt16(2))        // BlockAlign
        appendLE(UInt16(16))       // BitsPerSample
        d.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        for i in 0..<Int(numSamples) {
            let sample: Int16 = (i & 1) == 0 ? 1 : -1
            appendLE(sample)
        }
        return d
    }()
}
