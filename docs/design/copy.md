# 文案和多语言规范

现行的文案设计规范。改任何用户看得到的字（按钮、标题、提示、说明、App 名、权限说明）之前先读这份。仓库的流程规则仍只在 `AGENTS.md` 和 `.claude/rules/`。

`scripts/check_design.py` 在每个 PR 和 `main` 上（`guard.yml`，约 1 秒）读所有字串表，按第 6 节的术语表和中文标点规则检查。术语表和例外表就是这份文档里的两张表，检查直接读它们，所以文档和检查不会对不上。

## 1. 谁定

- 用户看得到的每个字，哪怕只改一个词，都由 maple 定（`AGENTS.md` 的「Who decides」）。PR 里把新加或改动的字串按「英文 / 中文 / 德文」列出来给他看；他看过、定过的原样用。
- 这份规范没覆盖的新说法（新功能的名字、一个新的固定叫法），先带一句推荐去问 maple，定了再加进第 4 节和第 6 节。
- 第 5 节「还没统一」里的词，新写的字串先用推荐写法。

## 2. 三种语言怎么放

- **英文是键。** 代码里写英文原文（存量键 `String(localized: "…")`、`Text("…")`；新键传功能表名，如 `String(localized: "…", table: "Translation")`、`Text("…", tableName: "Translation")`），这句英文就是字串表里的键。界面文字不在代码里写中文或德文；只有用来认文件名、地名的匹配词可以（比如认截屏文件名的「截屏」）。
- **表名请写字面量。** `String(localized:table:)`、`Text(_:tableName:)`、`LocalizedStringResource(_:table:)` 的表名参数必须直接写字符串字面量（如 `"Translation"`），不要传变量或常量，否则 Xcode 编译时的字串抽取会落回 `Localizable.xcstrings`；动态查表和单测可用 `macos/Sources/Moments/Design/L10nTable.swift` 里的表名枚举。
- **中文（简体）和德文都必须有。** 用 `scripts/add_translations.py --table <表名> TSV [PLURALS_JSON]` 加进对应功能表（不传 `--table` 时仍支持 `CATALOG TSV [PLURALS_JSON]` 旧用法）：一行一条，`键<TAB>中文<TAB>德文`；有单复数的另给一份 JSON。脚本按 Xcode 自己的格式、按键名排序（不区分大小写）插进对应位置，不动别的条目，别的分支同时加字串也不冲突。
- **按功能拆表（已有键不搬家，新键进功能表）：** 所有已有键继续留在 `macos/Sources/Moments/Resources/Localizable.xcstrings`，不迁移；以后新增的界面字串按功能放进同一 `macos/Sources/Moments/Resources/` 目录下的功能表（Mac 与 iPhone 两个 target 共用打包）：
  - `macos/Sources/Moments/Resources/FriendChapter.xcstrings`（表名 `FriendChapter`：和朋友共享的篇章）
  - `macos/Sources/Moments/Resources/MainWindow.xcstrings`（表名 `MainWindow`：Mac 主窗菜单栏、工具栏与导航壳相关）
  - `macos/Sources/Moments/Resources/Translation.xcstrings`（表名 `Translation`：翻译相关）
  - `macos/Sources/Moments/Resources/Recent.xcstrings`（表名 `Recent`：最近页与动态相关）
  - `macos/Sources/Moments/Resources/Review.xcstrings`（表名 `Review`：回顾与审阅相关）
  - `macos/Sources/Moments/Resources/Settings.xcstrings`（表名 `Settings`：设置项相关）
  - `macos/Sources/Moments/Resources/Voice.xcstrings`（表名 `Voice`：语音回忆录音、波形回放与转写相关）
  - `macos/Sources/Moments/Resources/ChapterFriends.xcstrings`（表名 `ChapterFriends`：把篇章共享给朋友）
  - 其余存量表：`macos/Sources/Moments/Resources/Localizable.xcstrings`（存量共用键，复用时不搬家）、`macos/Sources/Moments/Resources/PhotosLocalizable.xcstrings`（从「照片」App 导入的那几句）、`macos/Sources/Moments/Resources/InfoPlist.xcstrings`（App 名和照片权限说明）。
