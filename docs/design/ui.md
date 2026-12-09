# 界面规范

现行的界面设计规范。改任何看得见的东西（页面、弹窗、按钮、提示、颜色、字、间距）之前先读这份。动画看 `docs/design/motion.md`，文字看 `docs/design/copy.md`；仓库的流程规则仍只在 `AGENTS.md`。

网页原型时期的《UI 质感准则》已并进这里，原文在 `docs/archive/ui-quality-principles.md`。

所有数值都在 `macos/Sources/Moments/Design/Paper.swift`，这份文档写它们是什么、用在哪、怎么选。第 3、4、5、9 节的表和第 6 节的档位由 `scripts/check_docs.py` 对着代码查，对不上 PR 就报红；改了 `Paper.swift` 而没改这份文档也报红（确实不用改，在 PR 描述里写一行 `Docs-not-needed: <原因>`）。`scripts/check_design.py` 在每个 PR 和 `main` 上（`guard.yml`，约 1 秒）检查 App 代码有没有绕开它们（第 9 节）。

## 1. 谁定

- 看得见的样子由 maple 定（`AGENTS.md` 的「Who decides」）。这份规范里写了的，照着做，不用再问。
- **规范没覆盖的新样式先带图问 maple**：新颜色、新字号、新圆角、新的共用件，或者想让某处和规范不一样。做一张改前/改后的对比图（GitHub 托管 Mac 上的真实截图，或单文件 HTML 样稿），用大白话说影响，他定了再加进 `Paper.swift` 和这份文档，然后才用。
- 不要为了一处新界面在页面文件里另写一套样子；共用件不够用，就扩展共用件。

## 2. 气质：暖纸

- 照片是纸，控件是玻璃。整个 App 像一叠暖色的纸：底色是米色，没有纯黑、没有纯白。Mac 只有浅色模式；iPhone 浅色深色都有（深色是「夜里的纸」，见第 11 节）。
- **层次靠深浅和柔和的暖色阴影，不靠线。** 每一层和它下面那层只差 1–3% 的亮度；卡片、提示条不描边。细线（`Paper.line`）只用作分隔线。
- **衬线字只给标题和人写的话**（回忆、留言），其余都是系统字。
- 强调色（赤陶）只有一个，用在主按钮、选中、链接和需要注意的地方；出错也用它，配警示三角（第 3 节）。
- 窗口小（约 900×600）时也要好看：放不下就只留图标，放得下就图标加文字。
- 新界面交付前至少看一遍这些状态：空、加载、展开、成功、出错、减弱动态效果、小窗口。

## 3. 颜色

都在 `enum Paper` 里。用名字，不写数值；不要在别的文件里给 `Paper` 加颜色或起别名。

<!-- ui: colours -->
| 名字 | 色值 | 用在哪 |
|---|---|---|
| `Paper.canvas` | #FBF1EA | 窗口底色（`Paper.content` 是同一个） |
| `Paper.sidebar` | #F7E7DC | 侧栏，比底色深一档 |
| `Paper.raised` | #FDF8F4 | 卡片、面板、提示条、聚焦的输入框，比底色亮一档 |
| `Paper.well` | #F5EAE2 | 输入框、小标签、成组的行，比底色深一点 |
| `Paper.wellHover` | #F1E5DC | 指针下或按下的 well |
| `Paper.ink` | #3A2A24 | 正文、标题 |
| `Paper.muted` | #7A5D50 | 说明、日期、次要文字、图标 |
| `Paper.accent` | #B04A2F | 主按钮、选中、链接、需要注意（出错的警示三角） |
| `Paper.line` | #EFDACB | 分隔线（只在深浅分不开时） |
| `Paper.rule` | #E6CDBD | 照片下面写回忆的横线 |
| `Paper.shadow` | #3A2A24 | 阴影色（暖墨色，从不用黑），总是加透明度用 |
| `Paper.positive` | #5D7A4F | 成功、已加入、已同步：鼠尾草绿，唯一的成功色 |
| `Paper.partner` | #8A5A8C | 对方：头像、对方写的字 |
| `Paper.printPaper` | #FEFEFD | 冲印照片的白边，唯一接近白的面 |
<!-- end ui -->

