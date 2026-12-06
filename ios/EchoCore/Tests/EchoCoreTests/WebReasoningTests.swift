import XCTest
@testable import EchoCore

/// Web reasoning & zero fixed-answer regression tests (Round 34 / web-exam-25 fixes)
final class WebReasoningTests: XCTestCase {
    private func loadAllBrains() throws -> (EchoEngine, Brain, ThinkerNet) {
        let res = EchoCoreTests.resources
        guard FileManager.default.fileExists(atPath: res.appendingPathComponent("reader.bin").path),
              FileManager.default.fileExists(atPath: res.appendingPathComponent("thinker.bin").path) else {
            throw XCTSkip("沒有 reader.bin 或 thinker.bin")
        }
        let brain = try Brain(weights: Data(contentsOf: res.appendingPathComponent("reader.bin")),
                              metaJSON: Data(contentsOf: res.appendingPathComponent("reader.json")))
        let intent = try Intent(weights: Data(contentsOf: res.appendingPathComponent("intent.bin")),
                                metaJSON: Data(contentsOf: res.appendingPathComponent("intent.json")))
        let thinker = try ThinkerNet(weights: Data(contentsOf: res.appendingPathComponent("thinker.bin")),
                                     metaJSON: Data(contentsOf: res.appendingPathComponent("thinker.json")))
        Brain.shared = brain
        Intent.shared = intent
        ThinkerNet.shared = thinker
        let engine = try SimpleQuestionsProbeTests.engine()
        return (engine, brain, thinker)
    }

    func testZeroFixedAnswerInterceptionAcrossWebExam() throws {
        let (engine, _, _) = try loadAllBrains()
        let url = try XCTUnwrap(Bundle.module.url(forResource: "web_questions_graded", withExtension: "txt", subdirectory: "Fixtures"))
        let lines = try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        XCTAssertGreaterThanOrEqual(lines.count, 100)

        var ctx = EchoEngine.Context(now: Date(timeIntervalSince1970: 1_792_753_200))
        ctx.profile = UserProfile(birthday: BirthDay(year: 2006, month: 1, day: 14), hour: 8, minute: 0, male: true)

        var intercepted: [String] = []
        for line in lines {
            let q = String(line.split(separator: "|", maxSplits: 1).first ?? Substring(line))
            let r = engine.reply(to: q, context: ctx)
            if q == "一年有幾天" && r.turn.source == .tool && r.turn.text.contains("365") { continue }
            if r.webQuery == nil {
                intercepted.append("\(q) -> \(r.turn.text.prefix(40))")
            }
        }
        XCTAssertTrue(intercepted.isEmpty, "固定答案攔截不該出現：\n" + intercepted.joined(separator: "\n"))
    }

    func testCiteGuardsNumbersBalancedPunctuationAndFAQ() {
        // 1. Mid-number cuts should not leave dangling "為…" or partial "8"
        let speedSent = "真空中的光速精確值為每秒299,792,458公尺，是物理常數。"
        let fSpeed = Cite.fragment(speedSent, focus: ["光速"])
        XCTAssertFalse(fSpeed.isEmpty)
        XCTAssertFalse(fSpeed.hasSuffix("為…"), fSpeed)

        let peakSent = "地球上有十四座超過8,000公尺且有五座8,848公尺等級的高峰，其中珠穆朗瑪峰為8,848.86公尺。"
        let fPeak = Cite.fragment(peakSent, focus: ["8,848.86"])
        XCTAssertTrue(fPeak.contains("8,848.86"), fPeak)
        XCTAssertFalse(Cite.fragment("高度約五座 8,848公尺山峰", focus: ["高度"]).hasSuffix(" 8…"))

        // 2. Unbalanced quotes/brackets and FAQ prefixes
        let faq = "常見問題第一次去日本自由行,要先準備什麼?"
        XCTAssertTrue(Cite.isQuestionEcho(faq))
        XCTAssertEqual(Cite.whole(faq, host: "travel.example"), "")

        let stepRaw = "3. A. 先用一到兩週熟練五十音（平假名、片假名。"
        let cleanedStep = Cite.step(stepRaw, limit: 22)
        XCTAssertFalse(cleanedStep.contains("3. A."), cleanedStep)
        XCTAssertFalse(cleanedStep.contains("（") && !cleanedStep.contains("）"), cleanedStep)
    }