- 纯数字、符号、只给开发看的字，在字串表里标 `shouldTranslate: false`。
- **两道检查：** `scripts/check_design.py`（每个 PR，秒级）检查所有 `.xcstrings` 字串表里缺中文或德文、术语和中文标点，也检查 iPhone 视图引用的键是否存在于对应表里；`scripts/check_localization.py`（`macos.yml`，在 Mac 上）从代码重新导出一遍，抓写进了代码、却没进对应字串表的字。

## 3. 怎么写

从现有一千多条字串里总结的，新写的照着来。

- **称呼：** 对用户说「你」，不用「您」；两个人一起的事说「你们」；共享里的另一个人说「对方」。德文一律用 du。
- **说人话：** 说清这件事对你有什么影响、接下来怎么办，不写技术词。出错时说哪里不对、下一步怎么做，不只说「失败」。例：「最近的修改没能保存。在保存成功之前，它们会一直留在这里。」
- **句号：** 按钮、标题、菜单项、标签不加句号；完整的说明句加句号。
- **省略号：** 点了还要再选一步的菜单项和按钮，结尾加「…」（「重命名…」「Rename…」）；正在进行的状态也用「…」（「正在查找人脸…」）。
- **苹果的「照片」App** 写成「照片」App（直角引号括住「照片」），英文 Apple Photos，德文 Apple Fotos。
- **数字和单位：** 「%lld 张照片」「30 天」，数字前后空一格（见第 6 节）。数字会变的地方用等宽数字，宽度不跳。

## 4. 现在的叫法

产品里现在的名字，maple 12-05 按 Moments 的定位重新定过。新字串里出现这些概念，就用这里的写法；要起新名字，先照下面三条想，拿不准就问 maple。

Moments 是两个人一起写的一本相册：每张照片是一个**时刻**，在下面写下的是**回忆**，对方在下面**留言**，一段段日子订成**篇章**，写满了**做成回忆册**、**做成明信片**。

1. 用写字、纸和书、两个人的说法：写、篇、册、留言、结伴。
2. 不用电脑和数据库的词（图库、条目、项、媒体、导出、智能），也不用社交软件的词（评论）。
3. 苹果系统自己的东西照系统叫：设置、最近删除、导入、撤销、同步、备份、iCloud、「照片」App、实况照片、相簿、访达。

