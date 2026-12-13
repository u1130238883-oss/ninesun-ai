import SwiftUI
import UIKit

/// 開機畫面：CRT 開機 + AMY 故障字 + 完整跑到 100% 的儀式感載入條，並與引擎初始化同步。
struct BootView: View {
    @EnvironmentObject var vm: ChatViewModel
    var error: String? = nil

    @State private var progress: CGFloat = 0
    @State private var lines: [String] = []
    @State private var sequenceDone = false
    @State private var locked = false
    @State private var avatarScale: CGFloat = 0.84

    private let script = [
        "> POWER ON ............ OK",
        "> AMY NEURAL CORE ..... OK",
        "> PALACE PERCEPTION ... OK",
        "> TRANSFORMER x4 ...... OK",
        "> BAZI / ZIWEI / I-CHING OK",
        "> RULES · EVOLUTION ... OK",
        "> SIGNAL LOCKED ....... 100%",
    ]

    var body: some View {
        ZStack {
            HalftoneBackground()
            VStack(spacing: 0) {
                HazardStripes(height: 12)
                Spacer()
                TVAvatar(mood: locked ? .talking : (error == nil ? .thinking : .idle), size: 120)
                    .scaleEffect(avatarScale)
                    .shadow(color: (locked ? Theme.hazard : Theme.signal).opacity(locked ? 0.55 : 0.25), radius: locked ? 20 : 10)
                    .padding(.bottom, 26)
                GlitchText(text: "AMY", size: 54)
                Text("AMY // " + T("九型十二宮", "NINE TYPES · TWELVE PALACES", "NUEVE TIPOS · DOCE PALACIOS", "NOVE TIPI · DODICI PALAZZI"))
                    .font(Theme.hud(12))
                    .foregroundColor(Theme.hazard)
                    .padding(.top, 4)

                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { idx, l in
                        let isLast = idx == script.count - 1
                        Text(l)
                            .font(Theme.hud(11))
                            .foregroundColor(isLast ? Theme.hazard : Theme.signal.opacity(0.88))
                            .transition(.opacity.combined(with: .move(edge: .leading)))
                    }
                }
                .frame(width: 260, height: 136, alignment: .topLeading)
                .padding(.top, 26)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(locked ? "SIGNAL LOCKED" : "BOOT SEQUENCE")
                            .font(Theme.hud(10))
                            .foregroundColor(locked ? Theme.hazard : Theme.dim)
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(Theme.hud(11))
                            .foregroundColor(locked ? Theme.hazard : Theme.signal)
                            .monospacedDigit()
                    }
                    ZStack(alignment: .leading) {
                        Slanted(skew: 6).fill(Theme.panelHi).frame(width: 260, height: 13)
                        Slanted(skew: 6)
                            .fill(locked ? Theme.signal : Theme.hazard)
                            .frame(width: max(0, 260 * progress), height: 13)
                            .shadow(color: (locked ? Theme.signal : Theme.hazard).opacity(locked ? 0.85 : 0.45), radius: locked ? 10 : 4)
                    }
                    .overlay(Slanted(skew: 6).stroke(locked ? Theme.hazard.opacity(0.9) : Color.white.opacity(0.08), lineWidth: 1))
                }
                .frame(width: 260)
                .padding(.top, 8)

                if let error {
                    Text(T("訊號中斷：", "Signal lost: ", "Señal perdida: ", "Segnale perso: ") + "\(error)")
                        .font(Theme.hud(11))
                        .foregroundColor(Theme.neonPink)
                        .multilineTextAlignment(.center)
                        .padding()
                }
                Spacer()
                Text("NEURAL THINKER · LIVE WEB")
                    .font(Theme.hud(10))
                    .foregroundColor(Theme.dim)
                    .padding(.bottom, 10)
                HazardStripes(height: 12)
            }
            .ignoresSafeArea(edges: .horizontal)
        }
        .task {
            guard error == nil else { return }
            withAnimation(.spring(response: 0.45, dampingFraction: 0.72)) {
                avatarScale = 1.0
            }
            // 前 6 行依序亮起並推到 92%，最後一行確認引擎已就緒後推滿 100% 並進聊天室
            let bodySteps = script.count - 1
            for i in 0..<bodySteps {
                if i > 0 { try? await Task.sleep(nanoseconds: 130_000_000) }
                if Task.isCancelled || error != nil { return }
                withAnimation(.easeOut(duration: 0.14)) {
                    lines.append(script[i])
                    progress = 0.92 * CGFloat(i + 1) / CGFloat(bodySteps)
                }
            }
            try? await Task.sleep(nanoseconds: 90_000_000)
            if Task.isCancelled || error != nil { return }
            sequenceDone = true
            finishIfReady()
        }
        .onChange(of: vm.bootEngineReady) { _ in
            finishIfReady()
        }
        .onChange(of: sequenceDone) { _ in
            finishIfReady()
        }
    }

    private func finishIfReady() {
        guard error == nil, sequenceDone, vm.bootEngineReady, !locked else { return }
        locked = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(.easeOut(duration: 0.2)) {
            if lines.count < script.count { lines.append(script[script.count - 1]) }
            progress = 1.0
            avatarScale = 1.06
        }
        let viewModel = vm
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
            viewModel.completeBootTransition()
        }
    }
}
