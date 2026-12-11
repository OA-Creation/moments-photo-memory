import Foundation

/// Zero-download on-device visual scene taxonomy mapping Apple Vision's
/// `VNClassifyImageRequest` identifiers to trilingual (`en` / `zh-Hans` / `de`)
/// search synonyms.
///
/// Used alongside `VisualSceneTagger` (Mac) to make unannotated photos
/// searchable by common visual scenes (e.g. "beach" / "海滩" / "Strand",
/// "cat" / "猫" / "Katze", "food" / "美食" / "Essen", "sunset" / "日落").
public enum VisualSceneTags {
    /// Bump when the synonym catalog expands materially so background sweeps
    /// can refresh cached identifiers if desired.
    public static let catalogVersion = 1

    /// Default minimum Vision confidence required before persisting a scene tag.
    public static let defaultMinConfidence: Float = 0.65

    /// Maximum number of top visual scene identifiers kept per photo.
    public static let defaultLimit = 5

    /// Vision identifiers that describe screen/document artifacts rather than
    /// photographic scenes; never persisted as visual scene search tags.
    private static let excludedIdentifiers: Set<String> = [
        "adult", "appliance", "artifact", "chart", "diagram", "document",
        "electronics", "equipment", "graphic", "illustration", "machine",
        "material", "object", "other", "page", "receipt", "screen",
        "screenshot", "structure", "symbol", "text", "webpage", "whiteboard",
    ]

    /// Selects the highest-confidence, supported visual scene identifiers from
    /// raw `VNClassifyImageRequest` observations.
    public static func selectIdentifiers(
        from observations: [(identifier: String, confidence: Float)],
        minConfidence: Float = defaultMinConfidence,
        limit: Int = defaultLimit
    ) -> [String] {
        guard limit > 0 else { return [] }
        let sorted = observations.sorted { lhs, rhs in
            if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
            return lhs.identifier < rhs.identifier
        }
        var chosen: [String] = []
        var seen = Set<String>()
        for observation in sorted {
            guard observation.confidence >= minConfidence else { break }
            let normalized = normalizeIdentifier(observation.identifier)
            guard !normalized.isEmpty,
                  !excludedIdentifiers.contains(normalized),
                  synonyms[normalized] != nil,
                  seen.insert(normalized).inserted
            else { continue }
            chosen.append(normalized)
            if chosen.count >= limit { break }
        }
        return chosen
    }

    /// Expands persisted Vision identifiers into deduplicated trilingual search
    /// terms (`en` / `zh-Hans` / `de`) ready for `SearchIndex`.
    public static func searchTerms(for identifiers: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in identifiers {
            let key = normalizeIdentifier(raw)
            guard let words = synonyms[key] else { continue }
            for word in words {
                let folded = SearchFolding.fold(word)
                guard !folded.isEmpty, seen.insert(folded).inserted else { continue }
                result.append(word)
            }
        }
        return result
    }

    /// Number of Vision identifiers mapped in the trilingual catalog.
    public static var catalogCount: Int { synonyms.count }

    /// Whether `identifier` is mapped in the trilingual scene catalog.
    public static func supports(_ identifier: String) -> Bool {
        synonyms[normalizeIdentifier(identifier)] != nil
    }

