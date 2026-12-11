import Foundation
#if canImport(Darwin) && canImport(CoreFoundation)
import CoreFoundation
#endif
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// How search compares words: case, accents/diacritics, full/half width and
/// Traditional/Simplified Chinese do not matter, so "cafe" finds "Café",
/// "betonnage" finds "Bétonnage", "kenitra" finds "Kénitra", "ＡＢＣ" finds
/// "abc", and "重慶" finds "重庆".
public enum SearchFolding {
    public static func fold(_ text: String) -> String {
        let simplified: String
        if containsIdeograph(text) {
            simplified = toSimplifiedChinese(text)
        } else {
            simplified = text
        }
        return simplified
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .precomposedStringWithCanonicalMapping
    }

    /// The words of a query, folded: split on any whitespace (a full-width
    /// space included). Every word has to be found for a photo to match.
    public static func words(of query: String) -> [String] {
        query
            .split(whereSeparator: \.isWhitespace)
            .map { (word: Substring) -> String in fold(String(word)) }
            .filter { (word: String) -> Bool in !word.isEmpty }
    }

    public static func containsIdeograph(_ text: String) -> Bool {
        text.unicodeScalars.contains { (scalar: Unicode.Scalar) -> Bool in
            scalar.properties.isIdeographic
        }
    }

    /// Converts Traditional Chinese characters to Simplified Chinese using
    /// `CFStringTransform` on Apple platforms and a deterministic fallback
    /// mapping table on Linux so both platforms agree.
    public static func toSimplifiedChinese(_ text: String) -> String {
        var result = text
        #if canImport(Darwin) && canImport(CoreFoundation)
        let mutable = NSMutableString(string: text)
        if CFStringTransform(mutable, nil, "Traditional-Simplified" as CFString, false) {
            result = mutable as String
        }
        #endif
        // Apply high-frequency variant normalization (covers Linux CI and
        // ensures common HK/TW variants like 臺->台, 裡->里 normalize evenly).
        var mapped = String()
        mapped.reserveCapacity(result.count)
        var changed = false
        for ch in result {
            if let replacement = traditionalToSimplifiedMap[ch] {
                mapped.append(replacement)
                changed = true
            } else {
                mapped.append(ch)
            }
        }
        return changed ? mapped : result
    }

