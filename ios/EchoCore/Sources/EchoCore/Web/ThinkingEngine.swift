import Foundation

/// NineSun 的「多步驟深度思考引擎」（ThinkingEngine）：
/// 不靠死背世界知識，而是結合 ThinkerNet（策略規劃＋證據檢驗＋跨來源立場比對）與即時多網站搜尋，
/// 處理三類需要「拆解 → 查證 → 跨站比對 → 歸納結論」的複雜問題：
///   1. 多步驟跳躍推理（Multi-Hop）：「台積電創辦人是哪裡出生的？」→ ① 查出張忠謀 → ② 查張忠謀出生地
///   2. 質化多面向比較（Comparison）：「iPhone 16 跟 S25 哪個值得買？」→ 分別查 A、B 與 A vs B 評測再交叉比對
///   3. 事實與謠言查證（Fact-Check）：「微波爐加熱會致癌嗎？」→ 查權威／科學來源，比對共識與分歧後下明確結論
public enum ThinkingEngine {
    public struct MultiHopPlan: Equatable, Sendable {
        public let root: String
        public let relation: String
        public let hop1Query: String
        public let hop2Tail: String
    }

    public struct ComparePlan: Equatable, Sendable {
        public let a: String
        public let b: String
        public let aspect: String
    }

    public struct StanceAudit: Sendable {
        public let agreeCount: Int
        public let complementCount: Int
        public let conflictCount: Int
        public let conflictPair: (a: String, hostA: String, b: String, hostB: String)?
    }

    private static let authoritativeHosts = [
        "tfc-taiwan.org.tw", "mygopen.com", "mohw.gov.tw", "cdc.gov.tw", "fda.gov.tw", "hpa.gov.tw",
        "pansci.asia", "wikipedia.org", "commonhealth.com.tw", "heho.com.tw", "medpartner.club",
        "cna.com.tw", "pts.org.tw", "bbc.com", "reuters.com", "who.int", "nih.gov", "mayoclinic.org",
        "gov.tw", "edu.tw", "org.tw"
    ]

    private static let relationWords = [
        "共同創辦人", "創辦人", "創始人", "執行長", "董事長", "總裁", "老闆", "首任", "第一任", "領導人",
        "原作者", "作者", "作家", "編劇", "導演", "畫家", "作曲家", "發明人", "發明家", "提出者", "發現者",
        "最高峰", "第一高峰", "最長河流", "最大城市", "首都", "首府", "母公司", "開發商", "製作公司"
    ]

    // MARK: - 1. Multi-Hop Bridge Parser

