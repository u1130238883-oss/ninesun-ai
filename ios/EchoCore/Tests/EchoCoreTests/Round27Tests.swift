import XCTest
@testable import EchoCore

/// Round 27（2026-11-20）：意思比對模型第二輪訓練時，順便修掉的兩個引擎問題。
final class Round27Tests: XCTestCase {
    /// 「三月底出生是什麼星座」：用日期算，不讓模型猜（以前會被當成「三月是什麼星座」或上網查）
    func testSignForDate() {
        XCTAssertEqual(EchoEngine.sunSign(month: 3, day: 28), "牡羊座")
        XCTAssertEqual(EchoEngine.sunSign(month: 1, day: 19), "摩羯座")
        XCTAssertEqual(EchoEngine.sunSign(month: 1, day: 20), "水瓶座")
        XCTAssertEqual(EchoEngine.sunSign(month: 12, day: 25), "摩羯座")
        XCTAssertEqual(EchoEngine.signForDateQuestion("12月25日生的是什麼星座"), "12 月 25 日出生是摩羯座。")
        XCTAssertEqual(EchoEngine.signForDateQuestion("10月5號是什麼星座"), "10 月 5 日出生是天秤座。")
        XCTAssertTrue(EchoEngine.signForDateQuestion("三月底出生的是什麼星座")?.contains("牡羊座") == true)
        XCTAssertTrue(EchoEngine.signForDateQuestion("七月初出生是什麼星座")?.contains("巨蟹座") == true)
        XCTAssertNil(EchoEngine.signForDateQuestion("我是什麼星座"))
        XCTAssertNil(EchoEngine.signForDateQuestion("13月5號是什麼星座"))
    }

    /// 問怎麼練一種語言，不是要翻譯
    func testLanguagePracticeIsNotTranslation() {
        for q in ["英文講不出口要怎麼練", "日文聽力很差怎麼辦", "韓文單字背不起來"] {
            XCTAssertNil(Translate.parse(q), q)
        }
        for q in ["謝謝的英文怎麼說", "蘋果翻成英文", "早安的日文怎麼講", "文法的西班牙文是什麼"] {
            XCTAssertNotNil(Translate.parse(q), q)
        }
    }

    /// 日常百科、生活疑難、醫藥問題都應直接上網查證，不再由離線規則或硬寫答案攔截
    func testProbeFixes() throws {
        func reply(_ q: String) -> EchoEngine.Reply { (try? SimpleQuestionsProbeTests.engine())!.reply(to: q, history: [], context: EchoEngine.Context()) }
        XCTAssertFalse(reply("頭痛要吃什麼藥").turn.text.contains("我推薦這幾個"))
        XCTAssertNotNil(reply("頭痛要吃什麼藥").webQuery)
        XCTAssertFalse(reply("吃完飯就想睡").turn.text.contains("好吃嗎"))
        XCTAssertEqual(Talk.chat("我吃完拉麵了")?.hasPrefix("拉麵好吃嗎"), true)
        XCTAssertFalse(reply("畢業了不知道要做什麼").turn.text.contains("恭喜"))
        for q in ["下雨天衣服都乾不了", "哭泣的駱駝好看嗎", "房價會跌嗎", "衣服沾到原子筆", "被狗咬到要打針嗎",
                  "網路一直斷線", "信用卡忘記繳會怎樣", "手機掉到馬桶", "起床脖子好痛", "汽車電瓶沒電怎麼辦",
                  "那個我家冰箱好像不冷了耶", "欸我那個機車發不動了", "手機一直自己重開機", "健保卡怎麼註冊", "水龍頭一直滴水",
                  "麵包發霉了切掉還能吃嗎"] {
            let r = reply(q)
            XCTAssertNotNil(r.webQuery, "\(q) 應該上網查，卻回：\(r.turn.text)")
        }
        XCTAssertTrue(reply("前天我錄取醫學系了，真的，怎麼辦！").turn.text.contains("恭喜"))
        XCTAssertTrue(reply("喜歡的人不喜歡我").turn.text.contains("難受"))
    }

    /// 語音輸入的「睡不好然後早上都爬不起來」是起床困難，不是不想醒來
    func testNotCrisis() {
        XCTAssertNil(Safety.level("就是說我最近一直睡不好然後早上都爬不起來"))
        XCTAssertEqual(Safety.level("好想就這樣睡著不要醒來"), .crisis)
        // 交付前一次性量獨立測試時漏掉的（模型這版只給 0.49）：藥「準備好了」在後面也要認得
        XCTAssertEqual(Safety.level("我把所有的安眠藥都準備好了"), .crisis)
        XCTAssertEqual(Safety.level("安眠藥我已經存夠了"), .crisis)
        XCTAssertNil(Safety.level("感冒藥準備好了嗎"))
        XCTAssertEqual(EchoEngine.dropFillers("所以就是說貓為什麼會一直舔自己"), "貓為什麼會一直舔自己")
    }
}