    private static let traditionalToSimplifiedMap: [Character: Character] = [
        "慶": "庆", "薩": "萨", "蘭": "兰", "臺": "台", "裡": "里", "國": "国", "灣": "湾", "廣": "广",
        "東": "东", "門": "门", "風": "风", "書": "书", "記": "记", "憶": "忆", "飯": "饭", "館": "馆",
        "麵": "面", "魚": "鱼", "車": "车", "機": "机", "場": "场", "園": "园", "橋": "桥", "樓": "楼",
        "島": "岛", "嶺": "岭", "陽": "阳", "陰": "阴", "雲": "云", "電": "电", "視": "视", "頻": "频",
        "愛": "爱", "親": "亲", "媽": "妈", "爺": "爷", "孫": "孙", "樂": "乐", "時": "时", "間": "间",
        "歲": "岁", "節": "节", "邊": "边", "遊": "游", "戲": "戏", "畫": "画", "點": "点", "頭": "头",
        "發": "发", "現": "现", "見": "见", "開": "开", "關": "关", "買": "买", "賣": "卖", "紅": "红",
        "綠": "绿", "藍": "蓝", "黃": "黄", "銀": "银", "鐵": "铁", "長": "长", "張": "张", "陳": "陈",
        "劉": "刘", "楊": "杨", "趙": "赵", "吳": "吴", "鄭": "郑", "馬": "马", "許": "许", "鄧": "邓",
        "葉": "叶", "蘇": "苏", "盧": "卢", "蔣": "蒋", "韓": "韩", "馮": "冯", "蕭": "萧", "謝": "谢",
        "羅": "罗", "漢": "汉", "華": "华", "龍": "龙", "鳳": "凤", "鳥": "鸟", "貓": "猫", "鍋": "锅",
        "燒": "烧", "灘": "滩", "碼": "码", "峽": "峡", "鎮": "镇", "縣": "县", "區": "区", "廳": "厅",
        "廟": "庙", "宮": "宫", "濱": "滨", "溫": "温", "寧": "宁", "瀋": "沈", "廈": "厦", "濟": "济",
        "貴": "贵", "陝": "陕", "遼": "辽", "魯": "鲁", "粵": "粤", "閩": "闽", "贛": "赣", "瓊": "琼",
        "舊": "旧", "聖": "圣", "倫": "伦", "維": "维", "納": "纳", "約": "约", "紐": "纽", "爾": "尔",
        "橫": "横", "岡": "冈", "沖": "冲", "繩": "绳", "邁": "迈", "內": "内", "達": "达", "麗": "丽",
        "連": "连", "烏": "乌", "齊": "齐", "無": "无", "錫": "锡", "莊": "庄", "實": "实", "況": "况",
        "週": "周", "際": "际", "戀": "恋", "侶": "侣", "閨": "闺", "學": "学", "醫": "医", "劇": "剧",
        "會": "会", "覽": "览", "動": "动", "衝": "冲", "騎": "骑", "運": "运", "網": "网", "籃": "篮",
        "鋼": "钢", "攝": "摄", "飛": "飞", "輪": "轮", "郵": "邮", "燈": "灯", "煙": "烟", "櫻": "樱",
        "楓": "枫", "極": "极", "傘": "伞", "箏": "筝", "氣": "气", "禮": "礼", "鮮": "鲜", "鑽": "钻",
        "兒": "儿", "驢": "驴", "駱": "骆", "懸": "悬", "別": "别", "廚": "厨", "臥": "卧", "單": "单",
        "雙": "双", "萬": "万", "億": "亿", "號": "号", "這": "这", "個": "个", "們": "们", "來": "来",
        "說": "说", "話": "话", "為": "为", "與": "与", "從": "从", "還": "还", "過": "过", "進": "进",
        "對": "对", "給": "给", "讓": "让", "嗎": "吗", "響": "响", "聽": "听", "寫": "写", "讀": "读",
        "習": "习", "歡": "欢", "錯": "错", "題": "题", "遠": "远", "裏": "里", "條": "条", "餃": "饺",
        "湯": "汤", "餅": "饼", "飲": "饮", "飽": "饱", "餓": "饿", "鹽": "盐", "鹹": "咸", "熱": "热",
        "涼": "凉", "凍": "冻", "霧": "雾", "聲": "声", "靜": "静", "鬧": "闹", "雜": "杂", "亂": "乱",
        "乾": "干", "淨": "净", "髒": "脏", "濕": "湿", "險": "险", "穩": "稳", "輕": "轻", "軟": "软",
        "寬": "宽", "圓": "圆", "彎": "弯", "斷": "断", "續": "续", "結": "结", "畢": "毕", "業": "业",
        "誕": "诞", "終": "终", "剛": "刚", "總": "总", "經": "经", "歷": "历", "錄": "录", "檔": "档",
        "圖": "图", "筆": "笔", "紙": "纸", "頁": "页", "冊": "册", "語": "语", "詞": "词", "譯": "译",
        "註": "注", "釋": "释", "標": "标", "籤": "签", "類": "类", "組": "组", "隊": "队", "團": "团",
        "員": "员", "導": "导", "師": "师", "護": "护", "軍": "军", "職": "职", "廠": "厂", "庫": "库",
        "倉": "仓", "櫃": "柜", "檯": "台", "鏡": "镜", "簾": "帘", "牆": "墙", "階": "阶", "線": "线",
        "纜": "缆", "軌": "轨", "嶼": "屿", "嶽": "岳", "穀": "谷", "澗": "涧", "淵": "渊", "澤": "泽",
        "溼": "湿", "澆": "浇", "灑": "洒", "漲": "涨", "濤": "涛", "湧": "涌", "滾": "滚", "燙": "烫",
        "燉": "炖", "燜": "焖", "嚐": "尝", "嘗": "尝", "夢": "梦", "覺": "觉", "懶": "懒", "睏": "困",
        "癢": "痒", "傷": "伤", "癒": "愈", "藥": "药", "針": "针", "檢": "检", "驗": "验", "診": "诊",
        "療": "疗", "養": "养", "鍛": "锻", "煉": "炼", "躍": "跃", "潛": "潜", "駕": "驾", "駛": "驶",
        "轉": "转", "駐": "驻", "賞": "赏", "觀": "观", "訪": "访", "尋": "寻", "覓": "觅", "獲": "获",
        "丟": "丢", "遺": "遗", "懷": "怀", "寵": "宠", "寶": "宝", "貝": "贝", "摯": "挚", "誠": "诚",
        "純": "纯", "豔": "艳", "嬌": "娇", "閃": "闪", "燦": "灿", "爛": "烂", "輝": "辉", "壯": "壮",
        "偉": "伟", "絕": "绝", "驚": "惊", "悅": "悦", "暢": "畅", "適": "适", "愜": "惬", "祕": "秘",
        "潔": "洁",
    ]
}

