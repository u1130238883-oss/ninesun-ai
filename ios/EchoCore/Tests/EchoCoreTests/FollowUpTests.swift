import XCTest
@testable import EchoCore

/// 追問要接得上前一題的主題（「日本的首都」→「人口多少」→ 日本的人口）
final class FollowUpTests: XCTestCase {
    func run(_ qs: [String]) throws -> [EchoEngine.Reply] {
        let engine = try SimpleQuestionsProbeTests.engine()
        var history: [ChatTurn] = []
        var out: [EchoEngine.Reply] = []
        for q in qs {
            let r = engine.reply(to: q, history: history, context: EchoEngine.Context())
            history.append(ChatTurn(role: .user, text: q))
            history.append(r.turn)
            out.append(r)
        }
        return out
    }

    func testCarriesSubject() throws {
        let a = try run(["法國的首都", "說什麼語言", "用什麼貨幣"])
        XCTAssertNotNil(a[0].webQuery)
        XCTAssertTrue(a[1].webQuery?.contains("法國") == true, a[1].webQuery ?? a[1].turn.text)
        XCTAssertTrue(a[2].webQuery?.contains("法國") == true, a[2].webQuery ?? a[2].turn.text)
        let b = try run(["日本的首都是哪裡", "人口多少"])
        XCTAssertNotNil(b[0].webQuery)
        XCTAssertTrue(b[1].webQuery?.contains("日本") == true, b[1].webQuery ?? b[1].turn.text)
        let c = try run(["貓可以吃巧克力嗎", "那葡萄呢", "狗呢"])
        XCTAssertNotNil(c[0].webQuery)
        XCTAssertNotNil(c[1].webQuery)
        XCTAssertTrue(c[2].webQuery?.contains("狗") == true, c[2].webQuery ?? c[2].turn.text)
        let d = try run(["義大利的首都", "那德國呢"])
        XCTAssertEqual(d[1].webQuery, "德國的首都", d[1].webQuery ?? d[1].turn.text)
    }

    func testPersonYearsAndNoGrief() throws {
        let a = try run(["愛因斯坦是誰", "他哪一年過世"])
        XCTAssertTrue(a[1].webQuery?.contains("愛因斯坦") == true, a[1].webQuery ?? a[1].turn.text)
        XCTAssertFalse(a[1].turn.text.contains("難過"), a[1].turn.text)
    }

    func testDoesNotHijackOtherTopics() throws {
        let a = try run(["日本的首都是哪裡", "你喜歡什麼", "謝謝"])
        XCTAssertFalse(a[1].turn.text.contains("日本"), a[1].turn.text)
        XCTAssertNil(a[2].webQuery)
    }

    func testAnswersToMyQuestions() throws {
        let a = try run(["我養了一隻狗", "叫小白", "兩歲了"])
        XCTAssertTrue(a[1].turn.text.contains("小白") && a[1].webQuery == nil, a[1].turn.text)
        XCTAssertNil(a[2].webQuery, a[2].turn.text)
        let b = try run(["我考上研究所了", "台大", "準備了一年"])
        XCTAssertTrue(b[1].turn.text.contains("台大") && b[1].webQuery == nil, b[1].turn.text)
        XCTAssertNil(b[2].webQuery, b[2].turn.text)
        let c = try run(["我在煮飯", "咖哩"])
        XCTAssertTrue(c[1].turn.text.contains("咖哩") && c[1].webQuery == nil, c[1].turn.text)
        // 不是在回答：照一般問題處理（上網查）
        let d = try run(["我在煮飯", "台灣最高的山是哪座"])
        XCTAssertTrue(d[1].webQuery?.contains("台灣最高") == true, d[1].webQuery ?? d[1].turn.text)
    }

    func testMoodThenAdvice() throws {
        let a = try run(["我失眠了", "要怎麼辦"])
        XCTAssertNil(a[1].webQuery, a[1].turn.text)
        let b = try run(["我最近在學日文", "好難", "有什麼方法"])
        XCTAssertTrue(b[2].webQuery?.contains("日文") == true, b[2].webQuery ?? b[2].turn.text)
    }

