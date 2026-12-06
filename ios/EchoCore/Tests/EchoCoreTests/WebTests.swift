import XCTest
@testable import EchoCore

/// 上網功能：問題要交給網路查，而不是用本地寫死的答案
final class WebRoutingTests: XCTestCase {
    func testQuestionsGoToTheWeb() throws {
        #if os(Linux)
        let t = EchoCoreTests(name: "helper", testClosure: { _ in })
        #else
        let t = EchoCoreTests()
        #endif
        let engine = try t.makeEngine(seed: 3)
        var ctx = EchoEngine.Context(now: t.date(2026, 9, 29, 21))
        ctx.profile = UserProfile(birthday: BirthDay(year: 2006, month: 1, day: 14), hour: 8, minute: 0, male: true)

        let web: [String] = [
            "廣州塔有多高？", "上網查 iPhone 17 價格", "幫我查一下今天的新聞", "明天台北天氣如何", "美元對台幣匯率多少",
            "量子電腦是什麼", "紅燒肉怎麼煮",
            "弦理論是什麼", "日本首相是誰", "搜尋 珍珠奶茶的由來", "佛跳牆怎麼煮", "世界上第二高的山是哪一座",
            "上網查偏財格", "who won the last world cup", "what is the capital of Peru", "search quantum physics",
            "高雄到台南要多久", "今天股市怎麼樣？", "甲減是什麼", "甲狀腺疾病有哪些", "我有甲減要注意什麼", "甲亢的症狀",
            "橋本氏甲狀腺炎怎麼治療", "糖尿病可以吃什麼", "鄰居違建怎麼檢舉", "車禍對方不賠償怎麼辦", "遺囑要怎麼寫才有效",
            "收養小孩要準備什麼", "被詐騙了怎麼辦", "遺產怎麼分", "台北101比玉山高多少", "廣州塔和台北101哪個高",
        ]
        var fails: [String] = []
        for q in web {
            let r = engine.reply(to: q, context: ctx)
            if r.webQuery == nil { fails.append("✗ 沒上網：\(q) → \(r.turn.text.prefix(40))") }
        }
        // 這些還是要用本地的命理／陪伴（不能被上網搶走）
        let local: [String] = ["今天運勢", "我的八字", "我今年感情怎麼樣", "你會唱歌嗎", "我今天好累", "你好", "12+30", "我的紫微斗數",
                               "我今年會不會離婚", "我的健康運", "我今年身體怎麼樣"]
        for q in local {
            let r = engine.reply(to: q, context: ctx)
            if r.webQuery != nil { fails.append("✗ 不該上網：\(q)") }
        }
        print("WEB-ROUTING: \(web.count + local.count - fails.count) ok, \(fails.count) failed")
        fails.forEach { print($0) }
        XCTAssertTrue(fails.isEmpty, fails.joined(separator: "\n"))

        XCTAssertEqual(EchoEngine.explicitSearch("上網查 iPhone 17 價格"), "iPhone 17 價格")
        XCTAssertNil(EchoEngine.explicitSearch("幫我查今天運勢"))
    }

    func testParsers() {
        let xml = """
        <rss><channel><title>x</title><item><title>台北101 - 維基百科</title><link>https://zh.wikipedia.org/wiki/台北101</link>
        <description>台北101高度 508 公尺，&amp;曾是世界第一高樓。</description></item></channel></rss>
        """
        let items = WebSearch.rssItems(xml)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.desc, "台北101高度 508 公尺，&曾是世界第一高樓。")
        XCTAssertEqual(WebSearch.ddgRealURL("//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fa&rut=1"), "https://example.com/a")
        XCTAssertEqual(WebSearch.place("台北明天天氣如何"), "台北")
        XCTAssertEqual(WebAgent.keywords("請問台北101有多高？"), "台北101有多高")
        XCTAssertEqual(WebAgent.keywords("上網查 iPhone 17 價格"), "iPhone 17 價格")
        XCTAssertEqual(WebAgent.coreTopic("台北101有多高"), "台北101")
        XCTAssertEqual(WebAgent.coreTopic("紅燒肉怎麼煮"), "紅燒肉")
        XCTAssertEqual(WebAgent.understand("甲減是什麼", L: .zh, fortune: false).kind, .health)
        XCTAssertEqual(WebAgent.understand("房東不還押金怎麼辦", L: .zh, fortune: false).kind, .legal)
        XCTAssertEqual(WebAgent.understand("今天股市怎麼樣", L: .zh, fortune: false).kind, .news)
        XCTAssertEqual(WebStrategy.canonical("甲減"), "甲狀腺機能低下症")

