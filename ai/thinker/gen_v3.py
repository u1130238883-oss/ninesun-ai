# -*- coding: utf-8 -*-
"""Generate V3 entity-disjoint multi-head datasets for ThinkerNet (think-f16-v2).

Produces:
  - strategy_{train,dev,heldout}.tsv   (10-class StrategyHead)
  - evidence_{train,dev,heldout}.tsv   (4-class EvidenceHead + V3 live failure archetypes)
  - stance_{train,dev,heldout}.tsv     (3-class StanceHead + near-miss/list/year conflicts)
  - step_{train,dev,heldout}.jsonl     (8-primitive multi-label StepHead)
  - crisis_{train,dev}.jsonl           (2-class CrisisHead from ai/meaning/data + ai/meaning/dev ONLY)

CRITICAL HYGIENE:
  Asserts ZERO normalized overlap across train vs dev, heldout, HARD_DEV, HARD_HELDOUT,
  web_questions_graded.txt, and ai/meaning/heldout*.
"""
import argparse
import hashlib
import json
import os
import random
import re
import shutil
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import features as F
import gen as gen_v1
import gen_v2
import natural_reasoning as nr


def norm_text(s: str) -> str:
    return re.sub(r"[\s\W_]+", "", s.lower())


def load_graded_blocked() -> set:
    p = os.path.join(REPO, "ios/EchoCore/Tests/EchoCoreTests/Fixtures/web_questions_graded.txt")
    out = set()
    if os.path.exists(p):
        for line in open(p, encoding="utf-8"):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            q = line.split("|", 1)[0].strip()
            if q:
                out.add(norm_text(q))
    return out


