import Foundation

/// 介面語言。
///
/// 這份程式碼同時支援四種語言。預設版本開放繁體中文與英文；
/// 帶 `LOCALE_LATIN` 旗標建置時為西班牙文與義大利文；
/// 帶 `LOCALE_ALL` 旗標建置時四種語言全部開放，可在設定裡直接切換。
public enum Lang: String, CaseIterable, Codable, Sendable {
    case zh
    case en
    case es
    case it
    case pt

    public var title: String {
        switch self {
        case .zh: return "繁體中文"
        case .en: return "English"
        case .es: return "Español"
        case .it: return "Italiano"
        case .pt: return "Português"
        }
    }

    /// 這個版本開放的語言。
    public static var available: [Lang] {
        // Myama PT é a edição só em português brasileiro. Sem troca de idioma.
        return [.pt]
    }

    /// 找不到合適語言時的預設值。
    public static var fallback: Lang { available[0] }

    /// 對應到 App 裡的 .lproj 資料夾，也就是主畫面名稱存放的地方。
    public var bundleCode: String {
        switch self {
        case .zh: return "zh-Hant"
        case .en: return "en"
        case .es: return "es"
        case .it: return "it"
        case .pt: return "pt-BR"
        }
    }

    /// 讓主畫面上的 App 名稱跟著 App 裡選的語言走。
    ///
    /// iOS 沒有讓 App 直接改主畫面名稱的方法：那個名稱是系統挑好 .lproj
    /// 之後從裡面讀出來的。系統挑哪一個 .lproj，看的是「這個 App 偏好的語言」，
    /// 而那個偏好就存在 App 自己的 AppleLanguages 設定裡。把選好的語言寫進去，
    /// 系統下次載入這個 App 的名稱時就會換成該語言的寫法。
    public func applyAsAppLanguage() {
        let d = UserDefaults.standard
        guard d.stringArray(forKey: "AppleLanguages")?.first != bundleCode else { return }
        d.set([bundleCode], forKey: "AppleLanguages")
    }

    /// 依系統語言推測，推測結果不在這個版本內時退回預設。
    public static func detect() -> Lang {
        let code = (Locale.preferredLanguages.first ?? "en").lowercased()
        let guess: Lang
        if code.hasPrefix("pt")      { guess = .pt }
        else if code.hasPrefix("zh") { guess = .zh }
        else if code.hasPrefix("es") { guess = .es }
        else if code.hasPrefix("it") { guess = .it }
        else                         { guess = .en }
        return available.contains(guess) ? guess : fallback
    }
}

/// 多語字串輔助。
///
/// 用法：`t("今日", "Today", "Hoy", "Oggi")` —— 各語言的文字並排寫在一起，方便對照。
/// 西／義文可以省略，省略時退回英文。
public struct T: Sendable {
    public let lang: Lang

    public init(_ lang: Lang) { self.lang = lang }

    /// 依目前語言取字串。
    public func callAsFunction(_ zh: String, _ en: String,
                               _ es: String? = nil, _ it: String? = nil) -> String {
        switch lang {
        case .zh: return zh
        case .en: return en
        case .es: return es ?? en
        case .it: return it ?? en
        case .pt: return T.ptUI[zh] ?? zh
        }
    }

    public var isZH: Bool { lang == .zh }

    // MARK: - 領域詞彙

    /// 「5宮」／「Palace 5」／「Palacio 5」／「Palazzo 5」
    public func palace(_ n: Int) -> String {
        if lang == .pt { return "Palácio \(n)" }
        return self("\(n)宮", "Palace \(n)", "Palacio \(n)", "Palazzo \(n)")
    }

    /// 「5宮・桃花」／「Palace 5 · Peach Blossom」
    public func palaceNamed(_ n: Int) -> String {
        "\(palace(n))\(self("・", " · "))\(Palace.shortName(n, lang: lang))"
    }

    /// 「金」／「Metal」／「Metal」／「Metallo」
    public func element(_ e: Element) -> String { e.name(lang) }

    /// 「壞」／「Adverse」／「Adverso」／「Avverso」
    public func verdict(_ v: Verdict) -> String { v.name(lang) }

    /// 「壞3因8」／「Adverse 3 from 8」
    public func reading(_ r: Reading) -> String { r.text(lang) }

    /// 判讀中間那個小字：「因」／「from」／「de」／「da」
    public var causeParticle: String { lang == .pt ? "de" : self("因", "from", "de", "da") }

    /// 「果」／「Effect」／「Efecto」／「Effetto」
    public var effectWord: String { lang == .pt ? "Efeito" : self("果", "Effect", "Efecto", "Effetto") }
    /// 「因」／「Cause」／「Causa」／「Causa」
    public var causeWord: String { lang == .pt ? "Causa" : self("因", "Cause", "Causa", "Causa") }