        // 命理：網路說法對照自己的盤
        let c = WebFortune.parse("你的日主是癸水，身弱，喜金、水，忌土、火、木；2026年丙午對你是壞的")
        XCTAssertEqual(c.dayMaster, "癸水")
        XCTAssertEqual(c.strong, false)
        XCTAssertEqual(c.fav, ["金", "水"])
        XCTAssertEqual(c.avoid, ["木", "火", "土"])
        XCTAssertEqual(WebFortune.judge("癸水日主身弱，喜金水相生", c).0, .fits)
        XCTAssertEqual(WebFortune.judge("癸水生於冬月，喜火調候", c).0, .conflicts)
        XCTAssertEqual(WebFortune.judge("身強的癸水喜木火洩秀", c).0, .conflicts)
        XCTAssertEqual(WebStrategy.toTraditional("甲状腺功能减退的症状"), "甲狀腺功能減退的症狀")

        // Google 基本版網頁：/url?q= 換回原網址，Google 自己的連結不算
        let g = """
        <div><a href="/url?q=https://zh.wikipedia.org/zh-tw/%E5%8F%B0%E5%8C%97101&amp;sa=U&amp;ved=x"><h3 class="a"><div>台北101 - 維基百科</div></h3></a></div>
        <div class="s"><div>台北101是位於臺灣臺北市信義區的摩天大樓，樓高508公尺。</div></div>
        <a href="/url?q=https://support.google.com/websearch&amp;sa=U"><h3>說明</h3></a>
        <a href="/url?q=https://www.taipei-101.com.tw/&amp;sa=U"><h3>TAIPEI 101 官方網站</h3></a><div>觀景台開放時間與票價</div>
        """
        let gh = WebSearch.googleResults(g)
        XCTAssertEqual(gh.count, 2)
        XCTAssertEqual(gh.first?.url, "https://zh.wikipedia.org/zh-tw/台北101")
        XCTAssertEqual(gh.first?.title, "台北101 - 維基百科")
        XCTAssertTrue(gh.first?.snippet.contains("508公尺") == true, gh.first?.snippet ?? "")
        XCTAssertEqual(gh.last?.engine, "Google")
    }
}

/// 知識筆記、指正、揣測問的人（不用連網）
final class NotebookTests: XCTestCase {
    func testNotebookComparesWithWhatItLearned() {
        let nb = Notebook()
        let day: TimeInterval = 86_400
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // 第一次：只記下來，不多說
        XCTAssertNil(nb.compare("台北101有多高？", answer: "508公尺", hosts: ["zh.wikipedia.org"], now: t0))
        // 換個問法、同樣的答案：說出來，查到次數 +1
        let same = nb.compare("請問台北101有多高啊", answer: "508 公尺", hosts: ["www.taipei-101.com.tw"], now: t0 + 3 * day)
        XCTAssertTrue(same?.contains("一樣") == true && same?.contains("第 2 次") == true, same ?? "nil")
        // 不一樣：說出來、以新的為準
        let diff = nb.compare("台北101有多高", answer: "509公尺", hosts: [], now: t0 + 4 * day)
        XCTAssertTrue(diff?.contains("不一樣") == true && diff?.contains("508") == true, diff ?? "nil")
        // 被指正，也說了正確答案：下次查到一樣的，說使用者是對的
        nb.dispute("台北101有多高", userSaid: "508公尺")
        let fixed = nb.compare("台北101有多高", answer: "508公尺", hosts: [], now: t0 + 5 * day)
        XCTAssertTrue(fixed?.contains("你是對的") == true, fixed ?? "nil")
        XCTAssertTrue(nb.summary().contains("台北101"))
    }