| 英文 | 中文 | 德文 | 说明 |
|---|---|---|---|
| Moments | Moments | Moments | App 名，不翻译 |
| Moments（页面） | 时刻 | Momente | 放全部照片的那一页（maple 12-05 定）。键是 `page.moments`，因为键 `Moments` 已经是 App 名；句子里提到这一页时中文加「」、德文加 „ “ |
| Chapters, chapter | 篇章 | Kapitel | 不叫「章节」（maple 11-02 定）；泛指一段日子的地方都叫篇章（信息栏、筛选、搜索、共享里） |
| Trip | 旅行 | Reise | 只指旅行这一类篇章（「这不是旅行…」「旅行前后」） |
| Long stay | 长住 | Langer Aufenthalt | 在一个城市待三周以上 |
| Frequent place | 常去 | Oft besucht | |
| Memory | 回忆 | Erinnerung | 每张照片下面写的那段话；不叫「记忆」 |
| Write back, reply | 留言 | Zurückschreiben, Antwort | 回忆下面对方写的话（maple 12-05 定），不叫「评论」。回复某一条留言仍叫「回复」（Reply / Antworten） |
| Earlier versions | 以前的版本 | Frühere Fassungen | 回忆改过之后能看的旧版，不叫「修改历史」 |
| Written / Not written yet | 写过的 / 还没写的 | Geschrieben / Noch nicht geschrieben | 按有没有写过回忆筛选 |
| People, person | 人物 | Personen, Person | |
| Face | 脸 | Gesicht | 说扫描的地方用「人脸」（「正在查找人脸…」）；不叫「面孔」 |
| Me | 我 | Ich | 人物关系标签（maple 12-01 定） |
| Sweetheart | 恋人 | Partner/in | 人物关系标签（maple 12-01 定） |
| Partner, your partner | 对方 | Partner, dein Partner | 共享里的另一个人；不叫「伴侣」 |
| Share, sharing | 共享 | Teilen | 设置标题、篇章上的按钮（maple 12-05 定保留） |
| Recording together with | 结伴的人 | Gemeinsam mit | 共享设置里列出对方的那一节（maple 12-05 定） |
| Shared chapters | 结伴的篇章 | Gemeinsame Kapitel | 两个人一起记录的篇章（maple 12-05 定） |
| Not in Daily | 不发到日常 | Nicht in „Alltag“ | 写回忆时选了不发日常（maple 12-24 定）。篇章共享了，对方就看得到，所以不写「只留」「仅自己」 |
| Keep for now, not in a chapter | 先存着，不放进篇章 | Erst mal sichern, ohne Kapitel | 从别的 App 分享进来时（maple 12-24 定）。以后收进共享的篇章，对方就看得到 |
| Place | 地点 | Ort | |
| Visited countries / cities | 去过的国家 / 城市 | Besuchte Länder / Städte | 不说「到访」 |
| Map | 地图 | Karte | |
| Footprints | 足迹 | Spuren | |
| Timeline | 时间线 | Zeitachse | |
| Favorites | 收藏 | Favoriten | |
| Recently Deleted | 最近删除 | Zuletzt gelöscht | 保留 30 天 |
| Import | 导入 | Importieren | |
| Apple Photos | 「照片」App | Apple Fotos | |
| Albums | 相簿 | Alben | 「照片」App 里的，和它的叫法一致；不叫「相册」 |
| Live Photos | 实况照片 | Live Photos | |
| Screenshots | 截图 | Bildschirmfotos | 不叫「截屏」 |
| Library（数据） | 资料库 | Mediathek | Moments 自己存回忆、人物、地点的那份数据，只在备份、换电脑、出错提示里出现；不叫「照片库」 |
| Sync | 同步 | Synchronisierung | |
| Backup | 备份 | Sicherung | |
| Settings | 设置 | Einstellungen | |
| AI | AI | KI | |
| Cover | 封面 | Titelbild | |
| Postcard | 明信片 | Postkarte | 入口是 Make Postcard / 做成明信片 / Postkarte gestalten |
| Memory Book | 回忆册 | Erinnerungsbuch | 入口是 Make a Memory Book… / 做成回忆册… / Erinnerungsbuch gestalten … |
| Save Memories as Text… | 把回忆存成文字… | Erinnerungen als Text sichern … | 把全部回忆存成一个文本文件 |
| Save…, Save as PDF… | 保存…、存成 PDF… | Sichern …, Als PDF sichern … | 按钮上不说「导出」 |
| Undo | 撤销 | Widerrufen | |
| OK | 好 | OK | |
| Done | 完成 | Fertig | |
| 中文引号 | 「」 | | 不用 “” |

## 5. 还没统一（等 maple 定）

现有字串里同一个意思有两种写法时记在这里，问 maple 定。定了以后：改字串，把不用的写法加进第 6 节的术语表，删掉这里那一行。在那之前，新写的先用「推荐」一列。

现在没有：12-05 记的 8 条（记忆、面孔、伴侣、照片库、旅程和行程、相册、截屏、“”）已经随重新起名一起改完，旧写法都进了术语表。

| 意思 | 现在 | 推荐 |
|---|---|---|

## 6. 检查

**术语表。** 字串表里出现「不要写」一列的写法就报红：中文、德文查对应语言的译文，英文查键和英文译文。要加一个词，在这张表里加一行就行，检查自己会读到。

- 这张表就是检查的规则。新加的一行必须是现在字串表里一处都没有的，不然 `main` 会红；已经在用的错误写法，先按第 5 节问 maple，改完字串再加。改了这张表又要直接推到 `main` 的，先跑 `python3 scripts/check_design.py`。
- 术语表只许变长。只有 maple 改了主意才删行，而且要走 PR（不直接推到 `main`）：在提交说明里加一行 `Glossary-removed: <maple 哪天怎么说的>`，不然 PR 上的检查报红。
- 表头和表头下面那一行不能改；每行四格，两个写法都用反引号括起来。读不懂的行直接报错，不会悄悄跳过。