    public static func parseMultiHop(_ raw: String) -> MultiHopPlan? {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "？?。！!"))
        guard q.count >= 6, q.count <= 48 else { return nil }
        let relAlt = relationWords.joined(separator: "|")
        let pattern = #"^(?:請問一下|請問|幫我查|想知道|查一下)?(.{2,16}?)(?:的|那位|那個)?("# + relAlt + #")(?:\s*的)?(.{3,24})$"#
        guard let m = Understanding.match(q, pattern) else { return nil }
        let root = m[1].trimmingCharacters(in: .whitespaces)
        let rel = m[2]
        let tail = m[3].trimmingCharacters(in: .whitespaces)
        guard !root.isEmpty, !tail.isEmpty else { return nil }
        // 如果只是單跳問「X的創辦人是誰」「X的首都是哪裡」，直接走一般查詢就好，不需要兩跳
        let singleHopOnly = ["是誰", "叫什麼", "叫什麼名字", "是什麼", "是哪個", "是哪一個", "是哪一位", "是哪位",
                             "是哪裡", "是哪裏", "是哪座", "是哪條", "是哪家", "是哪間", "是哪座城市", "是哪個城市"]
        if singleHopOnly.contains(tail) { return nil }
        if ["首都", "首府", "最大城市"].contains(rel), ["在哪裡", "在哪裏", "在哪"].contains(tail) { return nil }
        let isPersonRel = !["最高峰", "第一高峰", "最長河流", "最大城市", "首都", "首府", "母公司", "開發商", "製作公司"].contains(rel)
        let hop1 = isPersonRel ? "\(root)\(rel)是誰" : "\(root)的\(rel)是什麼"
        return MultiHopPlan(root: root, relation: rel, hop1Query: hop1, hop2Tail: tail)
    }

    // MARK: - 2. Qualitative Comparison Parser

    public static func parseCompare(_ raw: String) -> ComparePlan? {
        // 量化數字比較優先交給 MultiStep（會算差距和倍數）
        if MultiStep.parse(raw) != nil { return nil }
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "？?。！!"))
        guard q.count >= 5, q.count <= 48 else { return nil }
        let patterns: [(String, Int, Int, Int)] = [
            (#"^(?:請問|幫我比較|比較一下|想問|考慮)?(.{1,18}?)(?:和|跟|與|還是|vs\.?|VS\.?)(.{1,18}?)(?:哪個|哪一個|哪台|哪支|哪款|哪邊|哪種|誰)(?:比較|更)?(.{1,16})$"#, 1, 2, 3),
            (#"^(?:請問|幫我比較|比較一下|想問)?(.{1,18}?)(?:和|跟|與|vs\.?|VS\.?)(.{1,18}?)(?:比起來|相比)?(?:有什麼差別|差別在哪裡|差在哪裡|差在哪|優缺點比較|優缺點差在哪|各有什麼特色|怎麼選|怎麼挑|該選哪個)$"#, 1, 2, 0),
        ]
        for (pat, ia, ib, iasp) in patterns {
            if let m = Understanding.match(q, pat) {
                let a = cleanEntity(m[ia])
                let b = cleanEntity(m[ib])
                let asp = iasp > 0 && iasp < m.count ? m[iasp].trimmingCharacters(in: .whitespaces) : "優缺點與差異"
                guard a.count >= 1, b.count >= 1, a.count + b.count >= 2, a != b else { continue }
                let skipPrefix = ["我", "你", "他", "她", "這", "那", "什麼", "大家"]
                let skipExact: Set<String> = ["它", "誰", "啥", "人", "事", "物"]
                if skipPrefix.contains(where: { a.hasPrefix($0) || b.hasPrefix($0) }) || skipExact.contains(a) || skipExact.contains(b) { continue }
                return ComparePlan(a: a, b: b, aspect: asp)
            }
        }
        return nil
    }

    private static func cleanEntity(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for p in ["去", "買", "用", "選", "投資", "學", "養", "看", "玩", "吃", "喝", "在台灣", "日本", "想買", "考慮"] where s.hasPrefix(p) && s.count > p.count + 1 {
            // 只在前面像動詞開頭時輕微清理，不破壞實體名（例如保留「日本料理」）
            if ["去", "買", "想買", "考慮"].contains(p) { s.removeFirst(p.count) }
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: " ，,、：:"))
    }

    // MARK: - Cross-Source Evidence & Stance Helpers

    public static func isAuthoritative(_ host: String) -> Bool {
        let h = host.lowercased()
        return authoritativeHosts.contains { h.contains($0) }
    }

    /// 用 ThinkerNet.compareStance 跨不同網站比對前幾條證據，找出互相印證數與實質矛盾
    public static func auditStance(question: String, evidence: [(text: String, host: String)]) -> StanceAudit {
        guard let thinker = ThinkerNet.shared, evidence.count >= 2 else {
            return StanceAudit(agreeCount: 0, complementCount: 0, conflictCount: 0, conflictPair: nil)
        }
        let top = Array(evidence.prefix(6))
        var agree = 0, comp = 0, conf = 0
        var bestConf: (score: Float, a: String, hostA: String, b: String, hostB: String)?
        for i in 0..<top.count {
            for j in (i + 1)..<top.count {
                guard top[i].host != top[j].host else { continue }
                guard let st = thinker.compareStance(question: question, a: top[i].text, b: top[j].text) else { continue }
                if st.label == "agree" && st.agree >= 0.58 {
                    agree += 1
                } else if st.label == "conflict" && st.conflict >= 0.62 {
                    conf += 1
                    if bestConf == nil || st.conflict > bestConf!.score {
                        bestConf = (st.conflict, top[i].text, top[i].host, top[j].text, top[j].host)
                    }
                } else if st.label == "complement" && st.complement >= 0.55 {
                    comp += 1
                }
            }
        }
        return StanceAudit(
            agreeCount: agree,
            complementCount: comp,
            conflictCount: conf,
            conflictPair: bestConf.map { ($0.a, $0.hostA, $0.b, $0.hostB) }
        )
    }

    /// 對從多網站抓到的原始句子，結合 ThinkerNet.verifyEvidence 與權威來源加權排序並濾掉廣告/離題雜訊
    private static func rankEvidence(question: String, raw: [(text: String, host: String, url: String)], maxKeep: Int = 6) -> [(text: String, host: String, url: String, score: Float, direct: Float)] {
        let thinker = ThinkerNet.shared
        var out: [(text: String, host: String, url: String, score: Float, direct: Float)] = []
        var seenText: [String] = []
        for item in raw {
            let clean = Synthesize.clean(item.text)
            guard clean.count >= 12, clean.count <= 140 else { continue }
            guard !seenText.contains(where: { Cite.similar($0, clean) }) else { continue }
            var sc: Float = isAuthoritative(item.host) ? 1.0 : 0.0
            var directP: Float = 0.5
            if let ev = thinker?.verifyEvidence(question: question, sentence: clean) {
                if (ev.label == "noise_fluff" && ev.noise >= 0.62) || (ev.label == "off_topic" && ev.offTopic >= 0.62) {
                    continue
                }
                directP = ev.direct
                sc += ev.direct * 4.5 + ev.supporting * 1.4 - ev.noise * 3.5 - ev.offTopic * 3.5
            } else {
                // 沒有 ThinkerNet 時保底用關鍵字重疊
                let terms = WebAgent.termSet(question)
                sc += Float(WebAgent.score(clean, terms)) * 0.8
            }
            seenText.append(clean)
            out.append((clean, item.host, item.url, sc, directP))
        }
        out.sort { $0.score > $1.score }
        // 每個網站最多留 2 句，鼓勵跨來源多樣性
        var perHost: [String: Int] = [:]
        var diverse: [(text: String, host: String, url: String, score: Float, direct: Float)] = []
        for x in out {
            if (perHost[x.host] ?? 0) >= 2 { continue }
            perHost[x.host, default: 0] += 1
            diverse.append(x)
            if diverse.count >= maxKeep { break }
        }
        return diverse
    }

    private static func fetchSentences(queries: [String], lang L: Lang, maxPages: Int = 4) async -> (sentences: [(text: String, host: String, url: String)], hosts: [String], urls: [String], engines: [String: Int], pagesRead: Int) {
        let zh = L == .zh
        let answers = await withTaskGroup(of: WebSearch.Answer?.self) { g -> [WebSearch.Answer] in
            for q in queries {
                g.addTask { await WebAgent.within(9) { await WebSearch.search(q, lang: L, news: false, light: false) } ?? nil }
            }
            var out: [WebSearch.Answer] = []
            for await a in g { if let a { out.append(a) } }
            return out
        }
        var engines: [String: Int] = [:]
        var hits: [WebSearch.Hit] = []
        var seenURL = Set<String>()
        var rawSentences: [(text: String, host: String, url: String)] = []

        for a in answers {
            for (k, v) in a.engines { engines[k, default: 0] += v }
            for raw in a.hits {
                let u = WebSearch.normURL(raw.url)
                guard seenURL.insert(u).inserted else { continue }
                let h = zh ? WebSearch.Hit(title: WebStrategy.toTraditional(raw.title), snippet: WebStrategy.toTraditional(raw.snippet), url: raw.url, engine: raw.engine) : raw
                hits.append(h)
                let host = WebSearch.host(h.url)
                for s in WebAgent.sentences(h.snippet) { rawSentences.append((s, host, h.url)) }
            }
        }
        // 權威與非維基雜訊頁面優先開來讀全文
        let toRead = hits.sorted { (isAuthoritative(WebSearch.host($0.url)) ? 1 : 0) > (isAuthoritative(WebSearch.host($1.url)) ? 1 : 0) }
            .filter { !WebSearch.isWiki($0.url) }
            .prefix(maxPages)
        let pages = await withTaskGroup(of: (WebSearch.Hit, String?).self) { g -> [(WebSearch.Hit, String)] in
            for h in toRead {
                g.addTask { (h, await WebAgent.within(6) { await WebSearch.pageText(h.url, L) } ?? nil) }
            }
            var out: [(WebSearch.Hit, String)] = []
            for await (h, t) in g { if let t { out.append((h, t)) } }
            return out
        }
        for (h, page) in pages {
            let text = zh ? WebStrategy.toTraditional(page) : page
            let host = WebSearch.host(h.url)
            for s in WebAgent.sentences(text).prefix(40) { rawSentences.append((s, host, h.url)) }
        }
        let hosts = WebAgent.orderedUnique(hits.map { WebSearch.host($0.url) })
        let urls = hits.map(\.url)
        return (rawSentences, hosts, urls, engines, pages.count)
    }

    private static func stepHint(_ question: String, precomputed: ThinkerNet.StepPlan? = nil) -> String {
        guard let plan = precomputed ?? ThinkerNet.shared?.planSteps(question), !plan.active.isEmpty else { return "" }
        return "（步驟：" + plan.active.prefix(3).map(\.labelZh).joined(separator: " → ") + "）"
    }

    // MARK: - Workflow 1: Multi-Hop Bridge Reasoning

    static func solveMultiHop(_ plan: MultiHopPlan, original question: String, lang L: Lang, progress: (@Sendable (String) -> Void)?) async -> WebAgent.Result? {
        guard L == .zh else { return nil }
        progress?("① 思考拆解（多步驟推理）：先查「\(plan.hop1Query)」，再推導後續問題…")
        let hop1 = await WebAgent.run(plan.hop1Query, lang: L, briefOnly: true, progress: nil)
        guard hop1.found else { return nil }
        guard let bridge = extractBridgeEntity(from: hop1, root: plan.root, relation: plan.relation) else { return nil }

        let hop2Query = "\(bridge)\(plan.hop2Tail)"
        progress?("② 第一步查出「\(plan.root)的\(plan.relation)」是「\(bridge)」，接著查「\(hop2Query)」並比對多來源…")
        let hop2 = await WebAgent.run(hop2Query, lang: L, progress: nil)
        guard hop2.found else { return nil }

        let ansBody = WebAgent.plain(hop2.text)
        let hosts1 = SelfTuning.hosts(in: hop1.text)
        let hosts2 = SelfTuning.hosts(in: hop2.text)
        let allHosts = WebAgent.orderedUnique(hosts1 + hosts2)

        var t = "📌 回答\n" + ansBody
        t += "\n\n🧠 思考過程\(stepHint(question))：\n"
        t += "① 先查出「\(plan.root)的\(plan.relation)」是 **\(bridge)**" + (hosts1.first.map { "（\($0)）" } ?? "") + "\n"
        t += "② 再以「\(bridge)」追查「\(plan.hop2Tail)」，跨站比對得出結論。"
        if !allHosts.isEmpty { t += "\n來源：" + allHosts.prefix(4).joined(separator: "、") }

        var eng = hop1.engines
        for (k, v) in hop2.engines { eng[k, default: 0] += v }
        let card = FortuneCard(title: "多步驟推理查證", headline: "\(plan.root) → \(bridge)", details: [
            "① \(plan.hop1Query) → \(bridge)",
            "② \(hop2Query)"
        ], link: hop2.card?.link ?? hop1.card?.link)
        var res = WebAgent.Result(text: t, card: card, found: true, engines: eng)
        res.answered = hop2.answered
        res.confident = hop2.confident
        res.evidence = Array(hop1.evidence.prefix(2)) + Array(hop2.evidence.prefix(4))
        res.shortAnswer = hop2.shortAnswer
        return res
    }

    private static func extractBridgeEntity(from hop1: WebAgent.Result, root: String, relation: String) -> String? {
        let candidates: [String] = [hop1.shortAnswer ?? ""] + [WebAgent.plain(hop1.text)]
        for raw in candidates where !raw.isEmpty {
            let cleaned = raw
                .replacingOccurrences(of: #"^(?:答案[:：]?|是|為)"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: " 「」『』《》()（），,。；;：:"))
            // 短答案本身就是精確實體（例如「張忠謀」「諫山創」「富士山」）
            if cleaned.count >= 2, cleaned.count <= 14, !cleaned.contains("，"), !cleaned.contains("。"), cleaned != root {
                return cleaned
            }
            // 從句子裡抽「X的創辦人是Y」「首都為Y」
            let pat = #"(?:是|為|即|乃|叫做|名為)[「『]?([\p{Han}A-Za-z0-9·・\.]{2,14})[」』]?"#
            let genericBridge = ["一個", "一種", "某個", "哪裡", "什麼"]
            if let m = Understanding.match(raw, pat) {
                let cand = m[1].trimmingCharacters(in: .whitespaces)
                if cand.count >= 2, cand != root, !cand.contains(relation),
                   !genericBridge.contains(where: { cand.hasPrefix($0) }) {
                    return cand
                }
            }
        }
        return nil
    }

    // MARK: - Workflow 2: Qualitative A vs B Comparison Thinking

    static func solveComparison(_ plan: ComparePlan, original question: String, lang L: Lang, progress: (@Sendable (String) -> Void)?) async -> WebAgent.Result? {
        guard L == .zh else { return nil }
        progress?("① 思考拆解（多面向比較）：同時搜尋「\(plan.a) vs \(plan.b)」與雙方優缺點，跨站比對…")
        let queries = [
            "\(plan.a) \(plan.b) 比較 差異 \(plan.aspect)",
            "\(plan.a) 優點 缺點 評價",
            "\(plan.b) 優點 缺點 評價"
        ]
        let fetched = await fetchSentences(queries: queries, lang: L, maxPages: 4)
        guard !fetched.sentences.isEmpty else { return nil }

        progress?("② 正在閱讀 \(fetched.pagesRead) 個網頁並用思考模型檢驗雙方證據與觀點分歧…")
        let directBoth = rankEvidence(
            question: question,
            raw: fetched.sentences.filter { $0.text.contains(plan.a) && $0.text.contains(plan.b) },
            maxKeep: 3
        )
        let onlyA = rankEvidence(
            question: "\(plan.a)的優點與缺點評價是什麼？",
            raw: fetched.sentences.filter { $0.text.contains(plan.a) && !$0.text.contains(plan.b) },
            maxKeep: 3
        )
        let onlyB = rankEvidence(
            question: "\(plan.b)的優點與缺點評價是什麼？",
            raw: fetched.sentences.filter { $0.text.contains(plan.b) && !$0.text.contains(plan.a) },
            maxKeep: 3
        )
        guard !directBoth.isEmpty || (!onlyA.isEmpty && !onlyB.isEmpty) else { return nil }

        let allEv = (directBoth + onlyA + onlyB).map { ($0.text, $0.host) }
        let stance = auditStance(question: question, evidence: allEv)
        let citedHosts = WebAgent.orderedUnique(allEv.map(\.1))

        var t = "📌 比較整理（\(plan.a) vs \(plan.b)）\n"
        if let top = directBoth.first {
            t += top.text + "（\(top.host)）"
            for extra in directBoth.dropFirst().prefix(1) {
                t += "\n" + extra.text + "（\(extra.host)）"
            }
        } else {
            t += "兩者各有側重，整理多方實測與評價重點如下："
        }
        if !onlyA.isEmpty {
            t += "\n\n【\(plan.a) 重點】\n" + onlyA.prefix(2).map { "• \($0.text)（\($0.host)）" }.joined(separator: "\n")
        }
        if !onlyB.isEmpty {
            t += "\n\n【\(plan.b) 重點】\n" + onlyB.prefix(2).map { "• \($0.text)（\($0.host)）" }.joined(separator: "\n")
        }
        if let cp = stance.conflictPair {
            t += "\n\n⚠️ 不同來源觀點有分歧：\n• \(cp.a)（\(cp.hostA)）\n• \(cp.b)（\(cp.hostB)）"
        }
        t += "\n\n🧠 思考過程\(stepHint(question))：拆解成雙向比較 → 查訪 \(fetched.hosts.count) 個網站（詳讀 \(fetched.pagesRead) 頁）→ 過濾雜訊保留 \(allEv.count) 條有效證據"
        if stance.agreeCount > 0 { t += "，有 \(stance.agreeCount) 組跨站說法互相印證" }
        else if stance.complementCount > 0 { t += "，雙方重點互補" }
        t += "。"
        t += "\n來源：" + citedHosts.prefix(4).joined(separator: "、")

        let card = FortuneCard(title: "多網站比較分析", headline: "\(plan.a) vs \(plan.b)",
                               details: Array(fetched.urls.prefix(4)).map { WebSearch.host($0) }, link: fetched.urls.first)
        var res = WebAgent.Result(text: t, card: card, found: true, engines: fetched.engines)
        res.answered = true
        res.confident = citedHosts.count >= 2 && stance.conflictCount == 0
        res.evidence = allEv.prefix(6).map { "\($0.0)（\($0.1)）" }
        return res
    }

    // MARK: - Workflow 3: Scientific / Rumor Fact-Check Thinking

    static func solveFactCheck(_ question: String, lang L: Lang, progress: (@Sendable (String) -> Void)?) async -> WebAgent.Result? {
        guard L == .zh else { return nil }
        let core = Understanding.clean(question)
            .replacingOccurrences(of: #"(?:聽說|網路說|有人說|謠傳|請問|幫我查證|是真的嗎|是真的還是謠言|有這回事嗎|嗎)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard core.count >= 4 else { return nil }

        progress?("① 思考拆解（事實查證）：搜尋醫學／科學與事實查核機構資料，多來源交叉比對…")
        let queries = [
            core + " 事實查核 闢謠",
            core + " 醫師 專家 科學根據"
        ]
        let fetched = await fetchSentences(queries: queries, lang: L, maxPages: 4)
        guard !fetched.sentences.isEmpty else { return nil }

        progress?("② 正在檢驗 \(fetched.pagesRead) 個網頁的論述品質並比對各來源立場是否一致…")
        let ranked = rankEvidence(question: question, raw: fetched.sentences, maxKeep: 5)
        guard let lead = ranked.first, lead.direct >= 0.40 || isAuthoritative(lead.host) else { return nil }

        let evPairs = ranked.map { ($0.text, $0.host) }
        let stance = auditStance(question: question, evidence: evPairs)
        let citedHosts = WebAgent.orderedUnique(ranked.map(\.host))

        // 統計權威來源的澄清 vs 證實傾向
        let negCues = ["不會", "並非", "沒有根據", "沒有科學根據", "謠言", "闢謠", "誤解", "無關", "無效", "無毒", "並不會", "沒這回事"]
        let posCues = ["確實會", "真的會", "會導致", "容易造成", "有害", "有毒", "會增加風險", "證實會", "的確會"]
        var negVotes = 0, posVotes = 0
        for item in ranked.prefix(4) {
            let w = isAuthoritative(item.host) ? 2 : 1
            let isNeg = negCues.contains { item.text.contains($0) }
            let isPos = posCues.contains { item.text.contains($0) } && !isNeg
            if isNeg { negVotes += w }
            else if isPos { posVotes += w }
        }
        let verdictHead: String
        if stance.conflictCount > 0 && negVotes > 0 && posVotes > 0 {
            verdictHead = "⚠️ 查證結果：不同來源說法有條件差異，需視情況判斷。"
        } else if negVotes > posVotes {
            verdictHead = "✅ 查證結論：多數權威與科學資料指出「並不會／屬於迷思」。"
        } else if posVotes > negVotes {
            verdictHead = "⚠️ 查證結論：多數專家與資料指出「確實有可能／需留意風險」。"
        } else {
            verdictHead = "📌 查證整理："
        }

        var t = "📌 回答\n\(verdictHead)\n\(lead.text)（\(lead.host)）"
        let extras = ranked.dropFirst().prefix(2)
        if !extras.isEmpty {
            t += "\n\n【跨來源佐證與補充】\n" + extras.map { "• \($0.text)（\($0.host)）" }.joined(separator: "\n")
        }
        if let cp = stance.conflictPair {
            t += "\n\n⚠️ 不同來源說法不一：\n• \(cp.a)（\(cp.hostA)）\n• \(cp.b)（\(cp.hostB)）"
        }
        t += "\n\n🧠 思考過程\(stepHint(question))：判定為事實查證題 → 查訪 \(fetched.hosts.count) 個網站（詳讀 \(fetched.pagesRead) 頁）→ 篩出 \(ranked.count) 條高關聯證據"
        if stance.agreeCount > 0 { t += "，\(stance.agreeCount) 組跨站來源互相印證" }
        if stance.conflictCount > 0 { t += "，偵測到 \(stance.conflictCount) 組觀點分歧並已並列呈現" }
        t += "。"
        t += "\n來源：" + citedHosts.prefix(4).joined(separator: "、")

        let card = FortuneCard(title: "事實查證比對", headline: core,
                               details: Array(fetched.urls.prefix(4)).map { WebSearch.host($0) }, link: fetched.urls.first)
        var res = WebAgent.Result(text: t, card: card, found: true, engines: fetched.engines)
        res.answered = true
        res.confident = citedHosts.count >= 2 && stance.conflictCount == 0
        res.evidence = ranked.map { "\($0.text)（\($0.host)）" }
        return res
    }

    // MARK: - Workflow 4: Structured How-To / Step Distillation

    public static func solveHowTo(_ question: String, stepPlan: ThinkerNet.StepPlan?, lang L: Lang, progress: (@Sendable (String) -> Void)?) async -> WebAgent.Result? {
        guard L == .zh else { return nil }
        let core = Understanding.clean(question)
            .replacingOccurrences(of: #"(?:請問一下|請問|推薦什麼方法|怎麼|如何|要準備什麼|嗎|？|\?)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard core.count >= 2 else { return nil }

        progress?("① 思考拆解（步驟彙整）：搜尋具體流程與實作指南，過濾 FAQ 與廣告…")
        let queries = [
            core + " 步驟 方法 攻略",
            core + " 準備 注意事項 推薦"
        ]
        let fetched = await fetchSentences(queries: queries, lang: L, maxPages: 4)
        guard !fetched.sentences.isEmpty else { return nil }

        let ranked = rankEvidence(question: question, raw: fetched.sentences, maxKeep: 8)
        let steps = ranked.compactMap { item -> (text: String, host: String)? in
            let cleaned = Cite.stripFAQPrefix(item.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.count >= 12, !Cite.isQuestionEcho(cleaned),
                  Synthesize.actionable(cleaned) || !Synthesize.isMeta(cleaned) else { return nil }
            let clipped = Cite.step(cleaned, limit: 64)
            guard clipped.count >= 10 else { return nil }
            return (clipped, item.host)
        }
        guard steps.count >= 3 else { return nil }

        let chosen = Array(steps.prefix(5))
        let marks = ["①", "②", "③", "④", "⑤"]
        let citedHosts = WebAgent.orderedUnique(chosen.map(\.host))
        var t = "綜合 \(citedHosts.count) 個網站的建議，重點步驟如下：\n"
        t += chosen.enumerated().map { "\(marks[$0.offset]) \($0.element.text)（\($0.element.host)）" }.joined(separator: "\n")
        t += "\n\n🧠 思考過程\(stepHint(question, precomputed: stepPlan))：查訪 \(fetched.hosts.count) 個網站（詳讀 \(fetched.pagesRead) 頁），篩出 \(chosen.count) 個具體步驟。"
        t += "\n來源：" + citedHosts.prefix(4).joined(separator: "、")

        let card = FortuneCard(title: "步驟重點整理", headline: core,
                               details: Array(fetched.urls.prefix(4)).map { WebSearch.host($0) }, link: fetched.urls.first)
        var res = WebAgent.Result(text: t, card: card, found: true, engines: fetched.engines)
        res.answered = true
        res.confident = citedHosts.count >= 2
        res.evidence = chosen.map { "\($0.text)（\($0.host)）" }
        return res
    }
}