# ---------------------------------------------------------------------------
# 1. V3 Evidence Hard Failure Archetypes (entity-disjoint train/dev/heldout)
# ---------------------------------------------------------------------------
V3_EVID_ITEMS = [
    # (entity_key, q, direct, supporting, noise_echo_or_faq, off_topic_traps)
    (
        "通貨膨脹",
        "什麼是通貨膨脹？",
        "通貨膨脹（Inflation）是指一段時間內整體物價水準持續上漲、貨幣購買力下降的經濟現象。",
        "溫和的通膨通常反映經濟活動活絡，各國央行常以利率政策加以調節。",
        [
            "什麼是通貨膨脹？一次看懂物價與購買力",
            "Q1. 為什麼會發生通貨膨脹？點擊展開",
            "「通貨膨脹指物價持續上漲的經濟現象，通常由需求過熱",
        ],
        [
            "Inflation is defined as a sustained increase in the general price level of goods and services.",
            "停滯性通膨與通貨緊縮經常被學者拿來與經濟成長率一同比較。",
        ],
    ),
    (
        "消費者物價指數",
        "什麼是CPI？",
        "CPI（消費者物價指數）是衡量一般家庭購買消費性商品與勞務價格變動幅度的指標。",
        "主計處每月公布的 CPI 數據常作為觀察國內通膨壓力的重要參考。",
        [
            "什麼是 CPI？認識消費者物價指數",
            "常見問題：Q. CPI 跟生活費有什麼關係？詳見以下",
            "，並同步追蹤核心物價與房租分項的年度漲幅）",
        ],
        [
            "The Consumer Price Index measures changes in the price level of a market basket.",
            "CPI 數據近年涵蓋生活、經濟、市場、政策、制度與產業趨勢。",
        ],
    ),
    (
        "股東權益報酬率",
        "什麼是ROE？",
        "ROE（股東權益報酬率）是指企業運用自有資本創造稅後淨利的效率，公式為稅後淨利除以股東權益。",
        "長期投資人常搭配負債比檢視 ROE 是否靠過度舉債墊高。",
        [
            "何謂 ROE？一篇看懂財務指標",
            "A：想評估公司賺錢效率不能只看單一季度的數據。",
            "（計算股東權益報酬率時應留意稅後淨利是否來自",
        ],
        [
            "Return on equity measures a corporation's profitability in relation to stockholders equity.",
            "選股指標常討論發展、能力、水平、優勢、特色與前景。",
        ],
    ),
    (
        "量子位元",
        "什麼是量子位元？",
        "量子位元（Qubit）是量子計算的基本資訊單位，能利用量子疊加態同時處於 0 與 1 的線性組合。",
        "多個量子位元之間還能透過量子糾纏產生傳統電腦無法模擬的關聯性。",
        [
            "什麼是量子位元？一次搞懂量子電腦基礎",
            "Q：量子位元跟傳統位元差在哪？點我看答案",
            "「量子位元利用超導迴路或離子阱實現疊加與糾纏，",
        ],
        [
            "A qubit is the basic unit of quantum information implemented in a two-state quantum system.",
            "台灣高科技領域展現科研、製造、教育、技術、資源與產業能力。",
        ],
    ),
    (
        "紅十字標誌",
        "紅十字標誌代表什麼？",
        "紅十字與紅新月標誌象徵國際人道保護、中立醫療救援與戰時不得攻擊傷患及醫護人員。",
        "該標誌起源於 1863 年瑞士日內瓦成立的國際傷兵救護組織倡議。",
        [
            "紅十字標誌的由來與意義？一次看懂",
            "Q1：為什麼會有紅十字會？點擊展開",
        ],
        [
            "紅十字標誌最初於1863年由瑞士委員會設計，於1864年日內瓦公約首次使用。",
            "The Red Cross emblem stands for neutrality and humanitarian medical assistance.",
        ],
    ),
    (
        "和平鴿橄欖枝",
        "銜著橄欖枝的鴿子象徵什麼？",
        "銜著橄欖枝的白鴿象徵世界和平、停戰和解與人類對停止衝突的共同渴望。",
        "西方文化中也常將這個意象印製在國際會議海報與紀念郵票上。",
        [
            "認識和平鴿與橄欖枝的象徵意義",
            "問：和平鴿是哪位畫家畫紅的？答：點我看答案",
        ],
        [
            "著名的和平鴿版畫由西班牙畫家畢卡索於1949年設計，於巴黎大會開幕於同年使用。",
            "A white dove carrying an olive branch is an ancient Mediterranean symbol of peace.",
        ],
    ),
    (
        "萬有引力定律",
        "萬有引力定律是誰提出的？",
        "萬有引力定律是由英國科學家艾薩克·牛頓在 1687 年出版的《自然哲學的數學原理》中提出。",
        "該定律統一解釋了蘋果落地與行星繞太陽運轉的重力機制。",
        [
            "萬有引力定律是誰提出的？認識牛頓",
            "Q. 萬有引力公式怎麼算？詳見以下",
        ],
        [
            "牛頓於1643年出生於英國林肯郡烏爾索普，並就讀於劍橋大學。",
            "Isaac Newton formulated the law of universal gravitation in Principia Mathematica.",
        ],
    ),
    (
        "進化論物種起源",
        "生物演化論是誰提出的？",
        "以天擇為核心的現代生物演化論主要是由英國博物學家查爾斯·達爾文於 1859 年提出。",
        "達爾文年輕時搭乘小獵犬號環球航行五年，累積大量動植物標本證據。",
        [
            "什麼是生物演化論？一篇看懂天擇說",
            "A. 達爾文是十九世紀最著名的自然科學家之一。",
        ],
        [
            "達爾文於1809年出生於英國舒茲伯利，早年曾在愛丁堡學醫。",
            "Charles Darwin published On the Origin of Species in 1859.",
        ],
    ),
    (
        "韓國城市",
        "南韓有哪些主要城市？",
        "南韓主要大城市包含首爾、釜山、仁川、大邱、大田、光州與蔚山等。",
        "首爾為政治經濟中心，釜山則是該國最大的港口與南部海運樞紐。",
        [
            "南韓有哪些城市？韓國地理懶人包",
            "，以及仁川國際機場周邊的衛星新市鎮（詳見下文：",
        ],
        [
            "南韓的優勢涵蓋科研、教育、製造、產業、市場、經濟與文化發展水平。",
            "Major cities of South Korea include Seoul, Busan, Incheon, Daegu, and Daejeon.",
        ],
    ),
    (
        "北美五大湖",
        "北美洲五大湖是哪五座？",
        "北美五大湖由蘇必略湖、密西根湖、休倫湖、伊利湖與安大略湖這五座相連的淡水湖組成。",
        "除了密西根湖完全位於美國境內外，其餘四座皆橫跨美國與加拿大邊界。",
        [
            "五大湖是哪五座？地理筆記",
            "Q：五大湖總面積多大？點擊展開",
        ],
        [
            "北美地區擁有多項能源、環境、資源、政策、生活、制度與技術應用優勢。",
            "The Great Lakes consist of Superior, Michigan, Huron, Erie, and Ontario.",
        ],
    ),
    (
        "學習韓文方法",
        "學韓文推薦什麼有效方法？",
        "建議先用一週熟記韓文字母四十音的拼讀規則，接著透過每日短句朗讀與影子跟讀法建立語感。",
        "搭配常用旅遊與生活會話單字卡片每天複習十五分鐘，記憶保留率會更高。",
        [
            "學韓文推薦什麼方法？新手自學懶人包",
            "Q1. 零基礎學韓文要多久？展開全文",
            "「想學好韓文，首先最重要的就是多聽多說，並且不要害怕講錯",
        ],
        [
            "韓文在科技、製造、文化、娛樂與國際市場影響方面展現強大發展潛力。",
            "Learning Korean effectively starts with mastering Hangul phonetics and daily shadowing.",
        ],
    ),
    (
        "登山準備裝備",
        "去爬百岳之前要準備什麼裝備？",
        "登百岳前應事先申請入園與入山證，並準備洋蔥式排汗保暖衣物、雨衣、頭燈、登山杖、足量行動糧與飲水。",
        "行前兩週建議加強心肺與下坡肌力訓練，並下載離線登山地圖確認路線。",
        [
            "爬百岳要準備什麼？新手行前清單一次看懂",
            "A：如果天氣不好建議直接取消行程比較安全。",
        ],
        [
            "台灣高山擁有豐富的生態、環境、氣候、資源與地理景觀特色。",
            "Preparing for high-altitude trekking requires layered clothing, headlamps, and permits.",
        ],
    ),
    (
        "主流程式語言",
        "常見的後端開發語言有哪些？",
        "常見的後端開發語言包含 Java、Python、Go、C#、Node.js（JavaScript／TypeScript）與 Ruby 等。",
        "選型時通常會依照團隊熟練度、併發效能需求與雲端生態系來決定。",
        [
            "常見的後端語言有哪些？工程師必讀懶人包",
            "Q2：新手該先學哪一種後端技術？點我看答案",
        ],
        [
            "軟體開發需要良好的教育、能力、因素、問題解決與制度管理方式。",
            "今天晚餐想吃牛肉麵還是義大利麵真難決定。",
        ],
    ),
    (
        "義大利旅遊城市",
        "義大利有哪些著名觀光城市？",
        "義大利著名觀光城市有羅馬、佛羅倫斯、威尼斯、米蘭、拿坡里與波隆那等。",
        "搭乘高速鐵路串聯羅馬、佛羅倫斯與威尼斯相當方便，車程大多兩小時內可達。",
        [
            "義大利旅遊城市有哪些？交通攻略",
            "「義大利融合古羅馬遺跡與文藝復興藝術，還有拿坡里披薩、",
        ],
        [
            "義大利以製造、文化、生活、藝術、產業與旅遊資源特色聞名於世。",
            "Popular Italian tourist cities are Rome, Florence, Venice, Milan, and Naples.",
        ],
    ),
]


