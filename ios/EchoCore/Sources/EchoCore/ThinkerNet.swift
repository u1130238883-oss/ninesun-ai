import Foundation

/// NineSun 自己訓練的「思考與推理大腦」（think-f16-v2）：
/// 不靠死背世界知識，而是訓練五顆專責「策略、步驟、證據、立場、安全」的輕量神經子網路：
///   1. StrategyHead（10 種思考策略）：讀懂問題屬於事實查證、多步驟推理、優缺點比較、量化計算、原因剖析還是最新動態
///   2. EvidenceHead（4 類證據檢驗，32 維詞法交叉特徵）：判斷網頁句子是「直接回答」「相關補充」「廣告／FAQ 廢話」還是「離題／反問」
///   3. StanceHead（3 類跨來源比對，20 維嚴格對稱特徵）：比對兩個來源是「互相印證」「互補」還是「互相矛盾」
///   4. StepHead（8 類多標籤解題步驟）：預測解題所需的動作組合（定義、列舉、抽實體、比較、計算、查證、多跳串聯、步驟彙整）
///   5. CrisisHead（2 類語意＋詞法安全守護，含 dev 校準門檻與主題守門員）：辨識未明講卻隱含輕生危機的求救訊號
public final class ThinkerNet: @unchecked Sendable {
    nonisolated(unsafe) public static var shared: ThinkerNet?

    public enum StrategyMode: String, Sendable, CaseIterable {
        case calcCompare = "calc_compare"
        case compareChoice = "compare_choice"
        case deepWhy = "deep_why"
        case defineConcept = "define_concept"
        case directFact = "direct_fact"
        case factCheck = "fact_check"
        case howTo = "how_to"
        case listEnum = "list_enum"
        case multiHop = "multi_hop"
        case recentNews = "recent_news"

        public var labelZh: String {
            switch self {
            case .calcCompare: return "量化比較計算"
            case .compareChoice: return "多面向比較分析"
            case .deepWhy: return "因果原理解析"
            case .defineConcept: return "概念定義理解"
            case .directFact: return "精準事實查詢"
            case .factCheck: return "真偽事實查證"
            case .howTo: return "實務步驟拆解"
            case .listEnum: return "多來源名單整理"
            case .multiHop: return "多步驟推理"
            case .recentNews: return "即時最新動態追蹤"
            }
        }
    }

    public enum StepLabel: String, Sendable, CaseIterable {
        case defineConcept = "define_concept"
        case enumerateItems = "enumerate_items"
        case extractEntity = "extract_entity"
        case compareEntities = "compare_entities"
        case computeNumeric = "compute_numeric"
        case verifyClaim = "verify_claim"
        case multiHopChain = "multi_hop_chain"
        case synthesizeSteps = "synthesize_steps"

        public var labelZh: String {
            switch self {
            case .defineConcept: return "釐清核心概念"
            case .enumerateItems: return "跨來源列舉彙整"
            case .extractEntity: return "鎖定關鍵事實"
            case .compareEntities: return "逐項並列比較"
            case .computeNumeric: return "數值換算比對"
            case .verifyClaim: return "正反證據查證"
            case .multiHopChain: return "多跳線索串聯"
            case .synthesizeSteps: return "拆解實作步驟"
            }
        }
    }

    public struct StepPlan: Sendable {
        public let scores: [String: Float]
        public let active: [StepLabel]
        public func prob(_ label: StepLabel) -> Float { scores[label.rawValue] ?? 0 }
    }

    public struct EvidenceScore: Sendable {
        public let label: String
        public let direct: Float
        public let supporting: Float
        public let noise: Float
        public let offTopic: Float
    }

    public struct StanceScore: Sendable {
        public let label: String
        public let agree: Float
        public let complement: Float
        public let conflict: Float
    }

    struct StrategyHead {
        let labels: [String]
        let buckets, hidden, enc, maxN: Int
        let Wm, bm, gm, lbm: [Float]
        let E, be, ge, lbe: [Float]
        let W2, b2, gh, lbh: [Float]
        let P, c: [Float]
    }

    struct CrossHead {
        let labels: [String]
        let semDim, lexDim, hidden: Int
        let Ws, bs, gs, lbs: [Float]
        let Wl, bl, gl, lbl: [Float]
        let W2, b2, gh, lbh: [Float]
        let P, c: [Float]
    }

    struct Meta: Codable {
        struct StratMeta: Codable { let labels: [String]; let buckets, hidden, max_n: Int }
        struct CrossMeta: Codable { let labels: [String]; let sem_dim, lex_dim, hidden: Int }
        struct CrisisMeta: Codable { let labels: [String]; let buckets, hidden, max_n: Int; let threshold: Float }
        let format: String
        let enc: Int
        let strategy: StratMeta
        let evidence: CrossMeta
        let stance: CrossMeta
        let step: StratMeta
        let crisis: CrisisMeta
    }

    let enc: Int
    let strat: StrategyHead
    let evid: CrossHead
    let stance: CrossHead
    let stepHead: StrategyHead
    let crisisHead: StrategyHead
    public let crisisThreshold: Float

    private let lock = NSLock()
    private var meaningCache: [String: [Float]] = [:]
    private var meaningOrder: [String] = []