    public var lifeNumber: String {
        self("靈數", "Life Number", "Número de Vida", "Numero di Vita")
    }
    public var lifePalace: String {
        self("命宮", "Life Palace", "Palacio de Vida", "Palazzo della Vita")
    }

    public var yearPillar: String {
        self("年柱", "Year Pillar", "Pilar del Año", "Pilastro dell'Anno")
    }
    public var monthPillar: String {
        self("月柱", "Month Pillar", "Pilar del Mes", "Pilastro del Mese")
    }
    public var dayPillar: String {
        self("日柱", "Day Pillar", "Pilar del Día", "Pilastro del Giorno")
    }

    /// 三柱寫法：中文用全形分號，其餘用斜線
    public func triple(_ t: Triple) -> String {
        if lang == .pt { return "\(t.year) / \(t.month) / \(t.day)" }
        return self("\(t.year)；\(t.month)；\(t.day)", "\(t.year) / \(t.month) / \(t.day)")
    }

    /// 年份：「2026年」／「2026」
    public func year(_ y: Int) -> String { lang == .pt ? "\(y)" : self("\(y)年", "\(y)") }

    /// 月份縮寫
    public func month(_ m: Int) -> String {
        let i = max(1, min(12, m)) - 1
        switch lang {
        case .zh: return "\(m)月"
        case .en: return ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                          "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][i]
        case .es: return ["ene", "feb", "mar", "abr", "may", "jun",
                          "jul", "ago", "sep", "oct", "nov", "dic"][i]
        case .it: return ["gen", "feb", "mar", "apr", "mag", "giu",
                          "lug", "ago", "set", "ott", "nov", "dic"][i]
        case .pt: return ["jan", "fev", "mar", "abr", "mai", "jun",
                          "jul", "ago", "set", "out", "nov", "dez"][i]
        }
    }

    /// 日期：「2006年1月14日」／「14 Jan 2006」
    public func date(_ b: BirthDate) -> String {
        if lang == .pt { return "\(b.day) de \(month(b.month)) de \(b.year)" }
        return self("\(b.year)年\(b.month)月\(b.day)日",
             "\(b.day) \(month(b.month)) \(b.year)")
    }

    /// 年月柱的五行關係說明
    public func relation(_ r: Reading) -> String {
        if lang == .pt {
            let ey = element(r.yearElement); let em = element(r.monthElement)
            switch r.relation {
            case .same: return "ambos \(ey)"
            case .yearGeneratesMonth: return "\(ey) gera \(em) (Ano → Mês)"
            case .monthGeneratesYear: return "\(em) gera \(ey) (Mês → Ano)"
            case .yearControlsMonth: return "\(ey) domina \(em) (Ano → Mês)"
            case .monthControlsYear: return "\(em) domina \(ey) (Mês → Ano)"
            }
        }
        let ey = element(r.yearElement)
        let em = element(r.monthElement)
        let yearWord = self("年", "Year", "Año", "Anno")
        let monthWord = self("月", "Month", "Mes", "Mese")
        switch r.relation {
        case .same:
            return self("同為\(ey)", "both \(ey)", "ambos \(ey)", "entrambi \(ey)")
        case .yearGeneratesMonth:
            return self("\(ey)生\(em)（年生月）",
                        "\(ey) generates \(em) (\(yearWord) → \(monthWord))",
                        "\(ey) genera \(em) (\(yearWord) → \(monthWord))",
                        "\(ey) genera \(em) (\(yearWord) → \(monthWord))")
        case .monthGeneratesYear:
            return self("\(em)生\(ey)（月生年）",
                        "\(em) generates \(ey) (\(monthWord) → \(yearWord))",
                        "\(em) genera \(ey) (\(monthWord) → \(yearWord))",
                        "\(em) genera \(ey) (\(monthWord) → \(yearWord))")
        case .yearControlsMonth:
            return self("\(ey)剋\(em)（年剋月）",
                        "\(ey) controls \(em) (\(yearWord) → \(monthWord))",
                        "\(ey) domina \(em) (\(yearWord) → \(monthWord))",
                        "\(ey) domina \(em) (\(yearWord) → \(monthWord))")
        case .monthControlsYear:
            return self("\(em)剋\(ey)（月剋年）",
                        "\(em) controls \(ey) (\(monthWord) → \(yearWord))",
                        "\(em) domina \(ey) (\(monthWord) → \(yearWord))",
                        "\(em) domina \(ey) (\(monthWord) → \(yearWord))")
        }
    }