    func testCountedListPrefersChineseOverEnglish() {
        let pages: [Understanding.Evidence] = [
            .init(text: "The solar system has Mercury、Venus、Earth、Mars、Jupiter、Saturn、Uranus and Neptune 8 planets.", host: "nasa.gov"),
            .init(text: "太陽系八大行星由內而外分別是水星、金星、地球、火星、木星、土星、天王星和海王星這8顆行星。", host: "zh.wikipedia.org"),
        ]
        let picked = Understanding.countedList(pages, noun: "行星", subject: "太陽系")
        XCTAssertNotNil(picked)
        XCTAssertEqual(picked?.items.first, "水星")
        XCTAssertEqual(picked?.items.count, 8)
    }

    func testPlainListFiltersAbstractFillersAndKeepsPython() {
        let jpPages: [Understanding.Evidence] = [
            .init(text: "日本以其科研、航天、製造業、教育水平聞名於世。", host: "noise.example"),
            .init(text: "日本主要的大城市包括東京、大阪、名古屋、橫濱、札幌、福岡。", host: "zh.wikipedia.org"),
            .init(text: "日本旅遊與生活常見大城市有東京、大阪、京都、橫濱、名古屋與福岡。", host: "travel.tw"),
        ]
        let jpOut = Think.plainList(question: "日本有哪些大城市？", pages: jpPages, subject: "日本大城市", noun: "城市") ?? ""
        XCTAssertFalse(jpOut.contains("科研"), jpOut)
        XCTAssertFalse(jpOut.contains("製造業"), jpOut)
        XCTAssertTrue(jpOut.contains("東京") && jpOut.contains("大阪"), jpOut)

        let codePages: [Understanding.Evidence] = [
            .init(text: "前端與後端常見程式語言包括 JavaScript、HTML、CSS、PHP、Java、JavaScript 等。", host: "webdev.blog"),
            .init(text: "2025 年熱門程式語言排行榜常見的程式語言有 Python、Java、JavaScript、C++ 與 TypeScript。", host: "tech.org"),
            .init(text: "初學者推薦學習的程式語言包含 Python、JavaScript、Java。", host: "edu.tw"),
        ]
        let codeOut = Think.plainList(question: "常見的程式語言有哪些？", pages: codePages, subject: "常見的程式語言", noun: "程式語言") ?? ""
        XCTAssertTrue(codeOut.contains("Python"), codeOut)
        XCTAssertTrue(codeOut.contains("JavaScript"), codeOut)
    }

    func testSynthesizeSymbolMeaningAndAuthoritativeGDP() {
        let olympicPages: [(host: String, text: String)] = [
            ("blog.example", "奧運的五環標誌是在1913年設計完成。現代奧運格言「更快、更高、更強——更團結」也非常著名。"),
            ("olympics.com", "奧運五環標誌由藍、黃、黑、綠、紅五色組成，五環象徵五大洲的團結與全世界運動員在奧運會上齊聚一堂。"),
            ("zh.wikipedia.org", "奧林匹克五環象徵世界五大洲的團結。"),
        ]
        let sym = Synthesize.meaning(question: "奧運的五環代表什麼", subject: "奧運的五環", pages: olympicPages)
        XCTAssertNotNil(sym)
        XCTAssertTrue(sym?.text.contains("五大洲") == true, sym?.text ?? "")
        XCTAssertFalse(sym?.text.contains("格言") == true, sym?.text ?? "")

        let gdpPages: [(host: String, text: String)] = [
            ("randomblog.cc", "GDP（國民生產毛額）是一個常見的經濟指標，國民生產毛額可以觀察國家經濟。"),
            ("stat.gov.tw", "國內生產毛額（GDP）是指一國境內在特定期間內所生產最終財貨與勞務之市場價值總和。"),
            ("zh.wikipedia.org", "國內生產毛額（Gross Domestic Product，簡稱 GDP）是衡量經濟活動的重要指標。"),
        ]
        let name = Synthesize.acronymName("GDP", pages: gdpPages)
        XCTAssertEqual(name, "國內生產毛額")

        let composed = Synthesize.compose(question: "什麼是GDP", subject: "GDP", want: .definition, pages: gdpPages) ?? ""
        XCTAssertTrue(composed.contains("國內生產毛額"), composed)

        let studyPages: [(host: String, text: String)] = [
            ("faq.blog", "常見問題：學日文推薦什麼方法？\n3. A. 夠用的資源不多。\n4. A. 輸入法設定。"),
            ("nihongo.tw", "初學日文推薦的方法是先花一到兩週熟記五十音（平假名與片假名），並每天搭配單字與聽力練習打好基礎。"),
            ("edu.tw", "建議新手從五十音和基本文法句型開始，並透過影子跟讀法加強日語口說與聽力能力。"),
        ]
        let studyOut = Synthesize.compose(question: "學日文推薦什麼方法", subject: "日文", want: .steps(target: "日文"), pages: studyPages) ?? ""
        XCTAssertTrue(studyOut.contains("五十音"), studyOut)
        XCTAssertFalse(studyOut.contains("3. A."), studyOut)
    }

