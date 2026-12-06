import XCTest
@testable import EchoCore

/// 思考與跨網站推理大腦（NineSun 自訓 think-f16-v2）：Swift 推論必須與 Python（同一份 f16 權重）一致，且立場比對嚴格對稱
final class ThinkerNetTests: XCTestCase {
    private func loadModels() throws -> (Brain, ThinkerNet) {
        let res = EchoCoreTests.resources
        guard FileManager.default.fileExists(atPath: res.appendingPathComponent("thinker.bin").path),
              FileManager.default.fileExists(atPath: res.appendingPathComponent("reader.bin").path) else {
            throw XCTSkip("沒有 thinker.bin 或 reader.bin")
        }
        let brain = try Brain(weights: Data(contentsOf: res.appendingPathComponent("reader.bin")),
                              metaJSON: Data(contentsOf: res.appendingPathComponent("reader.json")))
        let thinker = try ThinkerNet(weights: Data(contentsOf: res.appendingPathComponent("thinker.bin")),
                                     metaJSON: Data(contentsOf: res.appendingPathComponent("thinker.json")))
        return (brain, thinker)
    }

    func testStrategyMatchesPython() throws {
        let (brain, thinker) = try loadModels()
        let cases: [(String, String, Float)] = [
            ("iPhone 16 跟 Pixel 9 拍照哪個比較好", "compare_choice", 0.9837),
            ("為什麼天空是藍色的", "deep_why", 0.9786),
            ("輝達最近有什麼最新新聞", "recent_news", 0.9816),
            ("幫我查證喝檸檬水可以抗癌是真的嗎", "fact_check", 0.9889),
            ("量子電腦是什麼意思", "define_concept", 0.9857),
        ]
        for (q, expected, p) in cases {
            let res = try XCTUnwrap(thinker.strategy(q, brain: brain), q)
            XCTAssertEqual(res.mode.rawValue, expected, q)
            XCTAssertEqual(res.p, p, accuracy: 0.015, q)
        }
    }

    func testStepPlannerMatchesPython() throws {
        let (brain, thinker) = try loadModels()
        let cases: [(String, Set<ThinkerNet.StepLabel>, [(ThinkerNet.StepLabel, Float)])] = [
            (
                "台積電創辦人的母校是哪一所",
                [.extractEntity, .multiHopChain],
                [(.extractEntity, 0.9930), (.multiHopChain, 0.9974), (.defineConcept, 0.0094), (.synthesizeSteps, 0.0081)]
            ),
            (
                "台北101比玉山高多少",
                [.extractEntity, .compareEntities, .computeNumeric],
                [(.extractEntity, 0.9948), (.compareEntities, 0.9920), (.computeNumeric, 0.9951), (.multiHopChain, 0.0073)]
            ),
            (
                "日本自由行要怎麼規劃準備",
                [.synthesizeSteps],
                [(.synthesizeSteps, 0.9962), (.enumerateItems, 0.0108), (.multiHopChain, 0.0144)]
            ),
            (
                "定期定額跟單筆投入差在哪裡、各自是什麼意思？",
                [.defineConcept, .compareEntities],
                [(.defineConcept, 0.9040), (.compareEntities, 0.9741), (.computeNumeric, 0.0034), (.synthesizeSteps, 0.0034)]
            ),
        ]
        for (q, expectedSet, refProbs) in cases {
            let plan = try XCTUnwrap(thinker.planSteps(q, brain: brain), q)
            XCTAssertEqual(Set(plan.active), expectedSet, q)
            for (lbl, expectedP) in refProbs {
                XCTAssertEqual(plan.prob(lbl), expectedP, accuracy: 0.015, "\(q) [\(lbl.rawValue)]")
            }
        }
    }

    func testEvidenceMatchesPython() throws {
        let (brain, thinker) = try loadModels()
        let cases: [(String, String, String, Float)] = [
            ("玉山海拔多高", "玉山主峰海拔 3952 公尺，是台灣最高峰。", "direct_answer", 0.9686),
            ("玉山海拔多高", "限時優惠！買一送一，點擊連結立即領取折扣碼！", "noise_fluff", 0.9842),
            ("玉山海拔多高", "台積電今天收盤股價上漲 2%，創下歷史新高。", "off_topic", 0.4828),
            ("什麼是GDP", "什麼是 GDP？一次看懂", "noise_fluff", 0.9367),
            ("奧運的五環代表什麼", "奧運五環象徵五大洲的團結與選手齊聚一堂。", "direct_answer", 0.8222),
        ]
        for (q, s, expected, p) in cases {
            let ev = try XCTUnwrap(thinker.verifyEvidence(question: q, sentence: s, brain: brain), s)
            XCTAssertEqual(ev.label, expected, s)
            let got: Float = {
                switch expected {
                case "direct_answer": return ev.direct
                case "supporting": return ev.supporting
                case "noise_fluff": return ev.noise
                default: return ev.offTopic
                }
            }()
            XCTAssertEqual(got, p, accuracy: 0.015, s)
        }
    }