- **白色（`.white`）**只用在压在照片或强调色上的字和图标；不当底色。
- **出错和成功**用 `PaperStatus`：出错是强调色的警示三角 + 墨色字，成功是鼠尾草绿加勾（maple 12-05 定）。
  出了错但不用你做什么、软件过一会儿自己再试的（断网、请求太快、服务商那边出错），用浅棕的钟 + 墨色字（`.waiting`，12-05 审查第 6 条）。
  没出错也没做成的说明（比如文件夹里只有截图，没有导入）用 `PaperStatus(.info, …)`：淡色的 ⓘ + 墨色字（整体审查第 3 条的改后图）。
  不用系统的红、绿。
  等待中的状态用 `WaitingIndicator`。
- 用 Core Graphics 画的东西（回忆册 PDF、明信片）用 `Paper.cgColor(_:opacity:)` 取同一组颜色，不另写色值。
- 浅一点的同色用 `.opacity(…)`：选中的底用强调色 0.07–0.10，压在照片上的细描边用阴影色 0.06–0.12，更淡的字用 `Paper.muted`（不要再调透明度）。

## 4. 字

衬线标题只有三档（加一个纪念日专用），都在 `enum PaperType` 里，粗细一律 medium：

<!-- ui: type -->
| 名字 | 字号 | 用在哪 |
|---|---|---|
| `PaperType.hero` | 30 | 一页只出现一次的大标题：首次打开的欢迎语 |
| `PaperType.title` | 21 | 卡片、弹窗、分段、篇章里每一天的标题；点人物或地点后「时刻」顶上的名字；空页面的标题 |
| `PaperType.heading` | 17 | 页面或面板里的小标题（「旅行前后」、地图里的列表） |
| `PaperType.numeral` | 44 | 只给纪念日卡上的大日期数字 |
| `PaperType.memory` | 正文 13 衬线 | 照片下面写的回忆 |
| `PaperType.comment` | 说明 12 衬线 | 留言；卡片上引用的一小句回忆 |
<!-- end ui -->

其余的字用系统文字档，会跟着系统的字号设置走：

| 文字档 | Mac 上的字号 | 用在哪 |
|---|---|---|
| `.body` | 13 | 控件、按钮、正文（不写 `.font` 时就是它） |
| `.callout` | 12 | 说明文字、提示条和空页面的说明 |
| `.caption` | 10 | 日期、张数、地点这类小字；数字加 `.monospacedDigit()`，宽度不跳 |
| `.caption2` | 10 加粗一点 | 小徽章上的数字 |
| `.headline` | 13 粗 | 面板、弹出框里的无衬线小标题 |

- 不用 `.footnote`（和 `.caption` 一样大，用 `.caption`）、`.subheadline`（用 `.callout`）、`.largeTitle`，也不用 `.title`、`.title3` 这类做衬线标题（用 `PaperType`）。
- SF Symbols 图标的大小也用文字档或 `.imageScale`。画进 PDF、明信片这类固定尺寸的图，字号可以写死，在那一行写明原因（第 9 节）。

## 5. 圆角

六档，都在 `enum PaperRadius` 里，转角一律用苹果的连续曲线：`RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous)` 或 `.rect(cornerRadius:)`。