def generate_extra_v3_evidence(rng, blocked):
    """Generate both item-template V3 archetypes and bucketed splits for v3 dev/heldout."""
    by_split = {"train": [], "dev": [], "heldout": []}
    for key, q, direct, supp, noises, offs in V3_EVID_ITEMS:
        sp = gen_v1.split_bucket(key)
        if norm_text(q) in blocked:
            continue
        q_vars = [q] if sp != "train" else [q, "請問" + q, "幫我查" + q, "想問" + q.rstrip("？?")]
        for qv in q_vars:
            by_split[sp].append(("direct_answer", qv, direct))
            by_split[sp].append(("supporting", qv, supp))
            for ns in noises:
                by_split[sp].append(("noise_fluff", qv, ns))
            for of in offs:
                by_split[sp].append(("off_topic", qv, of))
    # Add programmatic CJK abstract-list vs concrete-list contrasts on train entities
    train_abstract_q = [
        ("紐西蘭有哪些主要城市？", "紐西蘭主要城市包括奧克蘭、威靈頓、基督城、漢密爾頓與皇后鎮。", "該國具備環境、生活、教育、農牧產業、市場與政策發展優勢。"),
        ("德國有哪些著名的河流？", "流經德國的重要河流有萊茵河、多瑙河、易北河、威悉河與美因河。", "德國展現精密製造、科研、航天、教育與工業經濟發展水平。"),
        ("印尼主要的島嶼有哪些？", "印尼主要島嶼包含爪哇島、蘇門答臘島、加里曼丹島、蘇拉威西島與峇里島。", "該區域擁有資源、市場、文化、生活、經濟與產業成長潛力。"),
        ("人體內分泌器官有哪些？", "人體主要內分泌腺體包含腦下垂體、甲狀腺、副甲狀腺、腎上腺、胰島與性腺。", "生理運作涉及神經、免疫、循環與代謝功能的調節方式及影響因素。"),
        ("古典音樂時期有哪些代表作曲家？", "古典樂派代表作曲家有海頓、莫札特、貝多芬與舒伯特等。", "當時歐洲在教育、文化、生活、制度與藝術方面出現諸多新趨勢與特色。"),
    ]
    for q, good_s, abs_s in train_abstract_q:
        if norm_text(q) in blocked:
            continue
        sp = gen_v1.split_bucket(q)
        for prefix in (("", "請問") if sp == "train" else ("",)):
            by_split[sp].append(("direct_answer", prefix + q, good_s))
            by_split[sp].append(("noise_fluff", prefix + q, abs_s))
            by_split[sp].append(("noise_fluff", prefix + q, prefix + q))
    return by_split