    func testReplayBugFixes() throws {
        // 1. sentence(around:in:) 不得從英文單字中間、未對齊右括號前或未閉合左括號裡截斷
        let dna = "生物研究指出這類高分子名為 Deoxyribonucleic acid，縮寫：DNA，是一種生物大分子，可組成遺傳指令。"
        let dnaStart = dna.unicodeScalars.distance(from: dna.unicodeScalars.startIndex, to: dna.range(of: "DNA")!.lowerBound)
        let dnaSpan = Brain.Span(text: "DNA", score: 5, start: dnaStart, end: dnaStart + 2)
        let dnaSent = Think.sentence(around: dnaSpan, in: dna)
        XCTAssertFalse(dnaSent.hasPrefix("onucleic"), dnaSent)
        XCTAssertTrue(dnaSent.hasPrefix("生物研究指出"), dnaSent)
        XCTAssertTrue(dnaSent.contains("Deoxyribonucleic"), dnaSent)

        let proxy = "公告（" + String(repeating: "詳見官方股東通知書與附件", count: 4)
            + " Proxy Statement），宣佈將於12月3日召開年度股東大會，提請股東表決執行長馬斯克等人。"
        let muskStart = proxy.unicodeScalars.distance(from: proxy.unicodeScalars.startIndex, to: proxy.range(of: "馬斯克")!.lowerBound)
        let muskSpan = Brain.Span(text: "馬斯克", score: 5, start: muskStart, end: muskStart + 2)
        let muskSent = Think.sentence(around: muskSpan, in: proxy)
        XCTAssertTrue(muskSent.hasPrefix("宣佈將於12月3日"), muskSent)
        XCTAssertFalse(muskSent.contains("Statement"), muskSent)

        let sahara = "撒哈拉沙漠（阿拉伯語：الصحراء الكبرى，aṣ-Ṣaḥrāʾ al-Kubrā"
        let saharaSpan = Brain.Span(text: "撒哈拉沙漠", score: 5, start: 0, end: 4)
        XCTAssertEqual(Think.sentence(around: saharaSpan, in: sahara), "撒哈拉沙漠")

        // 2. itemsDigest 不得把電影定義句的抽象名詞加《》當成電影名單
        let movieWiki: [Understanding.Evidence] = [
            .init(text: "電影是一種視覺藝術，透過移動的影像來傳達思想、故事、感知、感覺、美或氛圍的體驗。", host: "zh.wikipedia.org")
        ]
        XCTAssertNil(Think.itemsDigest(question: "最近有什麼好看的電影", pages: movieWiki, subject: "有什麼好看的電影"))

        // 3. extractSteps 過濾 numbered FAQ（「3. A. …」）並保留含「基本文法」的真實步驟
        let stepPage = Understanding.Evidence(
            text: """
            3. A. 夠，前提是連續。每天20分鐘遠勝於每週末衝3小時。
            1. 每天設定 10 分鐘練習五十音與基本文法句型，不要間斷。
            2. 每天用 15 分鐘聽日語錄音並跟讀句子，培養日文語感。
            3. 每天花 10 分鐘用簡單日文造句並複習筆記，逐步加深記憶。
            """,
            host: "nihongo.tw"
        )
        let ext = try XCTUnwrap(Understanding.extractSteps([stepPage], target: "日文"))
        XCTAssertFalse(ext.steps.contains(where: { $0.contains("夠，前提是連續") }), "\(ext.steps)")
        XCTAssertTrue(ext.steps.contains(where: { $0.contains("基本文法") }), "\(ext.steps)")

        // 4. 行銷套話過濾「筆者」「娓娓道來」
        XCTAssertTrue(Synthesize.isMeta("6個品牌型號，那麼請聽筆者娓娓道來"))

        // 5. 「那解釋一下情緒勒索?」應上網查詢，不誤觸家暴危機介入
        let (engine, _, _) = try loadAllBrains()
        var ctx = EchoEngine.Context(now: Date(timeIntervalSince1970: 1_792_753_200))
        ctx.profile = UserProfile(birthday: BirthDay(year: 2006, month: 1, day: 14), hour: 8, minute: 0, male: true)
        let r = engine.reply(to: "那解釋一下情緒勒索?", context: ctx)
        XCTAssertNotNil(r.webQuery, "Expected web routing, got source=\(r.turn.source) text=\(r.turn.text)")
        XCTAssertFalse(r.turn.text.contains("113"), r.turn.text)
        XCTAssertNil(Safety.harmReply("那解釋一下情緒勒索?", .zh))
    }

