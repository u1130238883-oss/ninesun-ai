import AVFoundation
import UIKit
import UserNotifications

/// 回答寫到一半時使用者切到別的 App 或鎖螢幕：透過背景音訊保持執行並把完整回答寫完，寫完後送出單一通知（不顯示系統進度彈窗）。
final class BackgroundWork {
    private static let replyNotificationID = "ninesun.reply.done"
    private static let silence = SilentAudio()
    private static var current: BackgroundWork?

    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var ended = false

    /// App 啟動時註冊前景／背景狀態監聽
    static func setUp() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            LocalBrain.shared.setRunState(.inactive)
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            LocalBrain.shared.setRunState(.background)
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

    /// 寫完了（任何執行緒）
    func end() {
        let finish = {
            guard !self.ended else { return }
            self.ended = true
            self.endBackgroundTime()
            if BackgroundWork.current === self {
                BackgroundWork.current = nil
                BackgroundWork.silence.stop()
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
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    /// 只有在背景完成時才發一則完成通知，不在前景打擾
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
            center.add(UNNotificationRequest(identifier: replyNotificationID, content: c, trigger: nil))
        }
        if Thread.isMainThread { post() } else { DispatchQueue.main.async(execute: post) }
    }
}

/// 無聲的音訊（循環播一秒的靜音，讓系統允許背景持續運算直到答完）
final class SilentAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private var running = false

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, self.running,
                  let info = note.userInfo,
                  let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            try? AVAudioSession.sharedInstance().setActive(true)
            if !self.engine.isRunning { try? self.engine.start() }
            if !self.player.isPlaying { self.player.play() }
        }
    }

    func start() {
        guard !running, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100) else { return }
        buffer.frameLength = buffer.frameCapacity
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            try engine.start()
        } catch { return }
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        player.play()
        running = true
    }

    func stop() {
        guard running else { return }
        running = false
        player.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
