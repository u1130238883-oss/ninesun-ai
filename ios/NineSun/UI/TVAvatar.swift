import SwiftUI

/// Amy 的形象：一台會眨眼的復古 CRT 電視（原創角色；閒置不跑高頻計時器、無 GeometryReader 與掃描線子視圖堆疊）。
struct TVAvatar: View, Equatable {
    enum Mood { case idle, thinking, talking }
    var mood: Mood = .idle
    var size: CGFloat = 56

    var body: some View {
        let s = size
        let sw = s * 0.7
        let sh = s * 0.54
        ZStack {
            // 天線
            Path { p in
                p.move(to: CGPoint(x: s * 0.42, y: s * 0.18))
                p.addLine(to: CGPoint(x: s * 0.26, y: 0))
                p.move(to: CGPoint(x: s * 0.58, y: s * 0.18))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.02))
            }
            .stroke(Theme.paper, style: StrokeStyle(lineWidth: s * 0.04, lineCap: .round))
            Circle().fill(Theme.neonPink).frame(width: s * 0.1).position(x: s * 0.78, y: s * 0.03)

            // 機身
            RoundedRectangle(cornerRadius: s * 0.12)
                .fill(Theme.hazard)
                .frame(width: s, height: s * 0.78)
                .position(x: s / 2, y: s * 0.58)
            RoundedRectangle(cornerRadius: s * 0.12)
                .stroke(Theme.ink, lineWidth: s * 0.05)
                .frame(width: s, height: s * 0.78)
                .position(x: s / 2, y: s * 0.58)

            // 螢幕底色
            RoundedRectangle(cornerRadius: s * 0.1)
                .fill(Theme.ink)
                .frame(width: sw, height: sh)
                .position(x: s * 0.42, y: s * 0.58)

            // 螢幕表情（閒置僅偶爾眨眼，思考／說話時順暢動畫，進背景自動停止）
            TimelineView(.periodic(from: .now, by: mood == .idle ? 0.5 : 0.14)) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                let step = Int(t / (mood == .idle ? 0.5 : 0.14))
                let blink = mood == .idle ? (step % 8 == 0) : (step % 28 == 0)
                screenFace(w: sw, h: sh, phase: CGFloat(step), blink: blink)
            }
            .frame(width: sw, height: sh)
            .clipShape(RoundedRectangle(cornerRadius: s * 0.1))
            .position(x: s * 0.42, y: s * 0.58)

            // 旋鈕
            Circle().fill(Theme.ink).frame(width: s * 0.1).position(x: s * 0.88, y: s * 0.46)
            Circle().fill(Theme.ink).frame(width: s * 0.1).position(x: s * 0.88, y: s * 0.66)
        }
        .frame(width: s, height: s)
    }

    private func screenFace(w: CGFloat, h: CGFloat, phase: CGFloat, blink: Bool) -> some View {
        ZStack {
            Canvas { ctx, sz in
                var y: CGFloat = 1
                while y < sz.height {
                    ctx.fill(Path(CGRect(x: 0, y: y, width: sz.width, height: 1)), with: .color(Theme.signal.opacity(0.08)))
                    y += 3
                }
            }
            let eyeH = blink ? h * 0.05 : (mood == .thinking ? h * 0.14 : h * 0.3)
            HStack(spacing: w * 0.18) {
                Capsule().fill(Theme.signal).frame(width: w * 0.14, height: eyeH)
                Capsule().fill(Theme.signal).frame(width: w * 0.14, height: eyeH)
            }
            .shadow(color: Theme.signal, radius: 4)
            .offset(y: mood == .thinking ? -h * 0.08 : -h * 0.05)

            if mood == .talking {
                Capsule().fill(Theme.signal)
                    .frame(width: w * 0.22, height: h * (0.06 + 0.08 * abs(sin(phase * 0.9))))
                    .offset(y: h * 0.25)
            } else if mood == .thinking {
                HStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { i in
                        Circle().fill(Theme.signal.opacity(Int(phase / 2) % 3 == i ? 1 : 0.3))
                            .frame(width: w * 0.07)
                    }
                }
                .offset(y: h * 0.25)
            }
        }
        .frame(width: w, height: h)
    }
}