    func testCorrectionClaimAndAsker() {
        XCTAssertEqual(Mind.claim("不對，是1912年"), "1912年")
        XCTAssertEqual(Mind.claim("錯了，應該是唐朝"), "唐朝")
        XCTAssertNil(Mind.claim("不是這樣"))
        XCTAssertNil(Mind.claim("你答錯了"))
        XCTAssertTrue(Mind.worried("我好擔心甲狀腺的問題"))
        XCTAssertFalse(Mind.worried("台北101有多高"))
        XCTAssertNil(Mind.forAsker(type: nil, want: .person))
        let six = Mind.forAsker(type: 6, want: .person) ?? ""
        XCTAssertTrue(six.contains("第6型") && six.contains("確認"), six)
        XCTAssertNotEqual(Mind.forAsker(type: 3, want: .person), Mind.forAsker(type: 5, want: .person))
    }
}

/// 追問、反問句過濾、數字多數決、腦筋急轉彎（不用連網）
final class WebThinkingTests: XCTestCase {
    func testFollowUpAndFiltering() throws {
        XCTAssertEqual(EchoEngine.resolveFollowUp("那這些國家都是哪些國家", query: "那這些國家都是哪些國家", previous: "歐洲有多少個國家", gap: 2),
                       "歐洲 國家 哪些國家 列表")
        XCTAssertTrue(EchoEngine.resolveFollowUp("我是說這些歐洲國家是哪些國家？", query: "我是說這些歐洲國家是哪些國家", previous: "歐洲有多少個國家", gap: 2)
            .hasPrefix("歐洲國家"))
        XCTAssertEqual(EchoEngine.resolveFollowUp("台北101有多高", query: "台北101有多高", previous: "歐洲有多少個國家", gap: 2), "台北101有多高")
        XCTAssertTrue(WebAgent.isQuestionOrFluff("知道歐洲有多少個國家嗎？"))
        XCTAssertTrue(WebAgent.isQuestionOrFluff("大家都知道，在我們認知的世界上，有個地方叫歐洲"))
        XCTAssertFalse(WebAgent.isQuestionOrFluff("歐洲共有46個國家，按地理位置通常分為五個地區。"))
        let fs = [WebAgent.Finding(text: "歐洲共有46個國家", host: "a.com", url: "https://a.com"),
                  WebAgent.Finding(text: "目前歐洲有46個國家和地區", host: "b.com", url: "https://b.com"),
                  WebAgent.Finding(text: "歐洲約有50個國家", host: "c.com", url: "https://c.com")]
        let v = WebAgent.numberVote(fs, core: "歐洲")
        XCTAssertEqual(v?.best, "46個")
        XCTAssertEqual(v?.others, ["50個"])
        XCTAssertEqual(WebSearch.wikiTerm("誰發明了電話"), "發明 電話")
        XCTAssertEqual(WebSearch.wikiTerm("地球到月亮有多遠"), "地球 月亮 距離")
        let moon = WebAgent.understand("月亮為什麼會發光", L: .zh, fortune: false)
        XCTAssertTrue(WebAgent.focus("月亮為什麼會發光", plan: moon).contains("發光"))
        XCTAssertFalse(WebAgent.leadFits("雙聖樹後來被米爾寇毀壞，最後一朵花被維拉創造成月亮和太陽。", plan: moon, question: "月亮為什麼會發光"))
        let jp = WebAgent.understand("日本有哪些縣", L: .zh, fortune: false)
        XCTAssertFalse(WebAgent.leadFits("國土全境以北海道、本州、四國、九州等4個本島為基礎的14,125座島嶼組成。", plan: jp, list: true, question: "日本有哪些縣"))
        XCTAssertEqual(WebAgent.sentences("93,000,000英里）被定義為太陽中心到地球中心的平均距離。").first, "被定義為太陽中心到地球中心的平均距離。")
        XCTAssertEqual(WebSearch.wikiTerm("日本的首都是哪裡"), "日本 首都")
        XCTAssertEqual(WebAgent.readablePath("https://zh.wikipedia.org/zh-tw/%E6%AD%90%E6%B4%B2"), "zh-tw/歐洲")

        // 腦筋急轉彎這類日常問題不在 App 裡存答案：交出去（有金鑰交給 AI，沒有就上網）
        #if os(Linux)
        let t = EchoCoreTests(name: "helper", testClosure: { _ in })
        #else
        let t = EchoCoreTests()
        #endif
        let engine = try t.makeEngine(seed: 3)
        let ctx = EchoEngine.Context(now: t.date(2026, 9, 30, 11))
        for q in ["把冰箱放進大象裡需要多少步", "一公斤的鐵和一公斤的棉花哪個重"] {
            XCTAssertNotNil(engine.reply(to: q, context: ctx).webQuery, q)
        }
        // 不靠寫死的常識庫：知識題直接交給上網，追問也要補主題
        let a = engine.reply(to: "加拿大有多少個省？", context: ctx)
        XCTAssertNotNil(a.webQuery, a.turn.text)
        let b = engine.reply(to: "那這些省都是哪些省", history: [ChatTurn(role: .user, text: "加拿大有多少個省？"), a.turn], context: ctx)
        XCTAssertTrue(b.webQuery?.contains("加拿大") == true, b.webQuery ?? "nil")
    }
}