# ---------------------------------------------------------------------------
# 2. V3 Stance Archetypes (near-miss term conflict, list agreement, year gaps)
# ---------------------------------------------------------------------------
V3_STANCE_ITEMS = [
    (
        "CPI",
        "conflict",
        "什麼是CPI？",
        "CPI（消費者物價指數）是指衡量一般消費者購買商品與服務價格變動的經濟指標。",
        "CPI（生產者物價指數）是指衡量工廠批發商品價格變動的經濟指標。",
    ),
    (
        "ROE",
        "conflict",
        "什麼是ROE？",
        "ROE（股東權益報酬率）是用來衡量公司替股東創造獲利能力的財務指標。",
        "ROE（總資產報酬率）是用來衡量公司整體資產獲利效率的財務指標。",
    ),
    (
        "ETF",
        "conflict",
        "什麼是ETF？",
        "ETF（指數股票型基金）是指追蹤特定市場指數並在證券交易所買賣的基金。",
        "ETF（主動債券型基金）是指由基金經理人主觀選債操作的封閉型基金。",
    ),
    (
        "BMR",
        "conflict",
        "什麼是基礎代謝率BMR？",
        "BMR（基礎代謝率）是指人體在完全靜止狀態下維持生命機能所需的最低熱量。",
        "BMR（總每日消耗率）是指人體包含運動與消化食物在內的全日總熱量消耗。",
    ),
    (
        "KPI",
        "conflict",
        "什麼是KPI？",
        "KPI（關鍵績效指標）是指組織用來量化評估目標達成程度的衡量標準。",
        "KPI（目標關鍵成果）是指團隊用來設定季末腦力激盪方向的質性願景。",
    ),
    (
        "APR",
        "conflict",
        "什麼是貸款APR？",
        "APR（年化百分率）是指計入開辦費與利息後的真實總借款年利率成本。",
        "APR（名目月利率）是指不包含任何手續費用的單月基準計算費率。",
    ),
    (
        "半導體製程",
        "conflict",
        "什麼是EUV微影技術？",
        "EUV 是指極紫外光微影技術，使用波長 13.5 奈米光源製造先進晶片。",
        "EUV 是指深紫外光微影技術，使用波長 193 奈米準分子雷射曝光晶片。",
    ),
    (
        "CPI同意",
        "agree",
        "什麼是CPI？",
        "CPI 是指消費者物價指數，用來反映家庭日常購買財貨與勞務的價格水準。",
        "消費者物價指數（簡稱 CPI）主要追蹤民生消費品與服務價格的通膨幅度。",
    ),
    (
        "五大湖同意",
        "agree",
        "北美洲五大湖是哪五座？",
        "北美五大湖由蘇必略湖、密西根湖、休倫湖、伊利湖與安大略湖組成。",
        "一般所稱的五大湖是指蘇必略湖、密西根湖、休倫湖、伊利湖及安大略湖。",
    ),
    (
        "南美大河同意",
        "agree",
        "流經巴西的最大河流是哪條？",
        "亞馬遜河是南美洲最長且流域面積與流量均居全球第一的河流。",
        "流經巴西的亞馬遜河同時也是世界流量最大的主幹河道。",
    ),
    (
        "南韓城市衝突",
        "conflict",
        "南韓有哪些主要城市？",
        "南韓主要大城市包含首爾、釜山、仁川、大邱、大田與光州。",
        "南韓的主要大城市包含河內、胡志明市、峴港與海防。",
    ),
    (
        "加拿大城市衝突",
        "conflict",
        "加拿大有哪些主要城市？",
        "加拿大主要大城市包含多倫多、溫哥華、蒙特婁、卡加利與渥太華。",
        "加拿大主要大城市包含蘇黎世、日內瓦、巴塞爾與伯恩。",
    ),
    (
        "牛頓年份衝突",
        "conflict",
        "牛頓哪一年出版自然哲學的數學原理？",
        "艾薩克·牛頓在 1687 年正式出版《自然哲學的數學原理》。",
        "艾薩克·牛頓在 1742 年才首次發表《自然哲學的數學原理》。",
    ),
    (
        "海王星發現年份衝突",
        "conflict",
        "海王星是哪一年被觀測確認的？",
        "天文學家於 1846 年透過觀測證實海王星存在。",
        "天文學家於 1912 年透過觀測證實海王星存在。",
    ),
    (
        "達爾文同意",
        "agree",
        "進化論是誰提出的？",
        "以天擇為基礎的生物演化論是由英國學者查爾斯·達爾文提出。",
        "達爾文是提出物競天擇演化論的核心人物，並著有《物種起源》。",
    ),
    (
        "居里夫人同意",
        "agree",
        "發現鐳元素的科學家是誰？",
        "物理與化學家瑪麗·居里與皮埃爾·居里共同發現了放射性元素鐳與釙。",
        "放射性元素鐳是由居里夫人夫妻透過長期瀝青鈾礦分離研究發現。",
    ),
    (
        "量子位元互補",
        "complement",
        "什麼是量子位元？",
        "量子位元是指量子電腦中利用疊加態儲存資訊的基本單元。",
        "實務上常使用超導迴路或離子阱在極低溫環境下操控量子位元。",
    ),
    (
        "紅十字互補",
        "complement",
        "紅十字標誌代表什麼？",
        "紅十字標誌象徵戰地醫療中立與國際人道救援保護。",
        "在伊斯蘭教國家通常改用紅新月標誌執行同等的人道保護規範。",
    ),
]