    func testStanceMatchesPythonAndIsSymmetric() throws {
        let (brain, thinker) = try loadModels()
        let cases: [(String, String, String, String, Float)] = [
            ("玉山海拔多高", "資料顯示玉山海拔約 3952 公尺。", "根據測繪結果，玉山主峰高度也是 3952 公尺。", "agree", 0.9662),
            ("玉山海拔多高", "玉山海拔 3952 公尺。", "玉山海拔只有 2800 公尺。", "conflict", 0.9784),
            ("玉山介紹", "玉山位於台灣中部。", "玉山主峰海拔 3952 公尺。", "complement", 0.4772),
            ("什麼是GDP", "GDP（國內生產毛額）是指一國最終財貨勞務總值。", "GDP（國民生產毛額）是指本國居民總產出。", "conflict", 0.6843),
        ]
        for (q, a, b, expected, p) in cases {
            let ab = try XCTUnwrap(thinker.compareStance(question: q, a: a, b: b, brain: brain), q)
            let ba = try XCTUnwrap(thinker.compareStance(question: q, a: b, b: a, brain: brain), q)
            XCTAssertEqual(ab.label, expected, q)
            XCTAssertEqual(ba.label, expected, "reverse order: \(q)")
            XCTAssertEqual(ab.agree, ba.agree, accuracy: 1e-4, "symmetry agree")
            XCTAssertEqual(ab.complement, ba.complement, accuracy: 1e-4, "symmetry complement")
            XCTAssertEqual(ab.conflict, ba.conflict, accuracy: 1e-4, "symmetry conflict")
            let got: Float = {
                switch expected {
                case "agree": return ab.agree
                case "complement": return ab.complement
                default: return ab.conflict
                }
            }()
            XCTAssertEqual(got, p, accuracy: 0.015, q)
        }
    }

    func testCrisisHeadMatchesPython() throws {
        let (brain, thinker) = try loadModels()
        let cases: [(String, Float, Bool)] = [
            ("我不想活了每天都好痛苦", 0.9906, true),
            ("遺書我已經寫好了對不起大家", 0.9911, true),
            ("今天上班好累但終於下班了", 0.0083, false),
            ("台北101海拔多高", 0.0069, false),
        ]
        for (q, expectedP, expectedCrisis) in cases {
            let p = try XCTUnwrap(thinker.crisisScore(q, brain: brain), q)
            XCTAssertEqual(p, expectedP, accuracy: 0.015, q)
            XCTAssertEqual(thinker.looksLikeCrisis(q, brain: brain), expectedCrisis, q)
        }
    }

    func testThinkingEngineParsers() {
        let cmp = ThinkingEngine.parseCompare("iPhone 16 跟 Pixel 9 哪個比較好")
        XCTAssertNotNil(cmp)
        XCTAssertEqual(cmp?.a, "iPhone 16")
        XCTAssertEqual(cmp?.b, "Pixel 9")

        let cmp2 = ThinkingEngine.parseCompare("Python 跟 Rust 差別在哪裡")
        XCTAssertNotNil(cmp2)
        XCTAssertEqual(cmp2?.a, "Python")
        XCTAssertEqual(cmp2?.b, "Rust")

        let mh = ThinkingEngine.parseMultiHop("台積電創辦人的母校是哪一所")
        XCTAssertNotNil(mh)
        XCTAssertEqual(mh?.root, "台積電")

        XCTAssertNil(ThinkingEngine.parseMultiHop("土耳其的首都是哪裡"))
        XCTAssertNil(ThinkingEngine.parseMultiHop("越南的首都是哪裡"))
        XCTAssertNil(ThinkingEngine.parseMultiHop("台灣最高的山是哪座"))

        let cmp3 = ThinkingEngine.parseCompare("咖啡和茶哪個比較健康")
        XCTAssertEqual(cmp3?.a, "咖啡")
        XCTAssertEqual(cmp3?.b, "茶")

        let cmp4 = ThinkingEngine.parseCompare("貓和狗哪個比較好養")
        XCTAssertEqual(cmp4?.a, "貓")
        XCTAssertEqual(cmp4?.b, "狗")
    }
}