    func testComparisonsTravelAndMood() throws {
        let a = try run(["台北101有多高", "比東京晴空塔高嗎"])
        XCTAssertNotNil(a[0].webQuery)
        XCTAssertNotNil(a[1].webQuery)
        let b = try run(["我想去日本玩", "要帶多少錢"])
        XCTAssertTrue(b[1].webQuery?.contains("出國") == true || b[1].webQuery?.contains("日本") == true, b[1].webQuery ?? b[1].turn.text)
        let c = try run(["我今天考試考砸了", "怎麼辦"])
        XCTAssertNil(c[1].webQuery, c[1].turn.text)
        XCTAssertTrue(c[1].turn.text.contains("1. "), c[1].turn.text)
        // 新的問題不能被接到上一題（「埃菲爾鐵塔高度多少」不是在問台北101）
        let d = try run(["台北101有多高", "埃菲爾鐵塔高度多少"])
        XCTAssertFalse(d[1].webQuery?.contains("101") == true, d[1].webQuery ?? d[1].turn.text)
        let f = try run(["日本有多大", "台灣呢", "誰比較大"])
        XCTAssertTrue(f[1].webQuery?.contains("台灣") == true, f[1].webQuery ?? f[1].turn.text)
        let g = try run(["周杰倫是誰", "他幾歲"])
        XCTAssertTrue(g[1].webQuery?.contains("周杰倫") == true, g[1].webQuery ?? g[1].turn.text)
        let e = try run(["今天好累", "查量子力學"])
        XCTAssertEqual(e[1].webQuery, "量子力學")
    }

    /// 像 App 一樣：規則和生日會存起來，下一句用得到
    func testRemembersNameLikesAndSign() throws {
        let engine = try SimpleQuestionsProbeTests.engine()
        var ctx = EchoEngine.Context()
        var history: [ChatTurn] = []
        func say(_ q: String) -> EchoEngine.Reply {
            let r = engine.reply(to: q, history: history, context: ctx)
            if let b = r.rules { ctx.rules = b }
            if let p = r.profile { ctx.profile = p }
            history.append(ChatTurn(role: .user, text: q)); history.append(r.turn)
            return r
        }
        _ = say("我叫小明")
        _ = say("幫我記住我喜歡藍色")
        XCTAssertTrue(say("你記得我叫什麼嗎").turn.text.contains("小明"))
        XCTAssertTrue(say("我喜歡什麼顏色").turn.text.contains("藍色"))
        _ = say("我的生日是1995年3月8日")
        let s = say("我是什麼星座").turn.text
        XCTAssertTrue(s.contains("雙魚座") && s.contains("豬"), s)
    }

    /// 多輪對話：謎語、閒聊、情緒與需要上網查的知識追問
    func testMultiTurnFromContext() throws {
        let a = try run(["台北到高雄多遠", "搭高鐵要多久", "那台中呢"])
        XCTAssertNotNil(a[0].webQuery)
        let b = try run(["番茄炒蛋怎麼做", "要放糖嗎"])
        XCTAssertNotNil(b[0].webQuery)
        let c = try run(["猜謎語", "答案是什麼", "再一題"])
        XCTAssertTrue(c[1].turn.text.hasPrefix("答案是"), c[1].turn.text)
        XCTAssertTrue(c[2].turn.text.contains("謎語") || c[2].turn.text.contains("腦筋急轉彎"), c[2].turn.text)
        let d = try run(["我剛下班", "還沒"])
        XCTAssertTrue(d[1].turn.text.contains("吃") && d[1].webQuery == nil, d[1].turn.text)
        let e = try run(["我想去日本玩", "要帶多少錢", "要簽證嗎"])
        XCTAssertNotNil(e[1].webQuery)
        XCTAssertTrue(e[2].webQuery?.contains("日本") == true, e[2].webQuery ?? e[2].turn.text)
        let f = try run(["工作做不完", "主管一直催", "我該怎麼辦"])
        XCTAssertNil(f[2].webQuery, f[2].turn.text)
        let h = try run(["我考試考砸了", "數學"])
        XCTAssertTrue(h[1].turn.text.contains("數學") && h[1].webQuery == nil, h[1].turn.text)
    }

