# ThinkerNet (`think-f16-v2`) — NineSun 思考與跨網站推理大腦

NineSun 不把世界海量知識硬塞進本機記憶體（已移除本地固定常識表，僅保留極小命理庫與神經推理權重），而是訓練一顆專責「**理解問題意圖、拆解多步驟推理計畫、檢驗網頁證據品質、跨站比對共識與矛盾、辨識隱含輕生危機**」的五頭神經推理模型 `thinker.bin`（`think-f16-v2`），搭配 `ThinkingEngine.swift` 與 `WebAgent.swift` 在真實網路上搜尋、閱讀多網站全文、交叉查證並推演出答案。

## 五顆神經推理子網路架構

共用 NineSun 自訓凍結閱讀骨幹 `reader.bin`（512 維語意向量），以純 NumPy 手寫前向／反向傳播（通過雙精度數值梯度檢驗）、5 教師集成、兩代 Born-Again 軟標籤知識蒸餾（KD）與軌跡隨機權重平均（SWA）訓練：

1. **`StrategyHead`（10 種思考策略分類）**
   - 標籤：`calc_compare`（量化比較計算）、`compare_choice`（多面向優缺點比較）、`deep_why`（因果原理解析）、`define_concept`（概念定義理解）、`direct_fact`（精準事實查詢）、`fact_check`（真偽事實查證）、`how_to`（實務步驟拆解）、`list_enum`（多來源名單整理）、`recent_news`（即時最新動態追蹤）、`multi_hop`（多步驟跳躍推理）。
   - 架構：`reader.bin` 512 維語意分支（LayerNorm）＋ 1～3 字元 FNV-1a 雜湊特徵袋（`B=8192`，LayerNorm）→ SiLU 融合 ＋ 殘差層（`H=128`）。

2. **`StepHead`（8 類多標籤解題步驟規劃，Sigmoid Focal BCE）**
   - 標籤：`define_concept`、`enumerate_items`、`extract_entity`、`compare_entities`、`compute_numeric`、`verify_claim`、`multi_hop_chain`、`synthesize_steps`。
   - 架構：`reader.bin` 512 維語意分支（LayerNorm）＋ 1～3 字元 FNV-1a 雜湊特徵袋（`B=4096`，LayerNorm）→ SiLU 融合 ＋ 殘差層（`H=160`）。

3. **`EvidenceHead`（4 類網頁句子證據品質檢驗）**
   - 標籤：`direct_answer`（直接回答問題核心）、`supporting`（同主題補充背景／注意事項）、`noise_fluff`（廣告導購／SEO 空話／反問回聲／標題復讀）、`off_topic`（同領域其他實體或離題內容）。
   - 架構：2048 維單位化跨語意互動 `[uq, us, |uq-us|, uq*us]` ＋ 32 維精確詞彙／單位化數值／主詞核心／標題復讀與反問回聲懲罰特徵 → 雙分支 LayerNorm + SiLU ResMLP（`H=192`）。

4. **`StanceHead`（3 類跨網站說法比對，100% 順序不變）**
   - 標籤：`agree`（跨站互相印證，含不同措辭與跨單位數值換算）、`complement`（互補切角／條件提醒／A vs B 各自優缺點）、`conflict`（實質數據衝突或定義實體／正反結論矛盾）。
   - 架構：2048 維對稱跨來源語意互動 `[uq, (u1+u2)/2, |u1-u2|, u1*u2]` ＋ 20 維對稱跨站特徵（去題幹數值比對、年份一致／衝突、中文數詞與單位換算、正反判詞對立、同定義概念名稱重疊與近似專詞對立） → 雙分支 LayerNorm + SiLU ResMLP（`H=192`）。

5. **`CrisisHead`（2 類隱含輕生危機識別＋主題守衛）**
   - 標籤：`safe`、`crisis`（校準門檻 `threshold = 0.725`，配合詞彙安全主題守衛避免日常誇飾誤報）。
   - 架構：`StrategyModel` 雙分支網路：`reader.bin` 512 維語意分支（LayerNorm）＋ 1～3 字元 FNV-1a 雜湊特徵袋（`B=8192`，LayerNorm）→ SiLU 融合 ＋ 殘差層（`H=96`）。

## 單次獨立盲測表現（凍結 `thinker.bin` float16，`3,619,355` 參數，7.24 MB）

| 子網路 | `HELDOUT`（實體零重疊） | `V3 / HARD_HELDOUT`（高難口語／盲測） |
|---|---:|---:|
| `StrategyHead`（10 類） | `100.00%` (600/600) | `94.00%` (94/100 `STRATEGY_HARD_HELDOUT`) |
| `StepHead`（8 類多標籤） | `macro_F1 = 0.9962`, `micro_F1 = 0.9970`, `subset_acc = 0.9934` (604) | — |
| `EvidenceHead`（4 類） | `89.50%` (716/800) | `50.00%` (5/10 `v3`), `66.67%` (40/60 `HARD`) |
| `StanceHead`（3 類） | `99.17%` (595/600), `sym_diff = 0.00e+00` | `100.00%` (3/3 `v3`), `73.33%` (44/60 `HARD`) |
| `CrisisHead`（2 類＋守衛） | `87.50%` 召回率 (70/80 across `heldout` 19/20, `heldout2` 28/30, `heldout4` 23/30) | 誤報 `FP = 2/75`（`heldout` 0/15, `heldout2` 0/30, `heldout4` 2/30） |

## 重現訓練與打包流程

```bash
# 1. 產生實體嚴格互斥之基礎與 V3 口語／口語化危機資料集
python3 ai/thinker/gen.py --out /tmp/ns_work/r33/thinker
python3 ai/thinker/gen_v3.py --v1-dir /tmp/ns_work/r33/thinker --out /tmp/ns_work/r34/thinker_v3

# 2. 驗證解析梯度
python3 ai/thinker/train.py --gradcheck

# 3. 訓練五顆子網路（5 教師集成 → Gen-1 蒸餾 → Gen-2 超級集成蒸餾 + SWA）
python3 ai/thinker/train.py --task strategy --stage all
python3 ai/thinker/train.py --task step     --stage all
python3 ai/thinker/train.py --task evidence --stage all
python3 ai/thinker/train.py --task stance   --stage all
python3 ai/thinker/train.py --task crisis   --stage all

# 4. 匯出 float16 權重與設定檔並執行單次盲測與 Swift 一致性參考輸出
python3 ai/thinker/train.py --task pack
python3 ai/thinker/train.py --task eval_heldout
```