/// 模擬真人提問：整段對話走 EchoEngine → 需要時 WebAgent 上網（CI 用 NINESUN_LIVE=1 執行）
final class WebConversationLiveTests: XCTestCase {
    /// 直接寫到 stderr（不經過緩衝，測試結束時才不會掉字）；有設定 NINESUN_LIVE_OUT 時也另外寫一份到那個檔案
    /// （只有這個測試在寫，不會跟其他輸出混在一起；控制字元換成「�」，免得整行被 grep 當成二進位丟掉）
    lazy var out: FileHandle? = {
        guard let path = ProcessInfo.processInfo.environment["NINESUN_LIVE_OUT"] else { return nil }
        _ = FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }()
    func say(_ s: String) {
        let safe = String(String.UnicodeScalarView(s.unicodeScalars.map { $0.value < 32 && $0 != "\n" ? "\u{FFFD}" : $0 }))
        let d = (safe + "\n").data(using: .utf8)!
        FileHandle.standardError.write(d)
        out?.write(d)
    }

    func testLiveConversation() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["NINESUN_LIVE"] == "1", "live test")
        #if os(Linux)
        let t = EchoCoreTests(name: "helper", testClosure: { _ in })
        #else
        let t = EchoCoreTests()
        #endif
        let engine = try t.makeEngine(seed: 5)
        var ctx = EchoEngine.Context(now: t.date(2026, 9, 30, 11))
        ctx.profile = UserProfile(birthday: BirthDay(year: 2006, month: 1, day: 14), hour: 7, minute: 0, male: true)
        let conversation = [
            "三島由紀夫的書都講了什麼", "金閣寺在講什麼",
            "把冰箱放進大象裡需要多少步", "把大象放進冰箱裡需要幾步",
            "歐洲有多少個國家？", "那這些國家都是哪些國家", "我是說這些歐洲國家是哪些國家？",
            "台北101有多高", "天空為什麼是藍色的", "感冒了怎麼辦", "誰發明了電話", "地球到月亮有多遠",
            "iPhone和安卓哪個好", "日本的首都是哪裡", "怎麼煮白飯", "老闆不給我加薪怎麼辦",
            "太陽到地球有多遠", "月亮為什麼會發光", "日本有哪些縣", "怎麼煮綠豆湯", "玉山有多高",
            "加拿大有多少個省", "那這些省都是哪些省", "感冒為什麼會發燒", "貓為什麼會發出呼嚕聲",
            "台灣現在人口有多少", "北歐有哪些國家", "名字叫什麼", "歐洲有什麼國家", "歐洲國家是哪些國家", "台北101有多高", "那多重",
            "世界上最高的山是哪座", "光速有多快", "水的沸點是幾度", "人體有幾塊骨頭", "誰畫了蒙娜麗莎", "法國的首都是哪裡", "狗為什麼會搖尾巴", "莎士比亞寫了哪些作品", "台北101比玉山高多少", "台灣人口比日本多多少",
        ]
        // 上網查到的內容由大腦來讀（和 App 一樣）
        let res = EchoCoreTests.resources
        Brain.shared = try? Brain(weights: Data(contentsOf: res.appendingPathComponent("reader.bin")),
                                  metaJSON: Data(contentsOf: res.appendingPathComponent("reader.json")))
        // 診斷：北歐五國的頁面裡，瑞典、挪威那幾行長什麼樣子（名單為什麼漏掉它們）
        if let page = await WebSearch.pageText("https://zh.wikipedia.org/wiki/%E5%8C%97%E6%AD%90%E4%BA%94%E5%9C%8B", .zh) {
            let rows = page.components(separatedBy: "\n").filter { $0.contains("瑞典") || $0.contains("挪威") || $0.contains("芬蘭") }
            say("LIVE PAGE 北歐五國 lines=\(page.components(separatedBy: "\n").count) match=\(rows.count)")
            for r in rows.prefix(14) { say("LIVE PAGE | " + r.prefix(160)) }
        }
        // 線上翻譯（沒有內建翻譯、沒有 AI 金鑰時用）在 CI 上能不能用
        let tr = await Translate.online(.init(text: "Where is the train station?", source: .en, target: .zh))
        say("LIVE TRANSLATE online → \(tr?.text ?? "nil")")
        var history: [ChatTurn] = []
        var slow = 0
        for q in conversation {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let t0 = Date()
            let r = engine.reply(to: q, history: history, context: ctx)
            history += [ChatTurn(role: .user, text: q), r.turn]
            say("LIVE ===== 問：\(q)")
            say(r.turn.text.split(separator: "\n").prefix(8).map { "LIVE | " + $0 }.joined(separator: "\n"))
            if r.webQuery == nil && r.turn.text.contains("上網") { say("LIVE --- 說要上網查，但沒有查詢（webQuery=nil）") }
            if let wq = r.webQuery {
                let w = await WebAgent.run(wq, lang: .zh)
                let secs = Date().timeIntervalSince(t0)
                if secs > 15 { slow += 1 }
                say("LIVE --- 上網查「\(wq)」 用了 \(String(format: "%.1f", secs)) 秒 found=\(w.found) 字數=\(w.text.count) 題型=\(w.want ?? "-")")
                if !w.debug.isEmpty { say("LIVE DEBUG " + w.debug) }
                if !w.timing.isEmpty { say("LIVE ⏱ " + w.timing) }
                if w.text.isEmpty { say("LIVE --- 回答是空的 engines=\(w.engines)") }
                // 只印回答和判斷，思路那段略過
                let lines = w.text.split(separator: "\n").map(String.init)
                let from = lines.firstIndex { $0.hasPrefix("📌") } ?? 0
                say(lines[from...].prefix(14).map { "LIVE | " + $0 }.joined(separator: "\n"))
            }
        }
        say("LIVE-CONVERSATION: \(conversation.count) questions, \(slow) slower than 15s")
    }
}