    private static func normalizeIdentifier(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "-", with: "_")
    }

    /// ~180 common Apple Vision `VNClassifyImageRequest` scene/object
    /// identifiers mapped to English, Simplified Chinese, and German search words.
    public static let synonyms: [String: [String]] = [
        // Nature, coast & sky
        "beach": ["beach", "seaside", "海滩", "沙滩", "海边", "Strand"],
        "ocean": ["ocean", "sea", "大海", "海洋", "海", "Meer", "Ozean"],
        "sea": ["sea", "ocean", "海", "大海", "海面", "Meer"],
        "coast": ["coast", "shore", "coastline", "海岸", "海边", "Küste"],
        "shore": ["shore", "shoreline", "海岸", "岸边", "Ufer"],
        "wave": ["wave", "waves", "海浪", "浪花", "Welle"],
        "sand": ["sand", "沙子", "沙滩", "Sand"],
        "island": ["island", "海岛", "岛屿", "Insel"],
        "cliff": ["cliff", "悬崖", "峭壁", "Klippe"],
        "rock": ["rock", "stone", "岩石", "石头", "Felsen"],
        "sunset": ["sunset", "dusk", "日落", "夕阳", "晚霞", "落日", "Sonnenuntergang"],
        "sunrise": ["sunrise", "dawn", "日出", "朝阳", "晨曦", "Sonnenaufgang"],
        "sky": ["sky", "天空", "蓝天", "Himmel"],
        "cloud": ["cloud", "clouds", "云", "云朵", "白云", "Wolke"],
        "rainbow": ["rainbow", "彩虹", "Regenbogen"],
        "rain": ["rain", "rainy", "雨", "下雨", "雨天", "Regen"],
        "fog": ["fog", "mist", "雾", "云雾", "Nebel"],
        "snow": ["snow", "snowy", "雪", "下雪", "雪景", "Schnee"],
        "ice": ["ice", "冰", "冰雪", "Eis"],
        "glacier": ["glacier", "冰川", "Gletscher"],
        "mountain": ["mountain", "mountains", "山", "高山", "山脉", "Berg", "Gebirge"],
        "hill": ["hill", "山丘", "小山", "Hügel"],
        "valley": ["valley", "山谷", "峡谷", "Tal"],
        "canyon": ["canyon", "峡谷", "Schlucht"],
        "volcano": ["volcano", "火山", "Vulkan"],
        "cave": ["cave", "洞穴", "溶洞", "Höhle"],
        "desert": ["desert", "dune", "沙漠", "沙丘", "Wüste"],
        "forest": ["forest", "woods", "森林", "树林", "Wald"],
        "tree": ["tree", "trees", "树", "大树", "树木", "Baum"],
        "palm": ["palm", "palm tree", "棕榈", "椰子树", "Palme"],
        "palm_tree": ["palm", "palm tree", "棕榈树", "椰子树", "Palme"],
        "bamboo": ["bamboo", "竹子", "竹林", "Bambus"],
        "cactus": ["cactus", "仙人掌", "Kaktus"],
        "meadow": ["meadow", "grassland", "草地", "草原", "Wiese"],
        "field": ["field", "田野", "原野", "Feld"],
        "garden": ["garden", "花园", "庭院", "Garten"],
        "park": ["park", "公园", "Park"],
        "lake": ["lake", "湖", "湖泊", "湖边", "See"],
        "river": ["river", "河", "河流", "江", "Fluss"],
        "waterfall": ["waterfall", "瀑布", "Wasserfall"],
        "pond": ["pond", "池塘", "Teich"],
        "water": ["water", "水", "水面", "Wasser"],
        "night": ["night", "nighttime", "夜景", "夜晚", "晚上", "Nacht"],
        "night_sky": ["night sky", "stars", "星空", "夜景", "Nachthimmel"],
        "moon": ["moon", "月亮", "月色", "Mond"],
        "star": ["star", "stars", "星星", "星空", "Stern"],
        "aurora": ["aurora", "northern lights", "极光", "Polarlicht"],
        "fireworks": ["fireworks", "烟花", "焰火", "Feuerwerk"],
        "autumn": ["autumn", "fall", "秋", "秋天", "红叶", "Herbst"],
        "foliage": ["foliage", "leaves", "树叶", "红叶", "Laub"],
        "flower": ["flower", "flowers", "花", "鲜花", "花朵", "Blume"],
        "blossom": ["blossom", "bloom", "花开", "花朵", "Blüte"],
        "cherry_blossom": ["cherry blossom", "sakura", "樱花", "Kirschblüte"],
        "rose": ["rose", "玫瑰", "Rose"],
        "sunflower": ["sunflower", "向日葵", "Sonnenblume"],
        "lotus": ["lotus", "荷花", "莲花", "Lotus"],
        "tulip": ["tulip", "郁金香", "Tulpe"],
        "bouquet": ["bouquet", "花束", "Blumenstrauß"],
        "plant": ["plant", "植物", "绿植", "Pflanze"],

        // Animals & pets
        "cat": ["cat", "kitten", "猫", "猫咪", "小猫", "Katze"],
        "dog": ["dog", "puppy", "狗", "狗狗", "小狗", "Hund"],
        "pet": ["pet", "宠物", "Haustier"],
        "bird": ["bird", "鸟", "小鸟", "飞鸟", "Vogel"],
        "duck": ["duck", "鸭子", "Ente"],
        "swan": ["swan", "天鹅", "Schwan"],
        "horse": ["horse", "马", "Pferd"],
        "deer": ["deer", "鹿", "小鹿", "Hirsch", "Reh"],
        "rabbit": ["rabbit", "bunny", "兔子", "小兔", "Kaninchen", "Hase"],
        "panda": ["panda", "熊猫", "大熊猫", "Panda"],
        "elephant": ["elephant", "大象", "Elefant"],
        "lion": ["lion", "狮子", "Löwe"],
        "monkey": ["monkey", "猴子", "Affe"],
        "bear": ["bear", "熊", "Bär"],
        "sheep": ["sheep", "羊", "绵羊", "Schaf"],
        "cow": ["cow", "cattle", "牛", "奶牛", "Kuh"],
        "camel": ["camel", "骆驼", "Kamel"],
        "penguin": ["penguin", "企鹅", "Pinguin"],
        "dolphin": ["dolphin", "海豚", "Delfin"],
        "whale": ["whale", "鲸鱼", "Wal"],
        "fish": ["fish", "鱼", "金鱼", "Fisch"],
        "butterfly": ["butterfly", "蝴蝶", "Schmetterling"],
        "wildlife": ["wildlife", "animal", "动物", "野生动物", "Wildtier"],

        // Food & drink
        "food": ["food", "dish", "美食", "食物", "吃的", "Essen"],
        "meal": ["meal", "dinner", "正餐", "大餐", "美食", "Mahlzeit"],
        "breakfast": ["breakfast", "brunch", "早餐", "早饭", "Frühstück"],
        "dessert": ["dessert", "sweet", "甜品", "甜点", "Nachtisch", "Dessert"],
        "cake": ["cake", "蛋糕", "Kuchen", "Torte"],
        "pastry": ["pastry", "croissant", "点心", "糕点", "Gebäck"],
        "bread": ["bread", "面包", "Brot"],
        "ice_cream": ["ice cream", "gelato", "冰淇淋", "雪糕", "Eis"],
        "chocolate": ["chocolate", "巧克力", "Schokolade"],
        "cookie": ["cookie", "biscuit", "饼干", "Keks"],
        "fruit": ["fruit", "水果", "Obst"],
        "salad": ["salad", "沙拉", "Salat"],
        "soup": ["soup", "汤", "Suppe"],
        "noodle": ["noodle", "noodles", "ramen", "面条", "拉面", "面", "Nudeln"],
        "ramen": ["ramen", "noodles", "拉面", "面条", "Ramen"],
        "pasta": ["pasta", "spaghetti", "意面", "意大利面", "Pasta"],
        "rice": ["rice", "米饭", "炒饭", "Reis"],
        "sushi": ["sushi", "寿司", "Sushi"],
        "pizza": ["pizza", "披萨", "比萨", "Pizza"],
        "burger": ["burger", "hamburger", "汉堡", "Burger"],
        "sandwich": ["sandwich", "三明治", "Sandwich"],
        "steak": ["steak", "牛排", "Steak"],
        "barbecue": ["barbecue", "bbq", "烧烤", "烤肉", "Grillen"],
        "hot_pot": ["hot pot", "hotpot", "火锅", "Feuertopf"],
        "dumpling": ["dumpling", "dumplings", "饺子", "水饺", "Teigtasche"],
        "seafood": ["seafood", "海鲜", "Meeresfrüchte"],
        "crab": ["crab", "螃蟹", "Krabbe"],
        "shrimp": ["shrimp", "prawn", "虾", "大虾", "Garnele"],
        "coffee": ["coffee", "latte", "espresso", "咖啡", "拿铁", "Kaffee"],
        "tea": ["tea", "茶", "奶茶", "Tee"],
        "wine": ["wine", "红酒", "葡萄酒", "Wein"],
        "beer": ["beer", "啤酒", "Bier"],
        "cocktail": ["cocktail", "鸡尾酒", "调酒", "Cocktail"],
        "juice": ["juice", "果汁", "Saft"],
        "drink": ["drink", "beverage", "饮料", "饮品", "Getränk"],
        "restaurant": ["restaurant", "dining", "餐厅", "饭店", "Restaurant"],
        "cafe": ["cafe", "coffee shop", "咖啡馆", "咖啡厅", "Café"],
        "bakery": ["bakery", "面包店", "甜品店", "Bäckerei"],

        // City, architecture & landmarks
        "cityscape": ["cityscape", "city", "城市", "都市", "街景", "Stadtbild"],
        "skyline": ["skyline", "天际线", "城市天际线", "Skyline"],
        "architecture": ["architecture", "building", "建筑", "大楼", "Architektur"],
        "building": ["building", "建筑", "楼房", "Gebäude"],
        "skyscraper": ["skyscraper", "摩天大楼", "高楼", "Wolkenkratzer"],
        "tower": ["tower", "塔", "高塔", "Turm"],
        "bridge": ["bridge", "桥", "大桥", "Brücke"],
        "castle": ["castle", "城堡", "Schloss", "Burg"],
        "palace": ["palace", "宫殿", "皇宫", "Palast"],
        "church": ["church", "cathedral", "教堂", "Kirche"],
        "temple": ["temple", "寺庙", "古寺", "Tempel"],
        "mosque": ["mosque", "清真寺", "Moschee"],
        "pagoda": ["pagoda", "宝塔", "古塔", "Pagode"],
        "lighthouse": ["lighthouse", "灯塔", "Leuchtturm"],
        "fountain": ["fountain", "喷泉", "Brunnen"],
        "statue": ["statue", "sculpture", "雕像", "雕塑", "Statue"],
        "monument": ["monument", "纪念碑", "地标", "Denkmal"],
        "street": ["street", "街道", "街头", "Straße"],
        "alley": ["alley", "lane", "小巷", "胡同", "Gasse"],
        "road": ["road", "highway", "公路", "马路", "路", "Straße"],
        "plaza": ["plaza", "square", "广场", "Platz"],
        "market": ["market", "集市", "市场", "夜市", "Markt"],
        "village": ["village", "town", "村庄", "小镇", "古镇", "Dorf"],
        "farm": ["farm", "农场", "牧场", "Bauernhof"],
        "vineyard": ["vineyard", "葡萄园", "酒庄", "Weinberg"],
        "harbor": ["harbor", "harbour", "port", "港口", "码头", "Hafen"],
        "pier": ["pier", "dock", "码头", "栈桥", "Pier"],
        "museum": ["museum", "gallery", "博物馆", "美术馆", "Museum"],
        "library": ["library", "图书馆", "书店", "Bibliothek"],
        "theater": ["theater", "theatre", "剧院", "剧场", "Theater"],
        "stadium": ["stadium", "体育场", "球场", "Stadion"],
        "amusement_park": ["amusement park", "theme park", "游乐园", "乐园", "Freizeitpark"],
        "ferris_wheel": ["ferris wheel", "摩天轮", "Riesenrad"],
        "zoo": ["zoo", "动物园", "Zoo"],
        "aquarium": ["aquarium", "水族馆", "海洋馆", "Aquarium"],

        // Transport & travel
        "airplane": ["airplane", "plane", "flight", "飞机", "航班", "Flugzeug"],
        "airport": ["airport", "机场", "Flughafen"],
        "train": ["train", "railway", "火车", "高铁", "列车", "Zug"],
        "subway": ["subway", "metro", "地铁", "U-Bahn"],
        "bus": ["bus", "公交", "大巴", "Bus"],
        "car": ["car", "automobile", "汽车", "车", "自驾", "Auto"],
        "motorcycle": ["motorcycle", "motorbike", "摩托车", "Motorrad"],
        "bicycle": ["bicycle", "bike", "自行车", "单车", "Fahrrad"],
        "boat": ["boat", "小船", "游船", "船", "Boot"],
        "ship": ["ship", "cruise", "轮船", "邮轮", "Schiff"],
        "ferry": ["ferry", "渡轮", "Fähre"],
        "sailboat": ["sailboat", "yacht", "帆船", "游艇", "Segelboot"],
        "hot_air_balloon": ["hot air balloon", "热气球", "Heißluftballon"],

        // Celebrations, people & moments
        "wedding": ["wedding", "bride", "婚礼", "婚纱", "Hochzeit"],
        "birthday": ["birthday", "生日", "Geburtstag"],
        "party": ["party", "聚会", "派对", "Party", "Feier"],
        "concert": ["concert", "live music", "演唱会", "音乐会", "Konzert"],
        "festival": ["festival", "节日", "庆典", "Festival"],
        "graduation": ["graduation", "毕业", "毕业照", "Abschluss"],
        "christmas": ["christmas", "圣诞", "圣诞节", "Weihnachten"],
        "christmas_tree": ["christmas tree", "圣诞树", "Weihnachtsbaum"],
        "lantern": ["lantern", "灯笼", "花灯", "Laterne"],
        "candle": ["candle", "蜡烛", "烛光", "Kerze"],
        "fire": ["fire", "campfire", "bonfire", "火", "篝火", "Feuer"],
        "balloon": ["balloon", "气球", "Luftballon"],
        "gift": ["gift", "present", "礼物", "Geschenk"],
        "ring": ["ring", "戒指", "钻戒", "Ring"],
        "portrait": ["portrait", "人像", "肖像", "Porträt"],
        "selfie": ["selfie", "自拍", "Selfie"],
        "baby": ["baby", "infant", "宝宝", "婴儿", "Baby"],
        "child": ["child", "kid", "孩子", "小朋友", "Kind"],
        "crowd": ["crowd", "人群", "Menge"],
        "smile": ["smile", "微笑", "笑脸", "Lächeln"],

        // Sports, hobbies & home
        "camping": ["camping", "tent", "露营", "帐篷", "Camping"],
        "hiking": ["hiking", "trail", "徒步", "爬山", "远足", "Wandern"],
        "skiing": ["skiing", "ski", "滑雪", "Skifahren"],
        "swimming": ["swimming", "游泳", "Schwimmen"],
        "swimming_pool": ["swimming pool", "pool", "泳池", "游泳池", "Schwimmbad"],
        "surfing": ["surfing", "surf", "冲浪", "Surfen"],
        "sailing": ["sailing", "帆船", "航海", "Segeln"],
        "cycling": ["cycling", "骑行", "Radfahren"],
        "running": ["running", "jogging", "跑步", "Laufen"],
        "climbing": ["climbing", "攀岩", "Klettern"],
        "fishing": ["fishing", "钓鱼", "Angeln"],
        "golf": ["golf", "高尔夫", "Golf"],
        "tennis": ["tennis", "网球", "Tennis"],
        "soccer": ["soccer", "football", "足球", "Fußball"],
        "basketball": ["basketball", "篮球", "Basketball"],
        "yoga": ["yoga", "瑜伽", "Yoga"],
        "gym": ["gym", "fitness", "健身", "健身房", "Fitnessstudio"],
        "skateboard": ["skateboard", "滑板", "Skateboard"],
        "guitar": ["guitar", "吉他", "Gitarre"],
        "piano": ["piano", "钢琴", "Klavier"],
        "book": ["book", "reading", "书", "书本", "阅读", "Buch"],
        "painting": ["painting", "art", "画", "绘画", "油画", "Gemälde"],
        "camera": ["camera", "相机", "Kamera"],
        "home": ["home", "house", "家", "家里", "Zuhause"],
        "bedroom": ["bedroom", "卧室", "Schlafzimmer"],
        "kitchen": ["kitchen", "厨房", "Küche"],
        "living_room": ["living room", "客厅", "Wohnzimmer"],
        "office": ["office", "desk", "办公室", "书桌", "Büro"],
        "laptop": ["laptop", "computer", "笔记本电脑", "电脑", "Laptop"],
        "window": ["window", "窗", "窗户", "窗外", "Fenster"],
        "balcony": ["balcony", "terrace", "阳台", "露台", "Balkon"],
        "stairs": ["stairs", "staircase", "楼梯", "台阶", "Treppe"],
        "umbrella": ["umbrella", "雨伞", "伞", "Regenschirm"],
        "sunglasses": ["sunglasses", "墨镜", "太阳镜", "Sonnenbrille"],
    ]
}