    func testLiveExamBugFixes() throws {
        // 1. Bing 錯榜／毒化整批偵測（不讓泛用詞「差別」「容易」「推薦」讓假牙／披薩／台北101 蒙混過關）
        func bing(_ t: String, _ s: String = "") -> WebSearch.Hit {
            .init(title: t, snippet: s, url: "https://example.com/\(t.hashValue)", engine: "Bing")
        }
        let teeth = ["活動假牙費用怎麼算？差異分析", "假牙價格表｜全口與活動假牙差別", "單顆植牙差別說明", "假牙保固說明"].map { bing($0) }
        XCTAssertTrue(WebSearch.poisoned(teeth, "感冒和流感有什麼差別 原因"))

        let pizza = ["披薩餡料有哪些", "可樂容易致胖嗎", "履歷愛好怎麼寫", "台北美食推薦"].map { bing($0) }
        XCTAssertTrue(WebSearch.poisoned(pizza, "冬天容易感冒 原因"))

        let taipei = ["台北101環境教育", "台北101線上購物", "台北101聯名商品", "台北101觀景台"].map { bing($0) }
        XCTAssertTrue(WebSearch.poisoned(taipei, "site:threads.com 新手學吉他推薦什麼"))

        // 2. 年齡單位容許億年／萬年／年，可正確投票「45.4億年」/「45.5億年」
        let ageFrame = Understanding.frame("地球的年齡是多少")
        if case let .number(_, units) = ageFrame.want {
            XCTAssertTrue(units.contains("億年"), "\(units)")
        } else {
            XCTFail("Expected .number want for 地球的年齡是多少")
        }
        let ageEv: [Understanding.Evidence] = [
            .init(text: "人類測算顯示地球的年齡大約是 45.4 億年。", host: "uptogo.com.tw"),
            .init(text: "科學界研究認為地球的年齡大概有 45.4 億年左右。", host: "pansci.asia"),
        ]
        let voted = Understanding.voteNumber(ageEv, units: ["歲", "億年", "萬年", "年"], subject: "地球的年齡")
        XCTAssertNotNil(voted)
        XCTAssertTrue(voted?.shown.contains("45.4") == true, voted?.shown ?? "")

        // 3. whoDid 過濾「介紹」「合資」「退休」等非人名詞（「作者介紹」不得搶走「J·K·羅琳」）
        let _ = try loadAllBrains()
        let hpPages: [Understanding.Evidence] = [
            .init(text: "作者介紹 :: 英國與哈利波特。\n《哈利波特》是英國作家 J·K·羅琳 的奇幻小說系列，作者：J·K·羅琳。", host: "books.tw"),
            .init(text: "哈利波特作者：J·K·羅琳，於1997年推出第一集。網站簡介與作者介紹專欄。", host: "newton.com.tw"),
        ]
        let hpAns = try XCTUnwrap(Think.whoDid(question: "哈利波特的作者是誰", pages: hpPages, subject: "哈利波特"))
        XCTAssertTrue(hpAns.contains("羅琳"), hpAns)
        XCTAssertFalse(hpAns.contains("答案：介紹"), hpAns)
    }
}