<!-- glossary -->
| 语言 | 不要写 | 要写 | 为什么 |
|---|---|---|---|
| 中文 | `章节` | `篇章` | Chapters 的中文是「篇章」（maple 11-02 定）。 |
| 中文 | `相片` | `照片` | 全 App 都叫「照片」。 |
| 中文 | `时间轴` | `时间线` | Timeline 叫「时间线」。 |
| 中文 | `您` | `你` | 对用户说「你」，不用敬称。 |
| 中文 | `男朋友` | `恋人` | 人物关系标签用「我」「恋人」（maple 12-01 定）；说共享的另一个人用「对方」。 |
| 中文 | `女朋友` | `恋人` | 人物关系标签用「我」「恋人」（maple 12-01 定）；说共享的另一个人用「对方」。 |
| 中文 | `另一半` | `恋人` | 人物关系标签用「我」「恋人」（maple 12-01 定）；说共享的另一个人用「对方」。 |
| 中文 | `...` | `…` | 省略号是一个字符「…」。 |
| 中文 | `"` | `「」` | 中文引号用直角引号「」。 |
| 英文 | `...` | `…` | 省略号是一个字符「…」。 |
| 英文 | `"` | `“ ”` | 英文引号用弯引号 “ ”。 |
| 德文 | `...` | `…` | 省略号是一个字符「…」。 |
| 德文 | `"` | `„ “` | 德文引号用 „ “。 |
| 德文 | `Bibliothek` | `Mediathek` | Library 的德文是 Mediathek，和苹果一致。 |
| 中文 | `图库` | `时刻` | 放全部照片的那一页叫「时刻」（maple 12-05 定）；Moments 自己的那份数据叫「资料库」。 |
| 中文 | `评论` | `留言` | 回忆下面对方写的话叫「留言」（maple 12-05 定）。 |
| 中文 | `记忆` | `回忆` | 照片下面写的那段话叫「回忆」。 |
| 中文 | `面孔` | `脸` | 说人的脸用「脸」，说扫描用「人脸」。 |
| 中文 | `伴侣` | `对方` | 共享里的另一个人叫「对方」。 |
| 中文 | `照片库` | `资料库` | Moments 自己存回忆、人物、地点的那份数据叫「资料库」。 |
| 中文 | `旅程` | `旅行` | 旅行这一类叫「旅行」，泛指一段日子叫「篇章」。 |
| 中文 | `行程` | `旅行` | 旅行这一类叫「旅行」，泛指一段日子叫「篇章」。 |
| 中文 | `相册` | `相簿` | 「照片」App 里叫「相簿」。 |
| 中文 | `截屏` | `截图` | 全 App 都叫「截图」。 |
| 中文 | `到访` | `去过的` | 「到访」像公文（maple 12-05 定）。 |
| 中文 | `“` | `「」` | 中文引号用直角引号「」。 |
| 中文 | `”` | `「」` | 中文引号用直角引号「」。 |
| 英文 | `Comment` | `Reply` | 回忆下面对方写的话是留言，不是评论（maple 12-05 定）；按钮是 Write back。 |
| 英文 | `comment` | `reply` | 回忆下面对方写的话是留言，不是评论（maple 12-05 定）。 |
| 德文 | `Kommentar` | `Antwort` | 回忆下面对方写的话是留言，不是评论（maple 12-05 定）。 |
| 德文 | `kommentiert` | `geantwortet` | 回忆下面对方写的话是留言，不是评论（maple 12-05 定）。 |
<!-- end glossary -->

**中文标点和空格**（写在 `scripts/check_design.py` 里，现有字串全都符合）：

- 汉字旁边（紧挨着或隔一个空格）的逗号、句号、冒号、分号、问号、叹号用全角：，。：；？！
- 汉字旁边的括号用全角：（）
- 汉字和英文、数字、数字占位（`%lld`）、百分号之间空一格：「在这台 Mac 上」「%lld 张照片」「30 天」「50% 的」。名字、地名这类 `%@` 占位紧挨着汉字，不空格：「关于%@」「从%1$@到%2$@」。

**缺语言。** 字串表里没有中文或德文的条目报红（不用翻译的标 `shouldTranslate: false`）。

**例外。** maple 定过、确实要原样写的一条（比如快捷键「⌘,」、文件名、品牌名），在下面这张表里加一行：英文键（反引号括起来）、跳过哪条规则（`glossary` 或 `copy-punctuation`）、原因（写清 maple 哪天定的）。检查只对这一条字串跳过这一条规则。现在没有例外。

<!-- copy-exceptions -->
| 英文键 | 规则 | 原因 |
|---|---|---|
<!-- end copy-exceptions -->

报红时，消息里写着是哪一条、错在哪、该改成什么。照着改字串（用 `scripts/add_translations.py` 加的字串，直接改字串表里那一条的译文）；不要为了变绿去删术语表的行。