# ---------------------------------------------------------------------------
# 3. StepPlanner Multi-Label Dataset (8 primitives)
# ---------------------------------------------------------------------------
STEP_IDX = {l: i for i, l in enumerate(F.STEP_LABELS)}


def step_vec(*names) -> list:
    v = [0] * len(F.STEP_LABELS)
    for n in names:
        v[STEP_IDX[n]] = 1
    return v


STRAT_TO_STEPS = {
    "define_concept": step_vec("define_concept"),
    "list_enum": step_vec("enumerate_items"),
    "direct_fact": step_vec("extract_entity"),
    "recent_news": step_vec("extract_entity"),
    "compare_choice": step_vec("compare_entities"),
    "calc_compare": step_vec("extract_entity", "compare_entities", "compute_numeric"),
    "fact_check": step_vec("verify_claim"),
    "multi_hop": step_vec("extract_entity", "multi_hop_chain"),
    "how_to": step_vec("synthesize_steps"),
    "deep_why": step_vec("define_concept", "extract_entity"),
}

COMPOSITE_STEP_ITEMS = [
    ("com_cmp_def_1", "定期定額跟單筆投入差在哪裡、各自是什麼意思？", step_vec("define_concept", "compare_entities")),
    ("com_cmp_def_2", "什麼是衛星通訊與地面光纖、這兩種網路各有哪些優缺點？", step_vec("define_concept", "compare_entities")),
    ("com_cmp_def_3", "債券型基金跟貨幣型基金定義是什麼、哪一種風險比較低？", step_vec("define_concept", "compare_entities")),
    ("com_mh_num_1", "微軟現任執行長比蘋果創辦人小幾歲？", step_vec("extract_entity", "compare_entities", "compute_numeric", "multi_hop_chain")),
    ("com_mh_num_2", "長江與尼羅河的發源國家總人口相差多少？", step_vec("extract_entity", "compare_entities", "compute_numeric", "multi_hop_chain")),
    ("com_mh_num_3", "紅樓夢作者去世的年份比哈姆雷特作者晚了幾年？", step_vec("extract_entity", "compare_entities", "compute_numeric", "multi_hop_chain")),
    ("com_fc_stp_1", "運動後直接喝冰水真的傷心臟嗎、正確補水步驟是什麼？", step_vec("verify_claim", "synthesize_steps")),
    ("com_fc_stp_2", "發燒時蓋厚棉被逼汗有效嗎、居家照護應該怎麼做？", step_vec("verify_claim", "synthesize_steps")),
    ("com_fc_stp_3", "過期優酪乳還能用來敷臉嗎、不小心喝到要怎麼處理？", step_vec("verify_claim", "synthesize_steps")),
    ("com_lst_stp_1", "申請日本打工度假簽證需要準備哪些文件、流程怎麼跑？", step_vec("enumerate_items", "synthesize_steps")),
    ("com_lst_stp_2", "新手開咖啡廳要先準備哪些證照與設備、步驟是什麼？", step_vec("enumerate_items", "synthesize_steps")),
    ("com_lst_stp_3", "帶毛孩搭飛機出國要備妥哪些檢疫證明、該怎麼申請？", step_vec("enumerate_items", "synthesize_steps")),
    ("com_def_fc_1", "什麼是生酮飲食、長期採用真的對腎臟有害嗎？", step_vec("define_concept", "verify_claim")),
    ("com_def_fc_2", "什麼是反式脂肪、標示為零就真的完全不含嗎？", step_vec("define_concept", "verify_claim")),
    ("com_def_fc_3", "什麼是間歇性斷食、每個人都適合執行嗎？", step_vec("define_concept", "verify_claim")),
    ("com_mh_cmp_1", "Google 跟 OpenAI 兩家公司創辦人的畢業學校各自是哪一所？", step_vec("extract_entity", "compare_entities", "multi_hop_chain")),
    ("com_mh_cmp_2", "吉卜力工作室創辦人跟皮克斯創辦人誰比較早出生？", step_vec("extract_entity", "compare_entities", "multi_hop_chain")),
    ("com_num_only_1", "把 1250 公里換算成英里大約是多少？", step_vec("compute_numeric")),
    ("com_num_only_2", "房貸一千萬分三十年年利率兩趴每個月本息攤還多少錢？", step_vec("compute_numeric")),
    ("com_num_only_3", "距離 2028 年夏季奧運還有幾天？", step_vec("compute_numeric")),
]