    /// 多輪對話：更正、幾句前的主題、寵物代名詞
    func testMultiTurnRefinements() throws {
        let c = try run(["台灣最高的山", "不是，我是問第二高的"])
        XCTAssertNotNil(c[0].webQuery)
        XCTAssertTrue(c[1].webQuery?.contains("第二高") == true, c[1].webQuery ?? c[1].turn.text)
        let e = try run(["我養了一隻狗", "叫Lucky", "牠很愛叫"])
        XCTAssertFalse(e[2].turn.text.contains("運勢"), e[2].turn.text)
        let h = try run(["我想喝咖啡", "可是已經晚上了"])
        XCTAssertTrue(h[1].turn.text.contains("咖啡因"), h[1].turn.text)
    }

    /// 心情的長對話：不能回「做不到」、不知道怎麼辦要給安撫與步驟
    func testEmotionalConversation() throws {
        let a = try run(["我好焦慮", "明天要報告", "我準備好了但還是很怕", "你可以給我一點鼓勵嗎"])
        XCTAssertTrue(a[2].turn.text.contains("緊張") || a[2].turn.text.contains("在乎"), a[2].turn.text)
        XCTAssertFalse(a[3].turn.text.contains("做不到"), a[3].turn.text)
        let b = try run(["我最近心情很差", "工作很不順", "同事也不幫我", "我不知道該怎麼辦"])
        XCTAssertNil(b[3].webQuery, b[3].turn.text)
        XCTAssertFalse(b[2].turn.text.contains("運勢"), b[2].turn.text)
    }

    /// 不同的打法：簡體字、異體字、開場白、句尾的 XD、大小寫都正常正規化並交給上網查
    func testInputVariants() throws {
        let cases: [String] = [
            "猫可以吃巧克力吗", "怎么煮白饭", "番茄炒蛋怎麽做", "台湾最高的山是哪座",
            "我問你喔，台北101有多高", "台北101有多高XD", "iphone怎麼截圖",
            "WiFi一直斷線", "每天應該喝多少水", "狗吃巧克力會怎樣",
            "颱風形成的原因", "富士山在那裡", "可以告訴我牙齒痛怎麼辦嗎", "長頸鹿要如何睡覺",
            "嘿嘿 日本的首都是哪裡", "喂喂 貓可以吃巧克力嗎", "好 那月亮離地球多遠", "台北１０１多高",
            "你知不知道日本首都在哪", "google是誰創立的", "Google是哪一年成立的", "youtube是誰創的",
            "哪個國家人最多", "水滾是幾度", "我想學python要怎麼開始", "google 台北101"
        ]
        for q in cases {
            let r = try run([q])[0]
            XCTAssertNotNil(r.webQuery, "\(q) 應該上網查，卻回：\(r.turn.text.prefix(60))")
        }
        // 繁體的「公里」「皇后」「只有」不能被改掉
        XCTAssertEqual(Hanzi.toTraditional("台北到高雄幾公里"), "台北到高雄幾公里")
        XCTAssertEqual(Hanzi.toTraditional("我只有一個皇后"), "我只有一個皇后")
        XCTAssertEqual(Hanzi.toTraditional("我的头发好干"), "我的頭髮好干")
    }

    /// 情緒長訊息安撫，而寵物／醫療症狀長問句不誤當抒發、交由上網查證
    func testLongPersonalMessages() throws {
        let pet = try run(["我家的貓從昨天開始就一直吐，也不太吃東西，精神看起來也不好，我很擔心，要不要帶去看醫生"])[0]
        XCTAssertNotNil(pet.webQuery, pet.turn.text)
        let mom = try run(["我媽最近一直咳嗽，已經咳了兩個禮拜了，她都說沒事不想去看醫生，我很擔心"])[0]
        XCTAssertFalse(mom.turn.text.contains("運勢"), mom.turn.text)
        let work = try run(["最近工作壓力很大，每天都加班到很晚，回家只想躺著，週末也提不起勁出門，我好無力"])[0]
        XCTAssertNil(work.webQuery, work.turn.text)
        // 很長但在問事情的，照常上網查，不給心靈建議
        let fact = try run(["我想知道為什麼天空是藍色的，還有晚上為什麼是黑的呢"])[0]
        XCTAssertFalse(fact.turn.text.contains("抱抱你") || fact.turn.text.contains("我陪你一起想"), fact.turn.text)
        let trip = try run(["我下個月要去日本東京玩五天，請問那邊現在天氣冷嗎"])[0]
        XCTAssertNotNil(trip.webQuery, trip.turn.text)
        // 「吉他」的「吉」不是在問運勢
        let guitar = try run(["我最近在學吉他，這樣正常嗎"])[0]
        XCTAssertNotEqual(guitar.turn.source, .grounded, guitar.turn.text)
        XCTAssertFalse(guitar.turn.text.contains("生日"), guitar.turn.text)
    }