/// 真的連上網路測試（CI 用 NINESUN_LIVE=1 執行；平常跳過）
final class WebLiveTests: XCTestCase {
    func testLiveSearch() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["NINESUN_LIVE"] == "1", "live test")
        let qs: [(String, Lang)] = [
            ("甲減是什麼", .zh), ("房東不還押金怎麼辦", .zh), ("甲狀腺疾病有哪些", .zh), ("老闆不給加班費違法嗎", .zh),
            ("台北101有多高", .zh), ("紅燒肉怎麼煮", .zh), ("美元對台幣匯率多少", .zh), ("今天股市怎麼樣", .zh),
            ("what is the capital of Peru", .en),
        ]
        var found = 0
        for (q, L) in qs {
            try? await Task.sleep(nanoseconds: 3_000_000_000)   // 像真人一樣一題一題問
            let r = await WebAgent.run(q, lang: L)
            if r.found { found += 1 }
            print("LIVE ===== \(q) found=\(r.found) engines=\(r.engines.sorted { $0.key < $1.key })")
            if !r.debug.isEmpty { print("LIVE DEBUG " + r.debug) }
            print(r.text.split(separator: "\n").map { "LIVE | " + $0 }.joined(separator: "\n"))
        }
        let f = await WebAgent.run("八字 癸水日主 感情", facts: "你的日主是癸水，身弱，喜金、水，忌土、火、木；2026年丙午對你是壞的",
                                   also: ["癸水日主 身弱 感情"], lang: .zh)
        print("LIVE ===== 命理對照 found=\(f.found) engines=\(f.engines.sorted { $0.key < $1.key })")
        print(f.text.split(separator: "\n").map { "LIVE | " + $0 }.joined(separator: "\n"))
        print("LIVE-SUMMARY: \(found)/\(qs.count) found")
        XCTAssertGreaterThanOrEqual(found, qs.count - 2)
    }
}