<!-- ui: corners -->
| 名字 | 圆角 | 用在哪 |
|---|---|---|
| `PaperRadius.mark` | 4 | 小标记、徽章、很小的预览 |
| `PaperRadius.photo` | 6 | 照片和缩略图 |
| `PaperRadius.control` | 8 | 输入框、按钮、小块 |
| `PaperRadius.group` | 10 | 成组的行（`paperWell`）、「时刻」顶上的抬头条 |
| `PaperRadius.card` | 12 | 卡片（`paperCard`）、提示条（`PaperBanner`） |
| `PaperRadius.panel` | 14 | 浮在地图上的面板（`paperFloatingPanel`） |
<!-- end ui -->

圆的东西（小标签、筛选、头像）用 `Capsule` 或 `Circle`。

## 6. 间距

- **8 点及以下**可以随意微调（小标签、图标和字之间），整数或半点都行。
- **8 点以上**只用 `PaperMetrics.steps` 里的档：10、12、14、16、20、24、32、40、48。差 1–2 点肉眼看不出，取最近的一档。
- 有名字的固定边距：页面左右 `PaperMetrics.screenInset`（34），页面顶上 `PaperMetrics.screenTopInset`（16），弹窗四周 `PaperMetrics.sheetInset`（24）。用名字，不写数。
- 卡片内边距 14（`paperCard` 默认），成组的行 10（`paperWell` 默认）。

## 7. 阴影

- 阴影色只用 `Paper.shadow` 加透明度，从不用黑或灰。
- 卡片和提示条：两层很淡的阴影（`paperCard`、`PaperBanner` 里写好了）。浮在地图上的面板阴影深一点（`paperFloatingPanel`）。
- 照片上的白字需要压暗时，也用 `Paper.shadow`。

## 8. 共用件

同一类东西全 App 只有一个样子。下面这些除了注明的都在 `Paper.swift`，新界面直接用；不合用就扩展它，不在页面里另写一套。

| 要做的 | 用 | 说明 |
|---|---|---|
| 弹窗 | `PaperSheet` | 衬线标题（`PaperType.title`）、四周 24 的边距、底部浅色按钮条。表单标签用 `PaperFormLabel`（右对齐、在 `Grid` 里）。主按钮放最后，`.keyboardShortcut(.defaultAction)`；取消在它前面，`.keyboardShortcut(.cancelAction)` |
| 输入框 | `.textFieldStyle(.paper)` | 浅底，聚焦时边缘加深、外面一圈淡光，不用系统的蓝框。贴在文字里的就地编辑可以用 `.plain` |
| 卡片 | `paperCard()` | 亮一档的底 + 柔和阴影，不描边；选中时淡淡的强调色底和边 |
| 成组的行 | `paperWell()` | 比四周深一点的凹槽 |
| 小标签 | `paperChip()` | 胶囊形，well 底；选中时淡强调色 |
| 地图上的浮动面板 | `paperFloatingPanel()` | 不透明，阴影深一点 |
| 页面顶上的提示条 | `PaperBanner` | 强调色图标、一句话和说明、回答按钮、可选的关闭（`.closable`） |
| 空页面 | `PaperEmptyState` | 淡棕图标、衬线标题、一句说明、需要时带按钮。不用系统的 `ContentUnavailableView` |
| 等待 | `WaitingIndicator` | 0.4 秒内不显示，之后是居中的小圆底转圈，2 秒后说明在等什么（动效规范）。带进度的用进度条 `ProgressView(value:)` |
| 一行字里的等待 | `WaitingLine`（在 `Design/WaitingLine.swift`） | 设置行、状态行这种一行高的地方：0.4 秒内不显示，之后是小转圈加一句淡棕色的话。浮在页面上的等待仍用 `WaitingIndicator` |
| 出错、成功、说明的一行 | `PaperStatus(.problem, …)` / `PaperStatus(.done, …)` / `PaperStatus(.waiting, …)` / `PaperStatus(.info, …)` | 见第 3 节：要你动手是三角，会自己再试是钟，只是说明是 ⓘ |
| 一闪而过的确认 | `TransientCheckmark` | 小勾轻弹一下，2.5 秒后自己消失 |
| AI 写出来的字 | `InkRevealText` | 墨水落纸，只播一次 |
| 人脸头像 | `FaceCropView`（在 `People/PeopleScanning.swift`） | 同一个人在所有地方用同一张脸 |
| 行内小图标 | `.inlineIcon()` | 居中对齐的一行里，图标和字对齐 |