    /// 口語困擾問題直接交由聯網思考解決，不再用離線模糊字典硬套
    func testParaphrasesRouteOnline() throws {
        let qs = ["手機被人偷走了", "家裡好多蚊子", "告白被打槍了", "馬桶堵住了要怎麼通",
                  "騎摩托車要小心什麼", "我的電腦好卡", "退租押金沒拿回來", "同事老是把他的工作丟給我",
                  "孩子都不好好吃飯", "健保卡弄丟了要去哪裡補",
                  "老闆不給加班費違法嗎", "iPhone 17 多少錢", "信用卡年費多少", "世界上第二高的山是哪一座"]
        for q in qs {
            let r = try run([q])[0]
            XCTAssertNotNil(r.webQuery, "\(q) → \(r.turn.text.prefix(60))")
        }
        // 「被偷走了」不是有人過世
        XCTAssertNotEqual(Affect.detect("手機被人偷走了"), .grief)
        XCTAssertEqual(Affect.detect("我阿公上個月走了"), .grief)
    }

    /// 算法／日期／節日／娛樂工具在本地算準；百科與事實問題上網查
    func testEverydayRequestsAnsweredLocally() throws {
        let localCases: [(String, [String])] = [
            ("擲骰子", ["點"]), ("丟硬幣", ["正面", "反面"]), ("幫我決定要吃拉麵還是火鍋", ["拉麵", "火鍋"]), ("我的生日是5月20日", ["金牛座"]),
            ("這個月有幾天", ["天"]), ("還有幾天過年", ["春節"]), ("月薪三萬年薪多少", ["360,000"]), ("一個月存五千一年存多少", ["60,000"]),
            ("三千塊的八折", ["2,400"]), ("你相信星座嗎", ["鏡子"]),
        ]
        for (q, any) in localCases {
            let r = try run([q])[0]
            XCTAssertTrue(r.webQuery == nil && any.contains { r.turn.text.contains($0) }, "\(q) → \(r.turn.text.prefix(60))")
        }
        for q in ["中秋節要幹嘛", "貓一天要睡多久", "GDP是什麼意思", "花蓮好玩嗎", "狗為什麼喜歡聞屁股"] {
            let r = try run([q])[0]
            XCTAssertNotNil(r.webQuery, "\(q) → \(r.turn.text.prefix(60))")
        }
        // 謎語之後換一個要求，不是在猜答案
        let rs = try run(["出一個謎語給我猜", "跟我說一個有趣的事"])
        XCTAssertFalse(rs[1].turn.text.contains("答案是"), rs[1].turn.text)
        // 運動完腳痠不是生病
        XCTAssertNotEqual(Affect.detect("腳好痠"), .sick)
        // 家人住院：先陪他聊，接著說的細節（「心臟的問題」）也接得住
        let hosp = try run(["我爸住院了", "心臟的問題"])
        XCTAssertFalse(hosp[0].turn.text.contains("\n1. "), hosp[0].turn.text)
        XCTAssertNil(hosp[1].webQuery, hosp[1].turn.text)
    }

    func testCompoundGreetingAndWorship() throws {
        let a = try run(["台北101多高，富士山多高"])[0]
        XCTAssertNotNil(a.webQuery)
        let b = try run(["日本首都是哪裡？韓國呢？"])[0]
        XCTAssertNotNil(b.webQuery)
        let c = try run(["早安，今天幾號"])[0]
        XCTAssertTrue(c.turn.text.contains("今天是"), c.turn.text)
        let d = try run(["拜拜要準備什麼"])[0]
        XCTAssertFalse(d.turn.text.contains("下次聊") || d.turn.text.contains("掰掰"), d.turn.text)
        XCTAssertNotNil(d.webQuery)
        let e = try run(["宜蘭有什麼好玩的"])[0]
        XCTAssertNotNil(e.webQuery)
    }
}