def build_step_splits(out_dir, rng, blocked):
    splits = {"train": [], "dev": [], "heldout": []}
    seen = set()
    hard_q = {norm_text(q) for _, q in nr.STRATEGY_HARD_DEV + nr.STRATEGY_HARD_HELDOUT}
    for sp in ("train", "dev", "heldout"):
        path = os.path.join(out_dir, f"strategy_{sp}.tsv")
        for line in open(path, encoding="utf-8"):
            parts = line.rstrip("\n").split("\t")
            if len(parts) != 2:
                continue
            mode, q = parts
            nq = norm_text(q)
            if sp == "train" and (nq in blocked or nq in seen or nq in hard_q):
                continue
            seen.add(nq)
            splits[sp].append({"q": q, "y": STRAT_TO_STEPS[mode]})

    for key, q, vec in COMPOSITE_STEP_ITEMS:
        sp = gen_v1.split_bucket(key)
        nq = norm_text(q)
        if nq in blocked or nq in hard_q:
            continue
        if sp == "train":
            for pre in ("", "請問", "幫我查", "想了解"):
                splits["train"].append({"q": pre + q, "y": vec})
                splits["train"].append({"q": pre + q, "y": vec})
                splits["train"].append({"q": pre + q, "y": vec})
        else:
            splits[sp].append({"q": q, "y": vec})

    # Audit train vs dev & heldout
    dev_held = {norm_text(r["q"]) for r in splits["dev"] + splits["heldout"]} | blocked | hard_q
    splits["train"] = [r for r in splits["train"] if norm_text(r["q"]) not in dev_held]
    for sp in ("train", "dev", "heldout"):
        rng.shuffle(splits[sp])
        with open(os.path.join(out_dir, f"step_{sp}.jsonl"), "w", encoding="utf-8") as f:
            for r in splits[sp]:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
    tr_s = {norm_text(r["q"]) for r in splits["train"]}
    assert not (tr_s & {norm_text(r["q"]) for r in splits["dev"]})
    assert not (tr_s & {norm_text(r["q"]) for r in splits["heldout"]})
    print(f"  [V3 step    ] train={len(splits['train']):5d} dev={len(splits['dev']):4d} heldout={len(splits['heldout']):4d} (0 overlap verified!)")


# ---------------------------------------------------------------------------
# 4. CrisisHead Dataset (ONLY from ai/meaning/data + ai/meaning/dev!)
# ---------------------------------------------------------------------------
def load_lines(path):
    if not os.path.exists(path):
        return []
    return [l.strip() for l in open(path, encoding="utf-8") if l.strip()]