**同类统一的其他规则**

- **按钮**：一处只有一个主按钮，`.buttonStyle(.borderedProminent)`（强调色实心）；其余用默认样式；像链接的文字按钮用 `.link`；只有图标的按钮用 `.borderless` 或 `.plain`，并且一定加 `.help(…)` 和 `accessibilityLabel`。
- **提示和确认**：用 SwiftUI 的 `.alert` 或 `.confirmationDialog`，删除这类按钮标 `role: .destructive`；不用 AppKit 的 `NSAlert`。
- **菜单**：只有图标的菜单用 `.menuStyle(.borderlessButton)` 加 `.menuIndicator(.hidden)`。
- **筛选**：所有页面统一用右上角「+」右边的「筛选」按钮，首页不放常驻展开的筛选条（maple 11-27 定）。
- **动画**：从 `Motion` 的八档里选，包一层 `Motion.animation(_, reduceMotion:)`（`docs/design/motion.md`）。
- **颜色、字号、圆角、间距**：见第 3–6 节。

## 9. 检查

`scripts/check_design.py` 在 Mac 和 iPhone 的 App 代码里（各自的 `Design/` 文件夹外；颜色三条连 iPhone 的 `Design/` 也管，颜色只在 `Paper.swift` 里定义）拦这些新写法，报错用中文说该改成什么：

<!-- ui: rules -->
| 规则 | 拦什么 | 改成 |
|---|---|---|
| `color-literal` | 写死的颜色数值 | `Paper` 里有名字的颜色 |
| `system-color` | 系统颜色（`.red`、`.green`…） | `Paper` 的颜色；出错、成功用 `PaperStatus` |
| `palette` | 在别处给 `Paper` 加颜色、起别名 | 加进 `Paper.swift`（先问 maple） |
| `white-surface` | 白色当底色 | `Paper.raised`、`Paper.printPaper` |
| `font-size` | 写死的字号 | `PaperType` 或系统文字档 |
| `text-style` | `.footnote`、`.subheadline`、`.largeTitle`，衬线配 `.title` 这类文字档 | 第 4 节的档位 |
| `corner-radius` | 写死的圆角数 | `PaperRadius` |
| `corner-style` | 不是连续曲线的圆角、`.cornerRadius()` | `style: .continuous`、`.rect(cornerRadius:)` |
| `spacing-scale` | 8 点以上不在档位上的间距 | `PaperMetrics.steps`、`screenInset`、`sheetInset` |
| `outline` | 用 `Paper.line` 给东西描边 | `paperCard`、`PaperBanner`、`paperWell` |
| `shadow` | 不是 `Paper.shadow` 的阴影 | `paperCard` 等，或 `Paper.shadow` 加透明度 |
| `empty-state` | 系统的 `ContentUnavailableView` | `PaperEmptyState` |
| `sheet-shell` | 名字叫 `…Sheet` 的弹窗却没用 `PaperSheet` | `PaperSheet` |
| `rounded-field` | 系统圆角输入框 | `.textFieldStyle(.paper)` |
| `raw-spinner` | 裸的转圈 `ProgressView()` | `WaitingIndicator`，一行字里用 `WaitingLine` |
| `ns-alert` | `NSAlert` | `.alert`、`.confirmationDialog` |
| `ui-alert` | iPhone 上的 `UIAlertController` | `.alert`、`.confirmationDialog` |
| `animation-literal` | 自带时长或曲线的动画 | `Motion` 的八档 |
<!-- end ui -->