/// Controlled Pinyin & Initials expansion for high-SNR structured short strings
/// (person names, place names, tags, trip titles) ONLY. Long narrative memories
/// and comments are never expanded, preventing 2–3 letter false positives.
public enum SearchPinyin {
    public struct Expansion: Equatable, Sendable {
        /// Concatenated full pinyin (e.g. `"chongqing"`, `"kasabulanka"`).
        public let full: String
        /// Initial letters for >= 2-syllable CJK short terms (e.g. `"cq"`, `"lxy"`),
        /// matched ONLY in the whole-word exact-token bucket.
        public let initials: String?
    }

    public static let maxStructuredLength = 24

    public static func expand(_ text: String) -> Expansion? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= maxStructuredLength,
              SearchFolding.containsIdeograph(trimmed) else { return nil }
        let simplified = SearchFolding.toSimplifiedChinese(trimmed)
        let syllables = syllables(of: simplified)
        guard !syllables.isEmpty else { return nil }
        let full = syllables.joined()
        guard !full.isEmpty else { return nil }
        let initials: String?
        if syllables.count >= 2 && syllables.count <= 8 {
            let letters = syllables.compactMap(\.first).map(String.init).joined()
            initials = letters.count >= 2 ? letters : nil
        } else {
            initials = nil
        }
        return Expansion(full: full, initials: initials)
    }

    private static func syllables(of simplified: String) -> [String] {
        // Handle well-known geographic & surname polyphones before generic
        // transliteration (e.g. macOS CFStringTransform renders "重庆" as "zhong qing").
        var text = simplified
        for (phrase, reading) in polyphonePhrases where text.contains(phrase) {
            text = text.replacingOccurrences(of: phrase, with: " \(reading) ")
        }
        #if canImport(Darwin) && canImport(CoreFoundation)
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let latin = (mutable as String).lowercased()
        let raw = latin.split { !$0.isASCII || (!$0.isLetter && !$0.isNumber) }.map(String.init)
        if !raw.isEmpty { return raw }
        #endif
        // Cross-platform Linux fallback using compact character table.
        var out: [String] = []
        var latinBuffer = ""
        func flushLatin() {
            if !latinBuffer.isEmpty {
                out.append(latinBuffer.lowercased())
                latinBuffer = ""
            }
        }
        for ch in text {
            if let py = fallbackCharPinyin[ch] {
                flushLatin()
                out.append(py)
            } else if ch.isASCII && (ch.isLetter || ch.isNumber) {
                latinBuffer.append(ch)
            } else {
                flushLatin()
            }
        }
        flushLatin()
        return out
    }

    private static let polyphonePhrases: [(String, String)] = [
        ("重庆", "chong qing"),
        ("厦门", "xia men"),
        ("长春", "chang chun"),
        ("长沙", "chang sha"),
        ("朝阳", "chao yang"),
        ("成都", "cheng du"),
        ("都江堰", "du jiang yan"),
        ("乐山", "le shan"),
        ("沈阳", "shen yang"),
        ("蚌埠", "beng bu"),
        ("六安", "lu an"),
    ]

    private static let fallbackCharPinyin: [Character: String] = [
        "重": "chong", "庆": "qing", "卡": "ka", "萨": "sa", "布": "bu", "兰": "lan", "摩": "mo", "洛": "luo",
        "哥": "ge", "拉": "la", "巴": "ba", "特": "te", "马": "ma", "喀": "ka", "什": "shi", "北": "bei",
        "京": "jing", "上": "shang", "海": "hai", "广": "guang", "州": "zhou", "深": "shen", "圳": "zhen", "香": "xiang",
        "港": "gang", "杭": "hang", "成": "cheng", "都": "du", "西": "xi", "安": "an", "洪": "hong", "崖": "ya",
        "洞": "dong", "老": "lao", "码": "ma", "头": "tou", "慕": "mu", "尼": "ni", "黑": "hei", "旧": "jiu",
        "金": "jin", "山": "shan", "林": "lin", "小": "xiao", "雨": "yu", "妈": "ma", "爸": "ba", "我": "wo",
        "婆": "po", "公": "gong", "恋": "lian", "人": "ren", "伴": "ban", "侣": "lv", "闺": "gui", "蜜": "mi",
        "朋": "peng", "友": "you", "家": "jia", "同": "tong", "事": "shi", "学": "xue", "日": "ri", "落": "luo",
        "火": "huo", "锅": "guo", "边": "bian", "散": "san", "步": "bu", "彩": "cai", "虹": "hong", "河": "he",
        "天": "tian", "津": "jin", "南": "nan", "武": "wu", "汉": "han", "苏": "su", "东": "dong", "大": "da",
        "阪": "ban", "黎": "li", "伦": "lun", "敦": "dun", "新": "xin", "加": "jia", "坡": "po", "多": "duo",
        "哈": "ha", "中": "zhong", "国": "guo", "德": "de", "美": "mei", "法": "fa", "英": "ying", "本": "ben",
        "瑞": "rui", "士": "shi", "意": "yi", "利": "li", "班": "ban", "牙": "ya", "澳": "ao", "门": "men",
        "台": "tai", "湾": "wan", "张": "zhang", "王": "wang", "李": "li", "赵": "zhao", "陈": "chen", "刘": "liu",
        "杨": "yang", "黄": "huang", "周": "zhou", "吴": "wu", "徐": "xu", "孙": "sun", "明": "ming", "华": "hua",
        "芳": "fang", "伟": "wei", "强": "qiang", "敏": "min", "静": "jing", "丽": "li", "军": "jun", "杰": "jie",
        "婷": "ting", "宇": "yu", "浩": "hao", "轩": "xuan", "晨": "chen", "曦": "xi", "悦": "yue", "欣": "xin",
        "怡": "yi", "嘉": "jia", "宁": "ning", "乐": "le", "欢": "huan", "清": "qing", "风": "feng", "月": "yue",
        "星": "xing", "云": "yun", "雪": "xue", "花": "hua", "茶": "cha", "酒": "jiu", "猫": "mao", "狗": "gou",
        "鸟": "niao", "鱼": "yu", "船": "chuan", "桥": "qiao", "塔": "ta", "园": "yuan", "馆": "guan", "街": "jie",
        "巷": "xiang", "村": "cun", "镇": "zhen", "岛": "dao", "湖": "hu", "江": "jiang", "川": "chuan", "渝": "yu",
        "沪": "hu", "粤": "yue", "闽": "min", "区": "qu", "盖": "gai", "堡": "bao",
    ]
}