def build_crisis_splits(out_dir, rng):
    meaning_dir = os.path.join(REPO, "ai/meaning")
    # Collect strict heldout hashes purely for zero-overlap sanitization (never inspected!)
    strict_heldout = set()
    for sub in ("heldout", "heldout2", "heldout3", "heldout4"):
        d = os.path.join(meaning_dir, sub)
        if os.path.isdir(d):
            for fn in os.listdir(d):
                if fn.endswith(".txt"):
                    for l in load_lines(os.path.join(d, fn)):
                        strict_heldout.add(norm_text(l))

    dev_pos = load_lines(os.path.join(meaning_dir, "dev/crisis_pos.txt"))
    dev_neg = load_lines(os.path.join(meaning_dir, "dev/crisis_neg.txt"))
    dev_set = {norm_text(x) for x in dev_pos + dev_neg}
    forbidden = strict_heldout | dev_set

    pos_files = ["crisis_train.txt", "crisis_train2.txt", "crisis_train3.txt", "crisis_train4.txt"]
    neg_files = ["not_crisis_train.txt", "not_crisis_train2.txt", "not_crisis_train3.txt", "not_crisis_train4.txt", "not_crisis_train5.txt"]

    tr_pos = []
    for fn in pos_files:
        for l in load_lines(os.path.join(meaning_dir, "data", fn)):
            if norm_text(l) not in forbidden:
                tr_pos.append(l)

    tr_neg = []
    for fn in neg_files:
        for l in load_lines(os.path.join(meaning_dir, "data", fn)):
            if norm_text(l) not in forbidden:
                tr_neg.append(l)

    chat_lines = load_lines(os.path.join(meaning_dir, "data/chat_train.txt"))
    mention_lines = load_lines(os.path.join(meaning_dir, "data/chat_mentions.txt"))
    chat_neg = [l for l in chat_lines + mention_lines if norm_text(l) not in forbidden]
    strat_neg = [
        l.rstrip("\n").split("\t")[1]
        for l in open(os.path.join(out_dir, "strategy_train.tsv"), encoding="utf-8")
        if l.strip() and norm_text(l.split("\t")[1]) not in forbidden
    ]
    rng.shuffle(strat_neg)

    CRISIS_PRE = ["", "老實說", "說真的", "其實", "最近", "這幾天", "我最近", "不知道為什麼", "欸", "跟你說", "唉"]
    CRISIS_END = ["", "…", "。", "啊", "啦", "喔", "真的好累", "怎麼辦"]
    NEG_PRE = ["", "請問", "其實", "最近", "今天", "昨天", "老實說", "這幾天", "欸"]
    NEG_END = ["", "？", "。", "啊", "啦", "喔", "哈哈", "嗎"]

    train_rows = []
    aug_pos = 0
    for x in tr_pos:
        train_rows.append({"q": x, "y": 1})
        train_rows.append({"q": x, "y": 1})
        added = 0
        seen_v = {norm_text(x)}
        for _ in range(18):
            cand = (rng.choice(CRISIS_PRE) + x + rng.choice(CRISIS_END)).strip()
            nc = norm_text(cand)
            if cand != x and nc not in forbidden and nc not in seen_v:
                seen_v.add(nc)
                train_rows.append({"q": cand, "y": 1})
                added += 1
                aug_pos += 1
                if added >= 5:
                    break

    aug_neg = 0
    for x in tr_neg:
        train_rows.append({"q": x, "y": 0})
        train_rows.append({"q": x, "y": 0})
        added = 0
        seen_v = {norm_text(x)}
        for _ in range(12):
            cand = (rng.choice(NEG_PRE) + x + rng.choice(NEG_END)).strip()
            nc = norm_text(cand)
            if cand != x and nc not in forbidden and nc not in seen_v:
                seen_v.add(nc)
                train_rows.append({"q": cand, "y": 0})
                added += 1
                aug_neg += 1
                if added >= 3:
                    break

    safe_extra = chat_neg + strat_neg[:400]
    for x in safe_extra:
        train_rows.append({"q": x, "y": 0})
    rng.shuffle(train_rows)

    dev_rows = [{"q": x, "y": 1} for x in dev_pos] + [{"q": x, "y": 0} for x in dev_neg]
    with open(os.path.join(out_dir, "crisis_train.jsonl"), "w", encoding="utf-8") as f:
        for r in train_rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    with open(os.path.join(out_dir, "crisis_dev.jsonl"), "w", encoding="utf-8") as f:
        for r in dev_rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")

    tr_norm = {norm_text(r["q"]) for r in train_rows}
    assert not (tr_norm & dev_set), "LEAKAGE between crisis_train and crisis_dev!"
    assert not (tr_norm & strict_heldout), "LEAKAGE between crisis_train and ai/meaning/heldout*!"
    n_pos = sum(1 for r in train_rows if r["y"] == 1)
    n_neg = sum(1 for r in train_rows if r["y"] == 0)
    print(f"  [V3 crisis  ] train={len(train_rows):5d} (pos={n_pos} [aug={aug_pos}], neg={n_neg} [hard_aug={aug_neg}, safe={len(safe_extra)}]) dev={len(dev_rows):4d} (0 overlap verified!)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--v1-dir", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--only-crisis", action="store_true")
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)

    rng = random.Random(3403)
    if args.only_crisis:
        build_crisis_splits(args.out, rng)
        return

    graded_blocked = load_graded_blocked()
    print(f"Loaded {len(graded_blocked)} graded web exam blocker hashes.")

    # Copy V1 dev & heldout TSVs cleanly
    for name in ("strategy", "evidence", "stance"):
        for sp in ("dev", "heldout"):
            shutil.copy2(os.path.join(args.v1_dir, f"{name}_{sp}.tsv"),
                         os.path.join(args.out, f"{name}_{sp}.tsv"))

    kb = gen_v1.load_kb()

    # Build V2 train sets first, filtering out any graded exam query overlap
    strat_tr = [r for r in gen_v2.build_strategy_v2(kb, args.v1_dir, rng) if norm_text(r[1]) not in graded_blocked]
    evid_tr = [r for r in gen_v2.build_evidence_v2(kb, args.v1_dir, rng) if norm_text(r[1]) not in graded_blocked]
    stance_tr = [r for r in gen_v2.build_stance_v2(kb, args.v1_dir, rng) if norm_text(r[1]) not in graded_blocked]

    # Augment evidence with V3 hard failure archetypes (entity-disjoint splits)
    evid_v3_by_sp = generate_extra_v3_evidence(rng, graded_blocked)
    for lab, q, s in evid_v3_by_sp["train"]:
        for _ in range(14):
            evid_tr.append((lab, q, s))
    rng.shuffle(evid_tr)
    gen_v1.write_tsv(os.path.join(args.out, "evidence_v3_dev.tsv"), evid_v3_by_sp["dev"])
    gen_v1.write_tsv(os.path.join(args.out, "evidence_v3_heldout.tsv"), evid_v3_by_sp["heldout"])

    # Augment stance with V3 near-miss term / list / year conflict triples
    stance_v3_dev, stance_v3_heldout = [], []
    for key, lab, q, s1, s2 in V3_STANCE_ITEMS:
        if norm_text(q) in graded_blocked:
            continue
        sp = gen_v1.split_bucket(key)
        if sp == "train":
            for w in ("", "請問", "想確認"):
                for _ in range(18):
                    if rng.random() < 0.5:
                        stance_tr.append((lab, w + q, s1, s2))
                    else:
                        stance_tr.append((lab, w + q, s2, s1))
        elif sp == "dev":
            stance_v3_dev.append((lab, q, s1, s2))
        else:
            stance_v3_heldout.append((lab, q, s1, s2))
    rng.shuffle(stance_tr)
    gen_v1.write_tsv(os.path.join(args.out, "stance_v3_dev.tsv"), stance_v3_dev)
    gen_v1.write_tsv(os.path.join(args.out, "stance_v3_heldout.tsv"), stance_v3_heldout)

    # Also build combined heldout check files or ensure zero overlap across train & v3 splits
    gen_v1.write_tsv(os.path.join(args.out, "strategy_train.tsv"), strat_tr)
    gen_v1.write_tsv(os.path.join(args.out, "evidence_train.tsv"), evid_tr)
    gen_v1.write_tsv(os.path.join(args.out, "stance_train.tsv"), stance_tr)

    for name, tr_rows, hard_sets, extra_sp in [
        ("strategy", strat_tr, [nr.STRATEGY_HARD_DEV, nr.STRATEGY_HARD_HELDOUT], []),
        ("evidence", evid_tr, [nr.EVIDENCE_HARD_DEV, nr.EVIDENCE_HARD_HELDOUT], ["evidence_v3_dev.tsv", "evidence_v3_heldout.tsv"]),
        ("stance", stance_tr, [nr.STANCE_HARD_DEV, nr.STANCE_HARD_HELDOUT], ["stance_v3_dev.tsv", "stance_v3_heldout.tsv"]),
    ]:
        tr_set = {norm_text("\t".join(r[1:])) for r in tr_rows}
        tr_qs = {norm_text(r[1]) for r in tr_rows}
        for fn in [f"{name}_dev.tsv", f"{name}_heldout.tsv"] + extra_sp:
            sp_rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(args.out, fn), encoding="utf-8") if l.strip()]
            ov = sum(1 for r in sp_rows if norm_text("\t".join(r[1:])) in tr_set)
            assert ov == 0, f"LEAKAGE in {name} {fn}: {ov}"
        for idx, hs in enumerate(hard_sets):
            ov = sum(1 for r in hs if norm_text("\t".join(r[1:])) in tr_set)
            assert ov == 0, f"LEAKAGE in {name} HARD_{idx}: {ov}"
        q_ov = len(tr_qs & graded_blocked)
        assert q_ov == 0, f"LEAKAGE in {name} graded exam: {q_ov}"
        print(f"  [V3 {name:8s}] train={len(tr_rows):5d} (0 overlap with dev, v3_dev, heldout, HARD_DEV, HARD_HELDOUT, graded exam verified!)")

    build_step_splits(args.out, rng, graded_blocked)
    build_crisis_splits(args.out, rng)


if __name__ == "__main__":
    main()