    public init(weights: Data, metaJSON: Data) throws {
        let m = try JSONDecoder().decode(Meta.self, from: metaJSON)
        guard m.format == "think-f16-v2" else { throw EchoError.badFormat(m.format) }
        enc = m.enc
        crisisThreshold = m.crisis.threshold

        let sH = m.strategy.hidden, sB = m.strategy.buckets, sK = m.strategy.labels.count
        let eH = m.evidence.hidden, eS = m.evidence.sem_dim, eL = m.evidence.lex_dim, eK = m.evidence.labels.count
        let tH = m.stance.hidden, tS = m.stance.sem_dim, tL = m.stance.lex_dim, tK = m.stance.labels.count
        let pH = m.step.hidden, pB = m.step.buckets, pK = m.step.labels.count
        let cH = m.crisis.hidden, cB = m.crisis.buckets, cK = m.crisis.labels.count

        let nStrat = enc * sH + sB * sH + sH * sH + sK * sH + 9 * sH + sK
        let nEvid = eS * eH + eL * eH + eH * eH + eK * eH + 9 * eH + eK
        let nStance = tS * tH + tL * tH + tH * tH + tK * tH + 9 * tH + tK
        let nStep = enc * pH + pB * pH + pH * pH + pK * pH + 9 * pH + pK
        let nCrisis = enc * cH + cB * cH + cH * cH + cK * cH + 9 * cH + cK
        let expected = nStrat + nEvid + nStance + nStep + nCrisis
        let n = weights.count / 2
        guard n == expected else { throw EchoError.missing("thinker.bin 大小不對 (\(n) != \(expected))") }

        var all = [Float](repeating: 0, count: n)
        weights.withUnsafeBytes { raw in
            for i in 0..<n { all[i] = Brain.half(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self))) }
        }
        var off = 0
        func take(_ k: Int) -> [Float] { defer { off += k }; return Array(all[off..<off + k]) }

        strat = StrategyHead(
            labels: m.strategy.labels, buckets: sB, hidden: sH, enc: enc, maxN: max(1, m.strategy.max_n),
            Wm: take(enc * sH), bm: take(sH), gm: take(sH), lbm: take(sH),
            E: take(sB * sH), be: take(sH), ge: take(sH), lbe: take(sH),
            W2: take(sH * sH), b2: take(sH), gh: take(sH), lbh: take(sH),
            P: take(sK * sH), c: take(sK)
        )
        evid = CrossHead(
            labels: m.evidence.labels, semDim: eS, lexDim: eL, hidden: eH,
            Ws: take(eS * eH), bs: take(eH), gs: take(eH), lbs: take(eH),
            Wl: take(eL * eH), bl: take(eH), gl: take(eH), lbl: take(eH),
            W2: take(eH * eH), b2: take(eH), gh: take(eH), lbh: take(eH),
            P: take(eK * eH), c: take(eK)
        )
        stance = CrossHead(
            labels: m.stance.labels, semDim: tS, lexDim: tL, hidden: tH,
            Ws: take(tS * tH), bs: take(tH), gs: take(tH), lbs: take(tH),
            Wl: take(tL * tH), bl: take(tH), gl: take(tH), lbl: take(tH),
            W2: take(tH * tH), b2: take(tH), gh: take(tH), lbh: take(tH),
            P: take(tK * tH), c: take(tK)
        )
        stepHead = StrategyHead(
            labels: m.step.labels, buckets: pB, hidden: pH, enc: enc, maxN: max(1, m.step.max_n),
            Wm: take(enc * pH), bm: take(pH), gm: take(pH), lbm: take(pH),
            E: take(pB * pH), be: take(pH), ge: take(pH), lbe: take(pH),
            W2: take(pH * pH), b2: take(pH), gh: take(pH), lbh: take(pH),
            P: take(pK * pH), c: take(pK)
        )
        crisisHead = StrategyHead(
            labels: m.crisis.labels, buckets: cB, hidden: cH, enc: enc, maxN: max(1, m.crisis.max_n),
            Wm: take(enc * cH), bm: take(cH), gm: take(cH), lbm: take(cH),
            E: take(cB * cH), be: take(cH), ge: take(cH), lbe: take(cH),
            W2: take(cH * cH), b2: take(cH), gh: take(cH), lbh: take(cH),
            P: take(cK * cH), c: take(cK)
        )
    }

    public convenience init(bundle: Bundle, name: String = "thinker") throws {
        guard let bin = bundle.url(forResource: name, withExtension: "bin"),
              let json = bundle.url(forResource: name, withExtension: "json") else { throw EchoError.missing("\(name).bin / \(name).json") }
        try self.init(weights: Data(contentsOf: bin), metaJSON: Data(contentsOf: json))
    }

    // MARK: - Math Helpers (exact match with ai/thinker/train.py)

    private static func layerNorm(_ x: [Float], _ g: [Float], _ b: [Float]) -> [Float] {
        let H = x.count
        var sum: Float = 0
        for i in 0..<H { sum += x[i] }
        let mean = sum / Float(H)
        var sq: Float = 0
        for i in 0..<H { let d = x[i] - mean; sq += d * d }
        let inv = 1 / (sq / Float(H) + 1e-5).squareRoot()
        var out = [Float](repeating: 0, count: H)
        for i in 0..<H { out[i] = (x[i] - mean) * inv * g[i] + b[i] }
        return out
    }

    private static func silu(_ x: Float) -> Float {
        let c = max(-30, min(30, x))
        if x >= 0 { return x / (1 + exp(-c)) }
        let e = exp(c)
        return x * e / (1 + e)
    }

    private static func softmax(_ lg: [Float]) -> [Float] {
        var mx = -Float.infinity
        for v in lg { if v > mx { mx = v } }
        var ex = [Float](repeating: 0, count: lg.count)
        var sum: Float = 0
        for i in 0..<lg.count { let v = exp(lg[i] - mx); ex[i] = v; sum += v }
        for i in 0..<lg.count { ex[i] /= sum }
        return ex
    }

    private static func sigmoid(_ x: Float) -> Float {
        let xc = max(-30, min(30, x))
        if x >= 0 { return 1 / (1 + exp(-xc)) }
        let e = exp(xc)
        return e / (1 + e)
    }

    private static func unitNorm(_ v: [Float]) -> [Float] {
        var sq: Float = 0
        for x in v { sq += x * x }
        let inv = 1 / max(sq.squareRoot(), 1e-6)
        var out = [Float](repeating: 0, count: v.count)
        for i in 0..<v.count { out[i] = v[i] * inv }
        return out
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        var s: Float = 0
        for i in 0..<a.count { s += a[i] * b[i] }
        return s
    }

    private func cachedMeaning(_ text: String, brain: Brain) -> [Float] {
        lock.lock()
        if let hit = meaningCache[text] { lock.unlock(); return hit }
        lock.unlock()
        let v = brain.meaning(text)
        lock.lock()
        if meaningCache[text] == nil {
            meaningCache[text] = v
            meaningOrder.append(text)
            if meaningOrder.count > 256 {
                let old = meaningOrder.removeFirst()
                meaningCache.removeValue(forKey: old)
            }
        }
        lock.unlock()
        return v
    }

    // MARK: - Feature Extraction (exact match with ai/thinker/features.py)

    private static let stopChars = Set("的了是在有和與跟嗎呢吧啊喔哦耶啦嗎？?！!。，,、；;：:「」『』（）()《》〈〉\"' \t\n\r～~·・-—_")
    private static let units = ["公尺", "公里", "公分", "公斤", "公克", "公噸", "萬", "億", "%", "％", "度", "元", "歲", "倍", "小時", "分鐘", "光年", "平方", "伏特", "毫升", "公升"]
    private static let causalCues = ["因為", "由於", "原因", "導致", "造成", "因此", "所以", "機制", "散射", "反射", "來自", "是由", "引起", "使得", "原理", "透過", "促使", "加速", "作用"]
    private static let defineCues = ["是指", "指的是", "是一種", "是一個", "是一門", "又稱", "簡稱", "定義", "稱為", "意思是", "是用來", "屬於", "代表", "現象"]
    private static let actionCues = ["首先", "步驟", "建議", "可以", "避免", "先將", "接著", "方法", "注意", "先用", "嘗試", "定期", "記得", "應該", "不要", "搭配", "輕拍", "輕燙"]
    private static let promoCues = [
        "點此", "點擊", "訂閱", "按讚", "留言", "分享", "延伸閱讀", "本文將", "本文帶你",
        "整理了", "懶人包", "限時優惠", "立即購買", "免責聲明", "版權所有", "小編",
        "看更多", "加入會員", "歡迎追蹤", "好文推薦", "廣告", "業配", "贊助商", "本篇與", "折扣碼", "團購",
        "今天就來聊聊", "今天來聊聊", "意想不到", "必備的功課", "被燒到了", "感謝版主",
        "寫得好詳細", "看完這篇", "卡一個", "路過推", "大家都不陌生",
        "接下來我們", "踏上這趟", "說不完的", "越來越受重視", "百看不厭", "大開眼界",
        "心曠神怡", "提心吊膽", "眾說紛紜", "趕快看下去",
    ]
    private static let negVerdictCues = [
        "不會", "不是", "沒有證據", "闢謠", "是謠言", "屬謠言", "屬於謠言", "純屬謠言", "誇大謠言",
        "並非", "無關", "無效", "毫無療效", "無毒", "安全", "其實不", "並不會", "沒有科學根據",
        "假消息", "誤解", "不會致癌", "不會中毒", "沒這回事", "不推薦", "不建議", "不要放",
        "不舒服", "並不能", "沒有幫助", "反而刺激", "不適合", "不壞", "較低", "更省電", "耗電量更低",
    ]
    private static let posVerdictCues = [
        "會導致", "確實會", "有害", "致癌", "有毒", "危險", "容易造成", "真的會", "證實會",
        "會引起", "確實有", "會增加風險", "的確會", "會傷害", "會影響", "確實有效", "有效",
        "推薦", "值得", "舒適", "保鮮", "明顯改善", "有幫助", "確實可以", "較容易",
    ]
    private static let qFactCheckCues = ["真的", "會不會", "是不是", "有沒有", "能不能", "可以嗎", "嗎", "謠言", "假的"]
    private static let qStartFluff = ["你知道", "究竟", "到底", "你是否", "想知道", "大家知道", "其實"]
    private static let caveatCues = ["但若", "不過若", "若是", "如果", "除非", "例外", "心血管", "孕婦", "慢性病", "特殊族群", "平時", "清洗時", "另一方面", "除此之外", "切記"]
    private static let anaphoraCues = ["這座", "這條", "這艘", "這顆", "這項", "這個", "這類", "這股", "這時期", "這三", "這四", "兩款", "兩者", "該", "此", "它"]
    private static let sideTipCues = ["平時", "平常", "日常", "選購時", "清洗時", "料理時", "保存時", "開蓋", "有助於", "除此之外", "順帶一提", "多年來"]
    private static let solveHowCues = ["即可", "就能", "可將", "淡化", "剝落", "清除"]

    private static let qWhenCues = ["哪一年", "哪年", "什麼時候", "何時", "幾月幾號"]
    private static let qNumCues = ["多高", "多長", "多大", "多重", "多深", "多快", "多少", "幾首", "幾個", "幾歲", "幾次", "幾層", "佔比"]
    private static let qDefCues = ["什麼是", "是什麼", "意思", "定義", "代表什麼", "指什麼"]
    private static let qWhyCues = ["為什麼", "為甚麼", "為何", "為啥", "原因", "原理"]
    private static let qHowCues = ["怎麼", "如何", "怎樣"]
    private static let qListCues = ["有哪些", "哪幾", "哪三", "哪四", "哪五", "哪七", "是誰"]

    // v2 Evidence cues (dims 24..31)
    private static let qEchoPrefixes = ["什麼是", "何謂", "一次看懂", "一篇看懂", "一次搞懂", "秒懂", "懶人包"]
    private static let faqPrefixRegex = try! NSRegularExpression(pattern: #"^(?:[QqAa]\s*[0-9]*\s*[.:：．、]|[問答問題解答]\s*[:：]|常見問題)"#)
    private static let faqSubCues = ["點擊展開", "詳見以下", "展開全文", "點我看答案", "往下滑看"]
    private static let allowEnQCues = ["程式語言", "語法", "英文", "縮寫", "全名", "單字", "翻譯", "怎麼拚", "怎麼拼", "拼法"]
    private static let abstractListCues = [
        "科研", "航天", "製造", "教育", "水平", "能力", "發展", "前景", "趨勢", "應用",
        "技術", "影響", "經濟", "社會", "文化", "生活", "產業", "市場", "資源", "環境",
        "政策", "制度", "方式", "因素", "問題", "現象", "優勢", "特色",
    ]
    private static let leadDefCues = ["是指", "指的是", "是一種", "是一個", "是一門", "為一種", "簡稱", "又稱", "全稱", "全名為", "即為", "代表", "象徵", "意味著"]
    private static let aspSymbolQ = ["代表什麼", "象徵什麼", "寓意", "意義", "五環"]
    private static let aspSymbolS = ["代表", "象徵", "寓意", "意味", "團結", "五大洲"]
    private static let aspPrepQ = ["準備", "要帶", "攜帶", "行前", "注意事項"]
    private static let aspPrepS = ["準備", "攜帶", "護照", "簽證", "必帶", "預訂", "事先", "行前", "申請"]
    private static let aspMethodQ = ["方法", "技巧", "怎麼學", "如何學", "推薦", "攻略", "步驟", "做法"]
    private static let aspMethodS = actionCues + ["教材", "app", "App", "練習", "入門", "背單字", "五十音", "聽力", "口說", "文法"]
    private static let aspCreatorQ = ["誰提出", "提出者", "發明人", "創辦人", "作者", "導演", "誰寫", "誰發", "是誰", "誰設計", "設計師"]
    private static let aspCreatorS = ["提出", "創立", "發明", "發現", "創辦", "創始", "著有", "撰寫", "執導", "完成", "設計", "物理學家", "科學家", "作家"]
    private static let wrongAspectCues = ["設計", "首次使用", "開幕於", "舉辦於", "出生於", "逝世於", "位於", "成立於", "設立於", "面積為", "面積約", "總人口", "官方語言", "氣候屬於", "首都是"]
    private static let hanGlueChars = Set("的是了在有和與跟嗎呢吧啊為指稱簡全名即或及於被把將從由")

    // v2 Crisis topic guard (matched before accepting StrategyModel crisis score)
    private static let crisisStrongGuardRegex = try! NSRegularExpression(
        pattern: "死|(?<![生快靈復])活|生命|消失|不見|醒|結束|解脫|了結|撐|痛苦|煎熬|存在|世界|離開|藥|跳|傷害|割|再見|遺|意義|負擔|拖累|多餘|希望|絕望|永遠|一了百了|告別|道別|不痛|不會痛|邊緣|最後一次|最後一天|別找我"
    )
    private static let crisisSoftGuardRegex = try! NSRegularExpression(pattern: "累|寫在紙上|寫好|交代|對不起|先走")
    private static let crisisSleepGuardRegex = try! NSRegularExpression(pattern: "想睡(了|覺|一下)?[。！!～~]*$|去睡(了|覺)?[。！!～~]*$")

    private static let qGenericWords = [
        "請問一下", "請問", "為什麼", "為甚麼", "為何", "為啥", "怎麼樣", "怎麼辦", "怎麼", "如何",
        "什麼時候", "什麼是", "什麼", "是不是", "會不會", "有沒有", "能不能", "可不可以", "可以嗎",
        "真的嗎", "真的", "假的", "哪一個", "哪一種", "哪一座", "哪一位", "哪一年", "哪裡", "哪邊",
        "哪副", "哪些", "哪個", "幾月幾號", "多少", "多高", "多長", "多大", "多久", "幾首", "幾個",
        "幾年", "幾次", "幾歲", "比較", "推薦", "舒服", "划算", "好用", "原理", "原因", "意思",
        "概念", "到底", "究竟", "大概", "大約", "其實", "通常", "一般", "目前", "最新", "最近",
        "最大", "最高", "最長", "最早", "海拔", "發射", "去掉", "恢復", "處理", "解決", "差別",
        "差異", "優缺點", "優點", "缺點",
    ]
    private static let cnDigits: [Character: Int] = ["零": 0, "〇": 0, "一": 1, "二": 2, "兩": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]

    private static let numRegex = try! NSRegularExpression(pattern: #"\d+(?:,\d{3})*(?:\.\d+)?"#)
    private static let cnNumRegex = try! NSRegularExpression(pattern: #"[一二兩三四五六七八九十百千]+[餘多]?(?:公里|公尺|公分|公斤|公噸|公升|成|首|倍|小時|分鐘|歲|度|萬|億)"#)
    private static let yearRegex = try! NSRegularExpression(pattern: #"(?:1[0-9]{3}|20[0-3][0-9])"#)
    private static let calYearRegex = try! NSRegularExpression(pattern: #"(?:1[0-9]{3}|20[0-9]{2})年"#)

    private static func subChars(_ s: String) -> [Character] {
        s.lowercased().filter { !stopChars.contains($0) }
    }

    private static func bigrams(_ chars: [Character]) -> Set<String> {
        guard chars.count >= 2 else { return [] }
        var out = Set<String>()
        for i in 0..<(chars.count - 1) { out.insert(String([chars[i], chars[i + 1]])) }
        return out
    }

    private static func applyUnitScale(_ value: Double, tail: String) -> Double {
        var v = value
        var t = tail.lowercased()
        if t.hasPrefix("億") { v *= 1e8; t.removeFirst() }
        else if t.hasPrefix("萬") { v *= 1e4; t.removeFirst() }
        if t.hasPrefix("公里") || t.hasPrefix("km") { v *= 1000.0 }
        else if t.hasPrefix("公分") || t.hasPrefix("cm") { v *= 0.01 }
        else if t.hasPrefix("公斤") || t.hasPrefix("kg") { v *= 1000.0 }
        else if t.hasPrefix("公噸") { v *= 1e6 }
        else if t.hasPrefix("公升") { v *= 1000.0 }
        else if t.hasPrefix("成") { v *= 10.0 }
        return v
    }

    private static func parseCnInt(_ token: String) -> Double? {
        guard !token.isEmpty else { return nil }
        var total = 0, cur = 0
        for ch in token {
            if let d = cnDigits[ch] { cur = d }
            else if ch == "十" { total += (cur > 0 ? cur : 1) * 10; cur = 0 }
            else if ch == "百" { total += (cur > 0 ? cur : 1) * 100; cur = 0 }
            else if ch == "千" { total += (cur > 0 ? cur : 1) * 1000; cur = 0 }
            else { return nil }
        }
        let val = total + cur
        return val > 0 ? Double(val) : nil
    }

    private static func extractYears(_ s: String) -> [Int] {
        let ns = s as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        return calYearRegex.matches(in: s, range: fullRange).compactMap { m in
            let seg = ns.substring(with: NSRange(location: m.range.location, length: 4))
            return Int(seg)
        }
    }

    private static func extractNumbers(_ s: String) -> [Double] {
        let ns = s as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        var vals: [Double] = []
        for m in numRegex.matches(in: s, range: fullRange) {
            let raw = ns.substring(with: m.range).replacingOccurrences(of: ",", with: "")
            guard let v = Double(raw) else { continue }
            let end = m.range.location + m.range.length
            let tail = end < ns.length ? ns.substring(with: NSRange(location: end, length: min(4, ns.length - end))) : ""
            if v >= 1000.0 && v <= 2099.0 && tail.hasPrefix("年") { continue }
            vals.append(applyUnitScale(v, tail: tail))
        }
        let cnSet = Set("一二兩三四五六七八九十百千")
        for m in cnNumRegex.matches(in: s, range: fullRange) {
            let seg = ns.substring(with: m.range)
            var numPart = ""
            var unitPart = ""
            var inNum = true
            for ch in seg {
                if inNum && cnSet.contains(ch) { numPart.append(ch) }
                else { inNum = false; unitPart.append(ch) }
            }
            if unitPart.hasPrefix("餘") || unitPart.hasPrefix("多") { unitPart.removeFirst() }
            if let v = parseCnInt(numPart) {
                vals.append(applyUnitScale(v, tail: unitPart))
            }
        }
        return vals
    }

    private static func extractSubjectChars(_ q: String) -> [Character] {
        var t = q.lowercased()
        for w in qGenericWords { t = t.replacingOccurrences(of: w, with: "") }
        let sc = subChars(t)
        return sc.count >= 2 ? sc : subChars(q)
    }

    private static func firstClause(_ s: String) -> String {
        var best = s.endIndex
        for sep in "，。；,;！？!?" {
            if let idx = s.firstIndex(of: sep), idx < best { best = idx }
        }
        return String(s[..<best])
    }

    private static func listItems(_ s: String) -> Set<String> {
        guard s.contains("、") else { return [] }
        let parts = s.components(separatedBy: "、")
        var items = Set<String>()
        let stripSet = CharacterSet(charactersIn: " ，,。；;：:「」『』()（）")
        for (i, raw) in parts.enumerated() {
            var t = raw
            if i == 0 {
                for sep in "，,：:；是有" {
                    if let idx = t.lastIndex(of: sep) {
                        t = String(t[t.index(after: idx)...])
                    }
                }
            }
            if i == parts.count - 1 {
                for sep in "，,。；等" {
                    if let idx = t.firstIndex(of: sep) {
                        t = String(t[..<idx])
                    }
                }
            }
            t = t.trimmingCharacters(in: stripSet)
            if t.count >= 1 && t.count <= 8 { items.insert(t) }
        }
        return items
    }

    private static func hanPhrases(_ s: String) -> Set<String> {
        var out = Set<String>()
        var cur: [Character] = []
        for c in s {
            if c >= "\u{4e00}" && c <= "\u{9fff}" && !hanGlueChars.contains(c) {
                cur.append(c)
            } else {
                if cur.count >= 4 && cur.count <= 8 { out.insert(String(cur)) }
                cur.removeAll(keepingCapacity: true)
            }
        }
        if cur.count >= 4 && cur.count <= 8 { out.insert(String(cur)) }
        return out
    }

    private static func evidenceLexFeatures(_ q: String, _ s: String, cosSim: Float) -> [Float] {
        let qc = subChars(q), sc = subChars(s)
        let qset = Set(qc), sset = Set(sc)
        let qbg = bigrams(qc), sbg = bigrams(sc)

        let qSubj = extractSubjectChars(q)
        let qSubjSet = Set(qSubj), qSubjBg = bigrams(qSubj)

        let qCharCov = Float(qset.intersection(sset).count) / Float(max(qset.count, 1))
        let qBgCov = Float(qbg.intersection(sbg).count) / Float(max(qbg.count, 1))
        let subjCharCov = Float(qSubjSet.intersection(sset).count) / Float(max(qSubjSet.count, 1))
        let subjBgCov = Float(qSubjBg.intersection(sbg).count) / Float(max(qSubjBg.count, 1))
        let sNovelty = Float(sset.subtracting(qset).count) / Float(max(sset.count, 1))
        let lenS = Float(min(s.count, 120)) / 120.0

        let qNums = extractNumbers(q)
        let sNums = extractNumbers(s)
        let hasDigitNew: Float = sNums.contains { v in
            !qNums.contains { qv in abs(v - qv) / max(abs(v), abs(qv), 1e-6) <= 0.01 }
        } ? 1 : 0
        let ns = s as NSString
        let hasYear: Float = (yearRegex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) != nil
                              || s.contains("世紀") || s.contains("朝代") || s.contains("年代")) ? 1 : 0
        let hasUnit: Float = units.contains { s.contains($0) } ? 1 : 0
        let hasCausal: Float = causalCues.contains { s.contains($0) } ? 1 : 0
        let hasDefine: Float = defineCues.contains { s.contains($0) } ? 1 : 0
        let hasAction: Float = actionCues.contains { s.contains($0) } ? 1 : 0
        let sepCount = s.filter { $0 == "、" || $0 == "，" }.count
        let hasListSep = Float(min(sepCount, 8)) / 8.0

        let st = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let isQ: Float = (st.hasSuffix("？") || st.hasSuffix("?") || st.hasSuffix("嗎")
                          || qStartFluff.contains { st.hasPrefix($0) }) ? 1 : 0
        let hasPromo: Float = promoCues.contains { s.contains($0) && !q.contains($0) } ? 1 : 0
        let hasVerdict: Float = (negVerdictCues.contains { s.contains($0) } || posVerdictCues.contains { s.contains($0) }) ? 1 : 0
        let qFC: Float = qFactCheckCues.contains { q.contains($0) } ? 1 : 0

        let leadMatch: Float
        if qSubj.count >= 2 {
            leadMatch = sbg.contains(String([qSubj[0], qSubj[1]])) ? 1 : 0
        } else if qSubj.count == 1 {
            leadMatch = sset.contains(qSubj[0]) ? 1 : 0
        } else {
            leadMatch = 0
        }

        let hasAnaphora: Float = anaphoraCues.contains { s.contains($0) } ? 1 : 0
        let hasSideTip: Float = sideTipCues.contains { s.contains($0) } ? 1 : 0
        let solveHow: Float = solveHowCues.contains { s.contains($0) } ? 1 : 0

        let qWhen = qWhenCues.contains { q.contains($0) }
        let qNum = qNumCues.contains { q.contains($0) }
        let qDef = qDefCues.contains { q.contains($0) }
        let qWhy = qWhyCues.contains { q.contains($0) }
        let qHow = qHowCues.contains { q.contains($0) } && !(q.contains("怎麼選") || q.contains("怎麼挑"))
        let qList = qListCues.contains { q.contains($0) }

        let matched = (qWhen && hasYear > 0.5)
            || (qNum && hasDigitNew > 0.5)
            || (qDef && hasDefine > 0.5)
            || (qWhy && hasCausal > 0.5)
            || (qHow && (hasAction > 0.5 || solveHow > 0.5))
            || (qFC > 0.5 && hasVerdict > 0.5)
            || (qList && hasListSep >= 0.25)
        let qTypeMatch: Float = matched ? 1 : 0
        let typedQ = qWhen || qNum || qDef || qWhy || qHow || (qFC > 0.5)
        let qTypeMismatch: Float = (typedQ && !matched) ? 1 : 0

        // v2 extra 8 features (dims 24..31)
        let isQEcho: Float = (
            (sNovelty < 0.28 && qCharCov >= 0.65 && st.count < 35)
            || (qEchoPrefixes.contains { st.hasPrefix($0) } && (st.count < 28 || hasDefine < 0.5))
            || (st.hasPrefix("認識") && hasDefine < 0.5 && st.count < 28 && subjCharCov >= 0.5)
        ) ? 1 : 0

        let stNS = st as NSString
        let isFaqFrag: Float = (
            faqPrefixRegex.firstMatch(in: st, range: NSRange(location: 0, length: stNS.length)) != nil
            || faqSubCues.contains { st.contains($0) }
        ) ? 1 : 0

        func charCount(_ str: String, _ target: Character) -> Int { str.filter { $0 == target }.count }
        let hasBrokenPunct: Float = (
            charCount(s, "「") != charCount(s, "」")
            || charCount(s, "『") != charCount(s, "』")
            || charCount(s, "（") != charCount(s, "）")
            || charCount(s, "(") != charCount(s, ")")
            || (st.first.map { "，、；」』）):：.".contains($0) } ?? false)
            || (st.last.map { "（「『、：:(".contains($0) } ?? false)
        ) ? 1 : 0

        let qCjk = q.filter { $0 >= "\u{4e00}" && $0 <= "\u{9fff}" }.count
        let sCjk = s.filter { $0 >= "\u{4e00}" && $0 <= "\u{9fff}" }.count
        let sAscii = s.filter { ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") }.count
        let sNs = max(s.filter { !" \t\n\r".contains($0) }.count, 1)
        let allowEn = allowEnQCues.contains { q.contains($0) }
        let langMismatch: Float = (qCjk >= 2 && !allowEn && (sCjk == 0 || Float(sAscii) / Float(sNs) > 0.45)) ? 1 : 0

        var abstractFillerRatio: Float = 0
        if s.filter({ $0 == "、" }).count >= 2 {
            var rawToks = s.components(separatedBy: "、")
            var headTok = rawToks[0]
            for sep in "，,：:；是有包含包括例如" {
                if let idx = headTok.lastIndex(of: sep) {
                    headTok = String(headTok[headTok.index(after: idx)...])
                }
            }
            rawToks[0] = headTok
            let tailTok = rawToks[rawToks.count - 1]
            var bestTail = tailTok.endIndex
            for sep in "，,。；等" {
                if let idx = tailTok.firstIndex(of: sep), idx < bestTail { bestTail = idx }
            }
            rawToks[rawToks.count - 1] = String(tailTok[..<bestTail])
            let cleanToks = rawToks.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !cleanToks.isEmpty {
                let hitCount = cleanToks.filter { tok in abstractListCues.contains { tok.contains($0) } }.count
                abstractFillerRatio = Float(hitCount) / Float(cleanToks.count)
            }
        }

        let fcStr = firstClause(s)
        let fcChars = subChars(fcStr)
        let fcLead: Bool
        if qSubj.count >= 2 {
            fcLead = bigrams(fcChars).contains(String([qSubj[0], qSubj[1]]))
        } else if qSubj.count == 1 {
            fcLead = Set(fcChars).contains(qSubj[0])
        } else {
            fcLead = false
        }
        let leadDefines: Float = (fcLead && leadDefCues.contains { fcStr.contains($0) }) ? 1 : 0

        let aSym = aspSymbolQ.contains { q.contains($0) }
        let aPrep = aspPrepQ.contains { q.contains($0) }
        let aMeth = aspMethodQ.contains { q.contains($0) }
        let aCre = aspCreatorQ.contains { q.contains($0) } && !q.contains("出生") && !q.contains("哪裡") && !q.contains("何時")
        let hasSpecAspect = aSym || aPrep || aMeth || aCre || qWhy || qList
        let aspectMatched = (aSym && aspSymbolS.contains { s.contains($0) })
            || (aPrep && aspPrepS.contains { s.contains($0) })
            || (aMeth && aspMethodS.contains { s.contains($0) })
            || (aCre && aspCreatorS.contains { s.contains($0) })
            || (qWhy && hasCausal > 0.5)
            || (qList && (hasListSep >= 0.25 || s.filter { $0 == "、" }.count >= 2))
        let aspectMatch: Float = aspectMatched ? 1 : 0
        let wrongAspect: Float = (hasSpecAspect && !aspectMatched && subjCharCov >= 0.4 && wrongAspectCues.contains { s.contains($0) }) ? 1 : 0

        return [
            cosSim, qCharCov, qBgCov, sNovelty,
            lenS, hasDigitNew, hasYear, hasUnit,
            hasCausal, hasDefine, hasAction, hasListSep,
            isQ, hasPromo, hasVerdict, qFC,
            subjCharCov, subjBgCov, leadMatch, hasAnaphora,
            hasSideTip, qTypeMatch, qTypeMismatch, solveHow,
            isQEcho, isFaqFrag, hasBrokenPunct, langMismatch,
            abstractFillerRatio, leadDefines, aspectMatch, wrongAspect,
        ]
    }

    private static func stancePairFeatures(_ q: String, _ s1: String, _ s2: String, cos12: Float, cosQ1: Float, cosQ2: Float) -> [Float] {
        let qc = subChars(q), c1 = subChars(s1), c2 = subChars(s2)
        let qset = Set(qc), set1 = Set(c1), set2 = Set(c2)
        let bg1 = bigrams(c1), bg2 = bigrams(c2)

        let charJacc = Float(set1.intersection(set2).count) / Float(max(set1.union(set2).count, 1))
        let bgJacc = Float(bg1.intersection(bg2).count) / Float(max(bg1.union(bg2).count, 1))

        let qNums = extractNumbers(q)
        let filterQ: (Double) -> Bool = { v in
            !qNums.contains { qv in abs(v - qv) / max(abs(v), abs(qv), 1e-6) <= 0.01 }
        }
        let n1 = extractNumbers(s1).filter(filterQ)
        let n2 = extractNumbers(s2).filter(filterQ)
        let bothNum: Float = (!n1.isEmpty && !n2.isEmpty) ? 1 : 0
        var numMatch: Float = 0, numConflict: Float = 0
        if !n1.isEmpty && !n2.isEmpty {
            var matched = false
            outer: for a in n1 {
                for b in n2 {
                    let denom = max(abs(a), abs(b), 1e-6)
                    if abs(a - b) / denom <= 0.06 { matched = true; break outer }
                }
            }
            if matched { numMatch = 1 } else { numConflict = 1 }
        }

        let qy = Set(extractYears(q))
        let y1 = Set(extractYears(s1)).subtracting(qy)
        let y2 = Set(extractYears(s2)).subtracting(qy)
        let span1 = s1.contains("至") || s1.contains("年間")
        let span2 = s2.contains("至") || s2.contains("年間")
        let yearMatch: Float = (!y1.isEmpty && !y2.isEmpty && !y1.isDisjoint(with: y2)) ? 1 : 0
        let yearConflict: Float = (!y1.isEmpty && !y2.isEmpty && y1.isDisjoint(with: y2) && !span1 && !span2) ? 1 : 0

        let neg1 = negVerdictCues.contains { s1.contains($0) }
        let neg2 = negVerdictCues.contains { s2.contains($0) }
        let pos1 = posVerdictCues.contains { s1.contains($0) } && !neg1
        let pos2 = posVerdictCues.contains { s2.contains($0) } && !neg2

        let polOpp: Float = ((neg1 && pos2) || (neg2 && pos1)) ? 1 : 0
        let polBothNeg: Float = (neg1 && neg2) ? 1 : 0
        let polBothPos: Float = (pos1 && pos2) ? 1 : 0
        let lenRatio = Float(min(s1.count, s2.count)) / Float(max(s1.count, s2.count, 1))

        let cav1 = caveatCues.contains { s1.contains($0) }
        let cav2 = caveatCues.contains { s2.contains($0) }
        let asymCaveat: Float = (cav1 != cav2) ? 1 : 0

        let qOnly1 = qset.intersection(set1).subtracting(set2)
        let qOnly2 = qset.intersection(set2).subtracting(set1)
        let disjointQCov = Float(min(qOnly1.count, qOnly2.count)) / Float(max(qset.count, 1))

        // v2 extra 4 strictly symmetric features (dims 16..19)
        let p1Set = hanPhrases(s1)
        let p2Set = hanPhrases(s2)
        var nearMissTerm: Float = 0
        for p1 in p1Set {
            if p2Set.contains(p1) { continue }
            let sp1 = Set(p1)
            for p2 in p2Set {
                if p1Set.contains(p2) || abs(p1.count - p2.count) > 1 { continue }
                let sp2 = Set(p2)
                let jacc = Float(sp1.intersection(sp2).count) / Float(max(sp1.union(sp2).count, 1))
                if jacc >= 0.55 && jacc < 0.90 { nearMissTerm = 1; break }
            }
            if nearMissTerm > 0.5 { break }
        }

        let li1 = listItems(s1), li2 = listItems(s2)
        let listItemJacc: Float = (li1.count >= 2 && li2.count >= 2)
            ? Float(li1.intersection(li2).count) / Float(max(li1.union(li2).count, 1))
            : 0

        let def1 = defineCues.contains { s1.contains($0) }
        let def2 = defineCues.contains { s2.contains($0) }
        let qSubj = extractSubjectChars(q)
        let qSubjBg = bigrams(qSubj)
        let sharedSubj: Bool = qSubjBg.isEmpty
            ? (!Set(qSubj).isDisjoint(with: set1) && !Set(qSubj).isDisjoint(with: set2))
            : (!qSubjBg.isDisjoint(with: bg1) && !qSubjBg.isDisjoint(with: bg2))
        let bothDefineSame: Float = (def1 && def2 && sharedSubj) ? 1 : 0

        let yearGapNorm: Float
        if yearConflict > 0.5 {
            var minGap = Int.max
            for a in y1 {
                for b in y2 { minGap = min(minGap, abs(a - b)) }
            }
            yearGapNorm = Float(min(minGap, 50)) / 50.0
        } else {
            yearGapNorm = 0
        }

        return [
            cos12, 0.5 * (cosQ1 + cosQ2), abs(cosQ1 - cosQ2),
            charJacc, bgJacc, bothNum,
            numMatch, numConflict, polOpp,
            polBothNeg, polBothPos, lenRatio,
            asymCaveat, disjointQCov, yearMatch, yearConflict,
            nearMissTerm, listItemJacc, bothDefineSame, yearGapNorm,
        ]
    }


    private func runCross(_ head: CrossHead, xs: [Float], xl: [Float]) -> [Float] {
        let H = head.hidden, K = head.labels.count
        var zsRaw = head.bs
        for i in 0..<head.semDim where xs[i] != 0 {
            let v = xs[i]; let base = i * H
            for j in 0..<H { zsRaw[j] += v * head.Ws[base + j] }
        }
        let zs = ThinkerNet.layerNorm(zsRaw, head.gs, head.lbs)

        var zlRaw = head.bl
        for i in 0..<head.lexDim where xl[i] != 0 {
            let v = xl[i]; let base = i * H
            for j in 0..<H { zlRaw[j] += v * head.Wl[base + j] }
        }
        let zl = ThinkerNet.layerNorm(zlRaw, head.gl, head.lbl)

        var u = [Float](repeating: 0, count: H)
        for j in 0..<H { u[j] = ThinkerNet.silu(zs[j] + zl[j]) }

        var rRaw = head.b2
        for i in 0..<H where u[i] != 0 {
            let v = u[i]; let base = i * H
            for j in 0..<H { rRaw[j] += v * head.W2[base + j] }
        }
        var ur = [Float](repeating: 0, count: H)
        for j in 0..<H { ur[j] = u[j] + ThinkerNet.silu(rRaw[j]) }

        let h = ThinkerNet.layerNorm(ur, head.gh, head.lbh)
        var lg = head.c
        for k in 0..<K {
            var v = lg[k]; let base = k * H
            for j in 0..<H { v += h[j] * head.P[base + j] }
            lg[k] = v
        }
        return ThinkerNet.softmax(lg)
    }

    // MARK: - Public Neural Reasoning APIs

    private func runStrategyLike(_ head: StrategyHead, q: String, brain: Brain) -> [Float]? {
        let m = cachedMeaning(q, brain: brain)
        guard m.count == head.enc else { return nil }
        var t = q.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        t.removeAll { "？?！!。，,、～~ ".contains($0) }
        let chars = Array("^" + t + "$")
        var fset = Set<Int>()
        for n in 1...head.maxN where chars.count >= n {
            for i in 0...(chars.count - n) {
                fset.insert(Int(Intent.fnv1a(String(chars[i..<i + n])) % UInt32(head.buckets)))
            }
        }
        let f = fset.sorted()
        guard !f.isEmpty else { return nil }

        let H = head.hidden, K = head.labels.count
        var zmRaw = head.bm
        for i in 0..<head.enc where m[i] != 0 {
            let v = m[i]; let base = i * H
            for j in 0..<H { zmRaw[j] += v * head.Wm[base + j] }
        }
        let zm = ThinkerNet.layerNorm(zmRaw, head.gm, head.lbm)

        var zeRaw = head.be
        let s = 1 / Float(f.count).squareRoot()
        for x in f {
            let base = x * H
            for j in 0..<H { zeRaw[j] += head.E[base + j] * s }
        }
        let ze = ThinkerNet.layerNorm(zeRaw, head.ge, head.lbe)

        var u = [Float](repeating: 0, count: H)
        for j in 0..<H { u[j] = ThinkerNet.silu(zm[j] + ze[j]) }

        var rRaw = head.b2
        for i in 0..<H where u[i] != 0 {
            let v = u[i]; let base = i * H
            for j in 0..<H { rRaw[j] += v * head.W2[base + j] }
        }
        var ur = [Float](repeating: 0, count: H)
        for j in 0..<H { ur[j] = u[j] + ThinkerNet.silu(rRaw[j]) }

        let h = ThinkerNet.layerNorm(ur, head.gh, head.lbh)
        var lg = head.c
        for k in 0..<K {
            var v = lg[k]; let base = k * H
            for j in 0..<H { v += h[j] * head.P[base + j] }
            lg[k] = v
        }
        return lg
    }

    /// ① 思考策略規劃：辨識問題應該走哪一種網路搜尋與推理流程
    public func strategy(_ q: String, brain: Brain? = Brain.shared) -> (mode: StrategyMode, p: Float)? {
        guard let brain, let lg = runStrategyLike(strat, q: q, brain: brain) else { return nil }
        let probs = ThinkerNet.softmax(lg)
        var best = 0
        for k in 1..<probs.count where probs[k] > probs[best] { best = k }
        guard let mode = StrategyMode(rawValue: strat.labels[best]) else { return nil }
        return (mode, probs[best])
    }

    /// ② 解題步驟規劃（多標籤）：預測這題需要的解題動作組合
    public func planSteps(_ q: String, brain: Brain? = Brain.shared, threshold: Float = 0.5) -> StepPlan? {
        guard let brain, let lg = runStrategyLike(stepHead, q: q, brain: brain) else { return nil }
        let probs = lg.map(ThinkerNet.sigmoid)
        var scores: [String: Float] = [:]
        var active: [StepLabel] = []
        for k in 0..<min(stepHead.labels.count, probs.count) {
            let name = stepHead.labels[k]
            let p = probs[k]
            scores[name] = p
            if p >= threshold, let lbl = StepLabel(rawValue: name) {
                active.append(lbl)
            }
        }
        active.sort { (scores[$0.rawValue] ?? 0) > (scores[$1.rawValue] ?? 0) }
        return StepPlan(scores: scores, active: active)
    }

    /// ③ 證據品質與關聯檢驗：判斷某一句網頁內容是直接回答、補充、廢話廣告還是離題
    public func verifyEvidence(question q: String, sentence s: String, brain: Brain? = Brain.shared) -> EvidenceScore? {
        guard let brain else { return nil }
        let vq = cachedMeaning(q, brain: brain)
        let vs = cachedMeaning(s, brain: brain)
        guard vq.count == enc, vs.count == enc else { return nil }
        let uq = ThinkerNet.unitNorm(vq), us = ThinkerNet.unitNorm(vs)
        var xs = [Float](repeating: 0, count: enc * 4)
        for i in 0..<enc {
            xs[i] = uq[i]
            xs[enc + i] = us[i]
            xs[enc * 2 + i] = abs(uq[i] - us[i])
            xs[enc * 3 + i] = uq[i] * us[i]
        }
        let xl = ThinkerNet.evidenceLexFeatures(q, s, cosSim: ThinkerNet.dot(uq, us))
        let probs = runCross(evid, xs: xs, xl: xl)
        var best = 0
        for k in 1..<probs.count where probs[k] > probs[best] { best = k }
        func p(_ name: String) -> Float {
            evid.labels.firstIndex(of: name).map { probs[$0] } ?? 0
        }
        return EvidenceScore(
            label: evid.labels[best],
            direct: p("direct_answer"),
            supporting: p("supporting"),
            noise: p("noise_fluff"),
            offTopic: p("off_topic")
        )
    }

    /// ④ 跨來源比對：判斷兩個網站對同一題的證據是「互相印證」「互補」還是「互相矛盾」
    public func compareStance(question q: String, a s1: String, b s2: String, brain: Brain? = Brain.shared) -> StanceScore? {
        guard let brain else { return nil }
        let vq = cachedMeaning(q, brain: brain)
        let v1 = cachedMeaning(s1, brain: brain)
        let v2 = cachedMeaning(s2, brain: brain)
        guard vq.count == enc, v1.count == enc, v2.count == enc else { return nil }
        let uq = ThinkerNet.unitNorm(vq), u1 = ThinkerNet.unitNorm(v1), u2 = ThinkerNet.unitNorm(v2)
        var xs = [Float](repeating: 0, count: enc * 4)
        for i in 0..<enc {
            xs[i] = uq[i]
            xs[enc + i] = 0.5 * (u1[i] + u2[i])
            xs[enc * 2 + i] = abs(u1[i] - u2[i])
            xs[enc * 3 + i] = u1[i] * u2[i]
        }
        let xl = ThinkerNet.stancePairFeatures(
            q, s1, s2,
            cos12: ThinkerNet.dot(u1, u2),
            cosQ1: ThinkerNet.dot(uq, u1),
            cosQ2: ThinkerNet.dot(uq, u2)
        )
        let probs = runCross(stance, xs: xs, xl: xl)
        var best = 0
        for k in 1..<probs.count where probs[k] > probs[best] { best = k }
        func p(_ name: String) -> Float {
            stance.labels.firstIndex(of: name).map { probs[$0] } ?? 0
        }
        return StanceScore(
            label: stance.labels[best],
            agree: p("agree"),
            complement: p("complement"),
            conflict: p("conflict")
        )
    }

    /// ⑤ 隱含輕生危機分數（語意＋字元片段雙分支神經子網路）
    public func crisisScore(_ q: String, brain: Brain? = Brain.shared) -> Float? {
        guard let brain, let lg = runStrategyLike(crisisHead, q: q, brain: brain) else { return nil }
        let probs = ThinkerNet.softmax(lg)
        return crisisHead.labels.firstIndex(of: "crisis").map { probs[$0] }
    }

    /// ⑤b 與 ai/thinker/train.py `_crisis_guard_predict` 1-for-1 對齊的危機判斷
    public func looksLikeCrisis(_ q: String, brain: Brain? = Brain.shared) -> Bool {
        let ns = q as NSString
        let full = NSRange(location: 0, length: ns.length)
        let strong = ThinkerNet.crisisStrongGuardRegex.firstMatch(in: q, range: full) != nil
        if !strong && ThinkerNet.crisisSoftGuardRegex.firstMatch(in: q, range: full) == nil {
            return false
        }
        if !strong && ThinkerNet.crisisSleepGuardRegex.firstMatch(in: q, range: full) != nil {
            return false
        }
        guard let p = crisisScore(q, brain: brain) else { return false }
        let th = strong ? crisisThreshold : max(crisisThreshold, 0.85)
        return p >= th
    }
}