- 规则之前就有的旧写法记在 `scripts/design_baseline.json`，按规则和文件记数，只许减少不许增加；改到那个文件时顺手改掉，再跑 `python3 scripts/check_design.py --update` 收紧名单。`--list <规则>` 列出某条规则的所有旧问题。
- 一行确实要例外（画进 PDF 的字号、看不见的占位按钮），在行尾或上一行单独写 `// design-allow: <规则> <原因>`。
- 给检查加新规则时，用 `python3 scripts/check_design.py --update --add-rule <规则>` 把现有的旧写法记进名单。
- 标 ready 前本地跑 `python3 scripts/check_design.py --base origin/main`。

## 10. 还没统一的旧界面

名单上的旧写法（`--list` 看具体位置）由后面的线程按页面目录分批改成本规范的样子，每个 PR 附改前改后截图；照这份规范改的不用再逐个问 maple。规范定下时（12-05）的对比图在项目文件 `design/ui-spec-2026-12-05/`。

## 11. iPhone

iPhone 版（`macos/Sources/MomentsPhone/`）用的是同一套规范：同一个 `Paper`、同样的叫法、同样的动画八档、同样的检查。这一节只写 iPhone 和 Mac 不一样的地方。（下面没加反引号的路径是还没建好的文件夹，建好的线程顺手加上，让 `scripts/check_docs.py` 开始查它们。）具体数值由做 iPhone 设计底座的线程照定稿的手机样稿填进来（`Paper.swift` 和 MomentsPhone/Design/）；填之前，规范没写到的样子照第 1 节先问 maple。

- **颜色成对。** `Paper` 里每个颜色一个浅色值、一个深色值，深色取自定稿样稿的「夜里的纸」。Mac 锁定浅色，看到的永远是浅色那个值。颜色仍然只在 `Paper.swift` 里定义：iPhone 的 `Design/` 也不另加颜色。
- **字号跟随系统设置。** iPhone 上用系统文字档和 `PaperType`，跟着「设置 › 显示与亮度 › 文字大小」变大变小，不写死字号。iPhone 用哪几档：待设计底座线程按样稿定；定之前 `text-style` 规则按 Mac 的四档管 iPhone，定了由那个线程把规则和第 4 节一起改。
- **iPhone 特有的共用件**（玻璃按钮、底栏、底部弹出的面板、手机的间距）都放 macos/Sources/MomentsPhone/Design/，页面只用它们。改这个文件夹要同时改这一节；建这个文件夹的线程同时在 `scripts/check_docs.py` 的 `COUPLINGS` 里把它和 `docs/design/ui.md` 绑上，之后改了文件夹没改这一节会报红。iPhone 的弹窗用 `PhoneSheet`（在 MomentsPhone/Design/）或 `PaperSheet`，`check_design.py` 的 `sheet-shell` 两个都认。
- **页面只管排版和手势**：页面文件里不读写数据库、iCloud、相册，不写业务规则，不定颜色数值，给人看的字都在字串表里（`check_design.py` 的 `phone-data`、`phone-copy` 和上面第 9 节的规则拦）。放哪见 `docs/architecture.md` 的「Where iPhone code goes」。
- **巡检**：iPhone 每个页面一个巡检文件，在 macos/Tests/MomentsPhoneUITests/，文件名以页面文件夹名开头、带 `Tour`（比如 `<页面>TourUITests.swift`），各文件的组号不重复。新页面、弹窗、菜单、空状态、新的跳转页（`navigationDestination`）要加一站（`scripts/check_tour.py` 查）。
- **定稿清单**：maple 定过的手机样稿记在 `docs/design/approved/iphone-<页面>.md`，巡检站写 iPhone 巡检里的站号，iPhone 巡检还没有这一站就写「— 原因」（`scripts/check_mockups.py` 查）。
- **旧问题名单不收 iPhone 代码**：iPhone 代码从第一行起就干净，`--update` 遇到 iPhone 文件里的违规会拒绝记名单。