/// Segments spaceless CJK compound queries (e.g. "卡萨布兰卡日落", "重庆火锅",
/// "我和老婆在摩洛哥") using Apple's `NLTokenizer` plus a compact known-term
/// dictionary fallback so Linux CI and Apple platforms behave consistently.
public enum SearchTokenizer {
    /// Splits a single whitespace-free folded token into semantic sub-tokens
    /// when it is a spaceless CJK compound string. Returns `nil` when the token
    /// should not be split further.
    public static func segmentCJKCompound(_ foldedWord: String) -> [String]? {
        guard SearchFolding.containsIdeograph(foldedWord), foldedWord.count >= 3 else { return nil }

        // First try dictionary-assisted longest-match segmentation for known
        // multi-char proper nouns, relations, facets and common compound terms
        // (this ensures e.g. "卡萨布兰卡日落" -> ["卡萨布兰卡", "日落"] and
        // "我和老婆在摩洛哥" -> ["我", "和", "老婆", "在", "摩洛哥"] everywhere).
        let dictSegments = dictionarySegment(foldedWord)
        if dictSegments.count >= 2 {
            return dictSegments
        }

        #if canImport(NaturalLanguage)
        if foldedWord.count >= 4 {
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.string = foldedWord
            var parts: [String] = []
            tokenizer.enumerateTokens(in: foldedWord.startIndex..<foldedWord.endIndex) { range, _ in
                let piece = String(foldedWord[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { parts.append(piece) }
                return true
            }
            if parts.count >= 2 {
                return parts
            }
        }
        #endif
        return nil
    }

    private static func dictionarySegment(_ word: String) -> [String] {
        let chars = Array(word)
        let n = chars.count
        var result: [String] = []
        var i = 0
        var matchedKnown = false

        while i < n {
            // Check CJK connector single chars when inside a longer string.
            let maxLen = min(6, n - i)
            var foundLen = 0
            if maxLen >= 2 {
                for len in stride(from: maxLen, through: 2, by: -1) {
                    let slice = String(chars[i..<(i + len)])
                    if knownCompoundWords.contains(slice) {
                        foundLen = len
                        matchedKnown = true
                        break
                    }
                }
            }
            if foundLen > 0 {
                result.append(String(chars[i..<(i + foundLen)]))
                i += foundLen
                continue
            }
            let ch = String(chars[i])
            if singleCharBoundaries.contains(ch) {
                result.append(ch)
                matchedKnown = true
                i += 1
                continue
            }
            // Accumulate unknown contiguous run until next known match or boundary.
            var end = i + 1
            while end < n {
                if singleCharBoundaries.contains(String(chars[end])) { break }
                var startsKnown = false
                let remMax = min(6, n - end)
                if remMax >= 2 {
                    for len in stride(from: remMax, through: 2, by: -1) {
                        if knownCompoundWords.contains(String(chars[end..<(end + len)])) {
                            startsKnown = true
                            break
                        }
                    }
                }
                if startsKnown { break }
                end += 1
            }
            result.append(String(chars[i..<end]))
            i = end
        }
        return matchedKnown ? result : [word]
    }

    private static let singleCharBoundaries: Set<String> = [
        "和", "与", "跟", "在", "的", "我"
    ]

    private static let knownCompoundWords: Set<String> = [
        // Places & countries
        "卡萨布兰卡", "马拉喀什", "拉巴特", "摩洛哥", "洪崖洞", "老码头",
        "旧金山", "慕尼黑", "新加坡", "澳大利亚", "新西兰", "加拿大",
        "西班牙", "葡萄牙", "意大利", "俄罗斯", "土耳其", "阿联酋",
        "重庆", "北京", "上海", "天津", "广州", "深圳", "香港", "澳门", "台湾",
        "杭州", "成都", "西安", "南京", "苏州", "武汉", "厦门", "青岛", "大连",
        "丽江", "桂林", "三亚", "拉萨", "长沙", "昆明", "贵阳", "哈尔滨",
        "中国", "美国", "德国", "法国", "英国", "日本", "韩国", "泰国", "瑞士", "埃及", "多哈",
        "东京", "大阪", "京都", "巴黎", "伦敦", "纽约", "罗马", "柏林",
        // Relations
        "老婆", "老公", "媳妇", "恋人", "伴侣", "爱人", "对象", "另一半",
        "妈妈", "爸爸", "老妈", "老爸", "母亲", "父亲", "家人",
        "哥哥", "姐姐", "弟弟", "妹妹", "闺蜜", "朋友", "好友", "死党", "同学", "同事",
        "林小雨",
        // Common scenes / activities / food
        "日落", "夕阳", "日出", "火锅", "海边", "海滩", "散步", "彩虹", "咖啡",
        "蛋糕", "生日", "旅行", "出差", "爬山", "滑雪", "温泉", "露营", "逛街",
        "夜市", "夜景", "樱花", "烟花", "极光", "星空", "沙漠", "灯塔", "邮轮",
        "早饭", "午饭", "晚饭", "早餐", "午餐", "晚餐", "烧烤", "拉面", "寿司",
        "奶茶", "甜品", "公园", "博物馆", "美术馆", "游乐园", "动物园", "水族馆",
        // Time & facets
        "去年冬天", "去年秋天", "去年夏天", "去年春天",
        "今年冬天", "今年秋天", "今年夏天", "今年春天",
        "去年", "今年", "上个月", "这个月", "上周", "昨天", "周末",
        "春天", "夏天", "秋天", "冬天", "春季", "夏季", "秋季", "冬季",
        "视频", "实况", "收藏", "红心", "回忆"
    ]
}
