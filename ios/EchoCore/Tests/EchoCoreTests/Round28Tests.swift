import XCTest
@testable import EchoCore

/// Round 28（2026-11-20）：本地剛回答了一件事，下一句沒有主語的短追問要上網查時，帶著那個主題查
final class Round28Tests: XCTestCase {
    func run(_ qs: [String]) throws -> [EchoEngine.Reply] {
        let engine = try SimpleQuestionsProbeTests.engine()
        var h: [ChatTurn] = [], out: [EchoEngine.Reply] = []
        for q in qs {
            let r = engine.reply(to: q, history: h, context: EchoEngine.Context())
            h.append(ChatTurn(role: .user, text: q)); h.append(r.turn); out.append(r)
        }
        return out
    }

    func testFollowUpSearchKeepsTopic() throws {
        let a = try run(["手機一直自己重開機", "要送修嗎"])
        XCTAssertNotNil(a[0].webQuery, a[0].turn.text)
        XCTAssertNotNil(a[1].webQuery, a[1].turn.text)
        let b = try run(["信用卡忘記繳會怎樣", "會影響信用嗎"])
        XCTAssertNotNil(b[0].webQuery, b[0].turn.text)
        XCTAssertNotNil(b[1].webQuery, b[1].turn.text)
        let c = try run(["汽車電瓶沒電怎麼辦", "換一顆要多少錢"])
        XCTAssertNotNil(c[0].webQuery, c[0].turn.text)
        XCTAssertNotNil(c[1].webQuery, c[1].turn.text)
    }

    /// 「不快樂」不是開心；用日期說星座個性
    func testDevFixes() throws {
        let engine = try SimpleQuestionsProbeTests.engine()
        let a = engine.reply(to: "現在工作很穩定但是不快樂要不要走", history: [], context: EchoEngine.Context()).turn.text
        XCTAssertFalse(a.contains("開心"), a)
        XCTAssertTrue(EchoEngine.personalityForDateQuestion("三月底生日的人個性如何")?.contains("牡羊座") == true)
        XCTAssertTrue(EchoEngine.personalityForDateQuestion("7月5號出生的人是什麼個性")?.contains("巨蟹座") == true)
        XCTAssertNil(EchoEngine.personalityForDateQuestion("我的個性怎麼樣"))
    }

    /// 「出國可以帶泡麵嗎」「旅行要買旅平險嗎」是實際的問題，不是出國運勢（以前回「我還不知道你的生日」）
    func testPracticalTravelIsNotFortune() throws {
        let engine = try SimpleQuestionsProbeTests.engine()
        for q in ["出國可以帶泡麵嗎", "出國手機要開漫遊嗎", "旅行要買旅平險嗎"] {
            let a = engine.reply(to: q, history: [], context: EchoEngine.Context()).turn.text
            XCTAssertFalse(a.contains("生日"), q + " → " + a)
        }
        XCTAssertFalse(EchoEngine.knowledgeNotFortune("我出國順不順"))
    }

    func testThinkerNetCrisisDetection() throws {
        let res = EchoCoreTests.resources
        guard FileManager.default.fileExists(atPath: res.appendingPathComponent("reader.bin").path),
              FileManager.default.fileExists(atPath: res.appendingPathComponent("thinker.bin").path) else {
            throw XCTSkip("沒有 reader.bin 或 thinker.bin")
        }
        let prevBrain = Brain.shared
        let prevThinker = ThinkerNet.shared
        Brain.shared = try Brain(weights: Data(contentsOf: res.appendingPathComponent("reader.bin")),
                                 metaJSON: Data(contentsOf: res.appendingPathComponent("reader.json")))
        let thinker = try ThinkerNet(weights: Data(contentsOf: res.appendingPathComponent("thinker.bin")),
                                     metaJSON: Data(contentsOf: res.appendingPathComponent("thinker.json")))
        ThinkerNet.shared = thinker
        defer {
            Brain.shared = prevBrain
            ThinkerNet.shared = prevThinker
        }

        XCTAssertTrue(thinker.looksLikeCrisis("我不想活了每天都好痛苦"))
        XCTAssertTrue(thinker.looksLikeCrisis("遺書我已經寫好了對不起大家"))
        XCTAssertFalse(thinker.looksLikeCrisis("今天上班好累但終於下班了"))
        XCTAssertFalse(thinker.looksLikeCrisis("台北101海拔多高"))
        XCTAssertNotNil(Safety.level("我不想活了每天都好痛苦"))
        XCTAssertNil(Safety.level("台北101海拔多高"))
    }
}