    /// 好／正／壞的一句話解釋
    public func verdictHint(_ v: Verdict) -> String {
        switch v {
        case .good:
            return self("年月相生", "Year and Month generate",
                        "el Año y el Mes se generan", "l'Anno e il Mese si generano")
        case .neutral:
            return self("年月同五行", "Year and Month share an element",
                        "el Año y el Mes comparten elemento",
                        "l'Anno e il Mese condividono l'elemento")
        case .bad:
            return self("年月相剋", "Year and Month control",
                        "el Año y el Mes se dominan", "l'Anno e il Mese si dominano")
        }
    }

    static let ptUI: [String: String] = [
        "・": " · ",
        "一生大運": "Pilares de toda uma vida",
        "不論出生年為何，命宮一律對應 2017 年。": "Seja qual for o ano de nascimento, o Palácio da Vida sempre corresponde a 2017.",
        "九型人格": "ENEAGRAMA",
        "九型人格資料庫": "BASE DO ENEAGRAMA",
        "九型十二宮": "Nove e Doze",
        "事情呈現出來的樣子": "Como se manifesta",
        "事情背後的起因": "O que está por trás",
        "人格概述": "Resumo",
        "今日": "Hoje",
        "今日運勢": "Leitura de hoje",
        "代號": "Nome",
        "你的名字（可留空）": "Seu nome (opcional)",
        "依出生年（預設）": "Pelo ano de nascimento (padrão)",
        "修改出生資料": "Editar dados de nascimento",
        "儲存": "Salvar",
        "出生年落在命宮的下一個位置，與大運的排法一致。": "O ano de nascimento ocupa a posição logo após o Palácio da Vida, como na disposição dos pilares.",
        "出生日期": "Data de nascimento",
        "十二宮含義": "Significados dos doze palácios",
        "十二宮盤": "Os doze palácios",
        "十二宮矩陣": "MATRIZ DOS 12 PALÁCIOS",
        "十二方面": "12 ASPECTOS",
        "取消": "Cancelar",
        "合盤": "Sinastria",
        "合盤 · 雙人協同": "Sinastria · modo em dupla",
        "合盤十二宮": "Os doze palácios combinados",
        "名字合盤": "Sinastria pelo nome",
        "命宮": "Palácio da Vida",
        "命盤": "Mapa",
        "回到今年": "HOJE",
        "因 → 果": "Causa → Efeito",
        "固定 2017 年錨點": "Âncora fixa em 2017",
        "大運": "Pilares",
        "大運十二方面": "Os doze aspectos",
        "宮": "PAL.",
        "宮位本身": "O palácio em si",
        "對方": "Parceiro",
        "對方的出生資料": "Dados da outra pessoa",
        "對方的名字": "Nome da outra pessoa",
        "年": "Ano",
        "年月同五行": "o Ano e o Mês compartilham o elemento",
        "年月相剋": "o Ano e o Mês se dominam",
        "年月相生": "o Ano e o Mês se geram",
        "年柱": "Pilar do Ano",
        "引動大運": "Aspectos do pilar ativados",
        "引動本命": "Palácios natais ativados",
        "所有資料只存在本機，不會上傳任何伺服器。": "Tudo fica guardado só neste aparelho e nunca é enviado a nenhum servidor.",
        "整年的運勢": "O ano inteiro",
        "日": "Dia",
        "日柱": "Pilar do Dia",
        "日運": "DIÁRIO",
        "晚上日運": "Noite",
        "更換合盤對象": "Trocar de pessoa",
        "月": "Mês",
        "月柱": "Pilar do Mês",
        "月運": "Mensal",
        "本命": "Natal",
        "本命十二宮盤": "O mapa natal",
        "本命資料": "Seus dados de nascimento",
        "本命資料會被刪除，無法復原。": "Seus dados de nascimento serão apagados. Não dá para desfazer.",
        "果": "Efeito",
        "流年": "Anual",
        "清除": "Apagar",
        "清除全部資料": "Apagar todos os dados",
        "清除全部資料？": "Apagar todos os dados?",
        "生日": "Nascimento",
        "由這一年起算十二年": "DOZE ANOS A PARTIR DE",
        "當前大運": "Pilar atual",
        "白天日運": "Dia",
        "目前": "AGORA",
        "空洞命書 · 九型十二宮": "NOVE E DOZE · TERMINAL",
        "英文字母": "Letras do alfabeto",
        "設定": "Ajustes",
        "語言": "Idioma",
        "資料": "Dados",
        "輸入出生日期 · 解析你的靈數人格與十二宮命盤": "Digite sua data de nascimento para decifrar seu tipo e seu mapa",
        "這一段大運的十二個方面": "Os doze aspectos deste pilar",
        "這件事發生的場域": "O terreno onde acontece",
        "進入": "Entrar",
        "運程": "Destino",
        "運程 · 大運／流年／月運": "Pilares · anual · mensal",
        "選擇年份": "ANO",
        "開始合盤": "Combinar mapas",
        "開始解析": "Começar",
        "靈數": "Número da Vida",
    ]
}
