# 界面规范

现行的界面设计规范。改任何看得见的东西（页面、弹窗、按钮、提示、颜色、字、间距）之前先读这份。动画看 `docs/design/motion.md`，文字看 `docs/design/copy.md`；仓库的流程规则仍只在 `AGENTS.md` 和 `.claude/rules/`。

网页原型时期的《UI 质感准则》已并进这里，原文在 `docs/archive/ui-quality-principles.md`。

所有数值都在 `macos/Sources/Moments/Design/Paper.swift`，这份文档写它们是什么、用在哪、怎么选。第 3、4、5、9 节的表和第 6 节的档位由 `scripts/check_docs.py` 对着代码查，对不上 PR 就报红；改了 `Paper.swift` 而没改这份文档也报红（确实不用改，在 PR 描述里写一行 `Docs-not-needed: <原因>`）。`scripts/check_design.py` 在每个 PR 和 `main` 上（`guard.yml`，约 1 秒）检查 App 代码有没有绕开它们（第 9 节）。

## 1. 谁定

- 看得见的样子由 maple 定（`AGENTS.md` 的「Who decides」）。这份规范里写了的，照着做，不用再问。
- **规范没覆盖的新样式先带图问 maple**：新颜色、新字号、新圆角、新的共用件，或者想让某处和规范不一样。做一张改前/改后的对比图（虚拟机或模拟器里用合成数据截的真实截图，或单文件 HTML 样稿），用大白话说影响，他定了再加进 `Paper.swift` 和这份文档，然后才用。
- 不要为了一处新界面在页面文件里另写一套样子；共用件不够用，就扩展共用件。

## 2. 气质：暖纸

- 照片是纸，控件是玻璃。整个 App 像一叠暖色的纸：底色是米色，看得见的地方没有纯黑、没有纯白（只有 iPhone 夜里的阴影是黑的）。Mac 只有浅色模式；iPhone 浅色深色都有（深色是「夜里的纸」，见第 11 节）。
- **层次靠深浅和柔和的暖色阴影，不靠线。** 每一层和它下面那层只差 1–3% 的亮度；卡片、提示条不描边。细线（`Paper.line`）只用作分隔线。
- **衬线字只给标题和人写的话**（回忆、留言），其余都是系统字。
- 强调色（赤陶）只有一个，用在主按钮、选中、链接和需要注意的地方；出错也用它，配警示三角（第 3 节）。
- 窗口小（约 900×600）时也要好看：放不下就只留图标，放得下就图标加文字。
- 新界面交付前至少看一遍这些状态：空、加载、展开、成功、出错、减弱动态效果、小窗口。

## 3. 颜色

都在 `enum Paper` 里。用名字，不写数值；不要在别的文件里给 `Paper` 加颜色或起别名。

每个颜色两个值：白天的色值，和夜里的深色值。
深色取自定稿手机样稿的「夜里的纸」（12-03）。
Mac 锁定浅色，永远是色值那一列；iPhone 跟着系统的外观换。

<!-- ui: colours -->
| 名字 | 色值 | 深色 | 用在哪 |
|---|---|---|---|
| `Paper.canvas` | #FBF1EA | #1F1A17 | 窗口底色（`Paper.content` 是同一个） |
| `Paper.sidebar` | #F7E7DC | #1F1A17 | 侧栏，比底色深一档（只有 Mac 有侧栏，深色就是底色） |
| `Paper.raised` | #FDF8F4 | #2A2320 | 卡片、面板、提示条、聚焦的输入框，比底色亮一档 |
| `Paper.well` | #F5EAE2 | #342C28 | 输入框、小标签、成组的行，比底色深一点 |
| `Paper.wellHover` | #F1E5DC | #38312E | 指针下或按下的 well（样稿里没有，深色按浅色那一对的差距推出来） |
| `Paper.ink` | #3A2A24 | #F0E5DA | 正文、标题 |
| `Paper.muted` | #7A5D50 | #B09A8C | 说明、日期、次要文字、图标 |
| `Paper.accent` | #B04A2F | #E2805F | 主按钮、选中、链接、需要注意（出错的警示三角） |
| `Paper.line` | #EFDACB | #3D332D | 分隔线（只在深浅分不开时） |
| `Paper.rule` | #E6CDBD | #4B3F38 | 照片下面写回忆的横线 |
| `Paper.shadow` | #3A2A24 | #000000 | 阴影色，总是加透明度用：白天是暖墨色，从不用黑；夜里样稿的阴影是黑的 |
| `Paper.positive` | #5D7A4F | #A3BE92 | 成功、已加入、已同步：鼠尾草绿，唯一的成功色 |
| `Paper.partner` | #8A5A8C | #C79BC9 | 对方：头像、对方写的字 |
| `Paper.printPaper` | #FEFEFD | #E6DBCF | 冲印照片的白边，唯一接近白的面（夜里是样稿里暖灰的纸边） |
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

衬线标题只有三档（加一个纪念日专用），都在 `enum PaperType` 里。
Mac 上是固定字号，粗细一律 medium。
iPhone 上是系统文字档的衬线版，跟着系统的字号设置走；页面大标题和卡片标题照样稿用半粗（semibold）。

<!-- ui: type -->
| 名字 | Mac 字号 | iPhone | 用在哪 |
|---|---|---|---|
| `PaperType.hero` | 30 | `.largeTitle`（默认 34）半粗 | 一页只出现一次的大标题：首次打开的欢迎语；iPhone 上也是页面的大标题、封面上的篇章名 |
| `PaperType.title` | 21 | `.title3`（默认 20）半粗 | 卡片、弹窗、分段、篇章里每一天的标题；点人物或地点后「时刻」顶上的名字；空页面的标题 |
| `PaperType.heading` | 17 | `.headline`（默认 17） | 页面或面板里的小标题（「旅行前后」、地图里的列表） |
| `PaperType.numeral` | 44 | `.largeTitle`（默认 34） | 只给纪念日卡上的大日期数字 |
| `PaperType.memory` | 正文 13 衬线 | `.body`（默认 17） | 照片下面写的回忆 |
| `PaperType.comment` | 说明 12 衬线 | `.subheadline`（默认 15） | 留言；卡片上引用的一小句回忆 |
<!-- end ui -->

其余的字用系统文字档，会跟着系统的字号设置走：

| 文字档 | Mac 上的字号 | iPhone 默认字号 | 用在哪 |
|---|---|---|---|
| `.body` | 13 | 17 | 控件、按钮、正文（不写 `.font` 时就是它） |
| `.callout` | 12 | 16 | 说明文字、提示条和空页面的说明；iPhone 上大按钮的字 |
| `.subheadline` | 不用 | 15 | 只在 iPhone：玻璃按钮、提示卡的标题、次要的行 |
| `.footnote` | 不用 | 13 | 只在 iPhone：分组标题、提示卡里的灰色说明、玻璃小标 |
| `.caption` | 10 | 12 | 日期、张数、地点这类小字；数字加 `.monospacedDigit()`，宽度不跳 |
| `.caption2` | 10 加粗一点 | 11 | 小徽章上的数字；iPhone 上卡片上的小标 |
| `.headline` | 13 粗 | 17 粗 | 面板、弹出框里的无衬线小标题 |

- Mac 上不用 `.footnote`（和 `.caption` 一样大，用 `.caption`）、`.subheadline`（用 `.callout`）、`.largeTitle`，也不用 `.title`、`.title3` 这类做衬线标题（用 `PaperType`）。
- iPhone 上这几档大小各不相同，所以 `.subheadline`、`.footnote` 可以用；大标题档（`.largeTitle`、`.title`…）和衬线字照样只从 `PaperType` 来。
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

- 阴影色只用 `Paper.shadow` 加透明度，从不自己写黑或灰。
  白天它是暖墨色；iPhone 的夜里它是黑的（样稿夜里的阴影就是黑的），代码里照样只写 `Paper.shadow`。
- 卡片和提示条：两层很淡的阴影（`paperCard`、`PaperBanner` 里写好了）。浮在地图上的面板阴影深一点（`paperFloatingPanel`）。
- 照片上的白字需要压暗时，也用 `Paper.shadow`。

## 8. 共用件

同一类东西全 App 只有一个样子。下面这些除了注明的都在 `Paper.swift`，新界面直接用；不合用就扩展它，不在页面里另写一套。

| 要做的 | 用 | 说明 |
|---|---|---|
| 弹窗 | `PaperSheet` | 衬线标题（`PaperType.title`）、四周 24 的边距、底部浅色按钮条。表单标签用 `PaperFormLabel`（右对齐、在 `Grid` 里）。主按钮放最后，`.keyboardShortcut(.defaultAction)`；取消在它前面，`.keyboardShortcut(.cancelAction)` |
| 输入框 | `.textFieldStyle(.paper)` / `.textFieldStyle(.paper(invalid:))` | 浅底，聚焦时边缘加深、外面一圈淡光，不用系统的蓝框；出错时传 `invalid: true` 让边变成强调色。iPhone 上和主按钮并排、要够 44 点高时传 `.paper(minHeight:)`。贴在文字里的就地编辑可以用 `.plain` |
| 卡片 | `paperCard()` | 亮一档的底 + 柔和阴影，不描边；选中时淡淡的强调色底和边 |
| 成组的行 | `paperWell()` | 比四周深一点的凹槽 |
| 小标签 | `paperChip()` | 胶囊形，well 底；选中时淡强调色 |
| 地图上的浮动面板 | `paperFloatingPanel()` | 不透明，阴影深一点 |
| 页面顶上的提示条 | `PaperBanner` | 强调色图标、一句话和说明、回答按钮、可选的关闭（`.closable`，24×24 点命中热区带悬停圆底） |
| 空页面 | `PaperEmptyState` | 淡棕图标、衬线标题、一句说明、需要时带按钮。不用系统的 `ContentUnavailableView` |
| 等待 | `WaitingIndicator` | 0.4 秒内不显示，之后是居中的小圆底转圈，2 秒后说明在等什么（动效规范）。带进度的用进度条 `ProgressView(value:)` |
| 一行字里的等待 | `WaitingLine`（在 `Design/WaitingLine.swift`） | 设置行、状态行这种一行高的地方：0.4 秒内不显示，之后是小转圈加一句淡棕色的话。浮在页面上的等待仍用 `WaitingIndicator` |
| 出错、成功、说明的一行 | `PaperStatus(.problem, …)` / `PaperStatus(.done, …)` / `PaperStatus(.waiting, …)` / `PaperStatus(.info, …)` | 见第 3 节：要你动手是三角，会自己再试是钟，只是说明是 ⓘ |
| 一闪而过的确认 | `TransientCheckmark` | 鼠尾草绿（`Paper.positive`）小勾轻弹一下并播报旁白，2.5 秒后自己消失 |
| AI 写出来的字 | `InkRevealText` | 墨水落纸，只播一次 |
| 人脸头像 | `FaceCropView`（在 `People/PeopleScanning.swift`） | 同一个人在所有地方用同一张脸 |
| 行内小图标 | `.inlineIcon()` | 居中对齐的一行里，图标和字对齐 |
| 滚动数字 | `.rollingDigits(_:)` | 照片张数等动态数字：等宽不跳，变值时用 `Motion.quick` 滚到新数字；减弱动态效果时原地切换不滚动 |
| 大图模糊背板 | `ViewerBackdropView`（在 `Design/ViewerBackdrop.swift`） | Mac 大图浮卡背后的系统原生 HUD 材质（`NSVisualEffectView(.hudWindow, .withinWindow, state: .active)`）加暖纸/暖夜面纱，显式绑定外观防系统深浅错配；开启「降低透明度」时自动退回不透明暖底 |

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
| `text-style` | Mac：`.footnote`、`.subheadline`、`.largeTitle`，衬线配 `.title` 这类文字档；iPhone：`.largeTitle`、`.title` 这类和自己写的衬线 | 第 4 节的档位 |
| `corner-radius` | 写死的圆角数 | `PaperRadius`；iPhone 用 `PhoneRadius`（第 11 节） |
| `corner-style` | 不是连续曲线的圆角、`.cornerRadius()` | `style: .continuous`、`.rect(cornerRadius:)` |
| `spacing-scale` | 8 点以上不在档位上的间距 | `PaperMetrics.steps`、`screenInset`、`sheetInset`；iPhone 的 `PhoneMetrics` |
| `outline` | 用 `Paper.line` 给东西描边 | `paperCard`、`PaperBanner`、`paperWell` |
| `shadow` | 不是 `Paper.shadow` 的阴影 | `paperCard` 等，或 `Paper.shadow` 加透明度 |
| `empty-state` | 系统的 `ContentUnavailableView` | `PaperEmptyState` |
| `sheet-shell` | 名字叫 `…Sheet` 的弹窗却没用 `PaperSheet` | `PaperSheet`；iPhone 用 `PhoneNavigationSheet` |
| `rounded-field` | 系统圆角输入框 | `.textFieldStyle(.paper)` |
| `raw-spinner` | 裸的转圈 `ProgressView()` | `WaitingIndicator`，一行字里用 `WaitingLine` |
| `ns-alert` | `NSAlert` | `.alert`、`.confirmationDialog` |
| `ui-alert` | iPhone 上的 `UIAlertController` | `.alert`、`.confirmationDialog` |
| `animation-literal` | 自带时长或曲线的动画 | `Motion` 的八档 |
| `thumb-fallback` | 缩略图格子重新加载时先清空旧图，或没有同一张照片任意尺寸的兜底 | `ThumbnailSlot` 加 `bestCachedImage`：只有换成另一张照片才清空，加载失败保留旧图 |
| `deferred-fix` | 页面出现后才纠正：`onAppear` 里 `scrollTo`，`DispatchQueue.main.async` 之后再写状态（只放焦点不算） | 第一个布局里就给对：`scrollPosition(id:)`、`defaultScrollAnchor`、状态的初始值 |
<!-- end ui -->

- 规则之前就有的旧写法记在 `scripts/design_baseline.json`，按规则和文件记数，只许减少不许增加；改到那个文件时顺手改掉，再跑 `python3 scripts/check_design.py --update` 收紧名单。`--list <规则>` 列出某条规则的所有旧问题。
- 一行确实要例外（画进 PDF 的字号、看不见的占位按钮），在行尾或上一行单独写 `// design-allow: <规则> <原因>`。
- 给检查加新规则时，用 `python3 scripts/check_design.py --update --add-rule <规则>` 把现有的旧写法记进名单。
- 标 ready 前本地跑 `python3 scripts/check_design.py --base origin/main`。

## 10. 还没统一的旧界面

名单上的旧写法（`--list` 看具体位置）由后面的线程按页面目录分批改成本规范的样子，每个 PR 附改前改后截图；照这份规范改的不用再逐个问 maple。规范定下时（12-05）的对比图在项目文件 `design/ui-spec-2026-12-05/`。

## 11. iPhone

iPhone 版（`macos/Sources/MomentsPhone/`）用的是同一套规范：同一个 `Paper`、同样的叫法、同样的动画八档、同样的检查。
这一节只写 iPhone 和 Mac 不一样的地方。
数值都取自定稿的手机样稿（12-03 v2；深色是同一份样稿里的「夜里的纸」），代码在 `Paper.swift` 和 `macos/Sources/MomentsPhone/Design/`。
规范没写到的样子照第 1 节先带图问 maple。
（下面没加反引号的路径是还没建好的文件夹，建好的线程顺手加上，让 `scripts/check_docs.py` 开始查它们。）

- **颜色成对。** `Paper` 里每个颜色一个浅色值、一个深色值（第 3 节的表），iPhone 跟着系统的外观换。
  Mac 锁定浅色：`Paper.swift` 在 Mac 上直接用浅色那个值，Mac 的样子一点不变。
  颜色仍然只在 `Paper.swift` 里定义，iPhone 的 `Design/` 也不另加颜色。
  深色值都来自样稿：底、字、强调色这些在「夜里的纸」的色板里，`shadow` 是样稿夜里的黑阴影，`printPaper` 是样稿夜里照片的纸边。
  两个是推出来的，iPhone 上看不到：`sidebar`（只有 Mac 有侧栏，等于底色）、`wellHover`（指针悬停用，iPhone 没有指针；按浅色那一对的差距推）。
  强调色的玻璃（`PhoneGlass.prominent`、`PhoneActionButton` 的主回答）夜里照样稿仍是白天的赤陶，白字才看得清（`PhoneGlass.accentFill`）。
- **字号跟随系统设置。** iPhone 上 `PaperType` 和无衬线的字都是系统文字档（第 4 节两张表的 iPhone 一列），跟着「设置 › 显示与亮度 › 文字大小」变大变小，不写死字号。
  共用件在最大的非辅助字号下不破版：按钮和弹出面板标题的字最多换成两行，按钮跟着长高；小标只有一行，太长时字稍微缩小。
- **根页设置入口。** 「最近」「篇章」「时刻」三个根页的左上角都用系统 `gearshape` 齿轮打开「设置」，不显示人物头像；「时刻」多选时仍隐藏。
- **最近按人物筛选。** 标题下的人物横排默认收起。有人物时，导航栏右上角沿用「时刻」的系统「筛选」按钮，打开 `PhoneNavigationSheet` 中的人物横排；选择头像后面板关闭，按钮显示「筛选（1）」。再次点中同一人或在面板点「全部」会清除筛选；未选人时点「全部」跳到「时刻」的人物筛选。长按绑定菜单仍在人物头像上，且只在日常绑定可用时出现。没有人物时不显示筛选按钮。
- **两种外观都要看。** 新页面和改了的共用件，浅色、深色各截一张图；改了共用件再看一眼最大字号。
- **减弱动态效果**照 `docs/design/motion.md` 第 9 节：位移换成淡入淡出，纸飞机不飞只淡入淡出。
- **iPhone 特有的共用件**都放 `macos/Sources/MomentsPhone/Design/`，页面只用它们，不自己画玻璃、按钮或卡片（见下面的表）。
  改这个文件夹要同时改这一节，`scripts/check_docs.py` 查（改了文件夹没改这份规范会报红）。
- **页面只管排版和手势**：页面文件里不读写数据库、iCloud、相册，不写业务规则，不定颜色数值，给人看的字都在字串表里（`check_design.py` 的 `phone-data`、`phone-copy` 和上面第 9 节的规则拦）。
  放哪见 `docs/architecture.md` 的「Where iPhone code goes」。
- **巡检**：iPhone 每个页面一个巡检文件，在 macos/Tests/MomentsPhoneUITests/，文件名以页面文件夹名开头、带 `Tour`（比如 `<页面>TourUITests.swift`），各文件的组号不重复。
  新页面、弹窗、菜单、空状态、新的跳转页（`navigationDestination`）要加一站（`scripts/check_tour.py` 查）。
- **定稿清单**：maple 定过的手机样稿记在 `docs/design/approved/iphone-<页面>.md`，巡检站写 iPhone 巡检里的站号，iPhone 巡检还没有这一站就写「— 原因」（`scripts/check_mockups.py` 查）。
- **旧问题名单不收 iPhone 代码**：iPhone 代码从第一行起就干净，`--update` 遇到 iPhone 文件里的违规会拒绝记名单。

### 圆角

比 Mac 大：拿在手里的手机，系统的玻璃和弹出面板都更圆，样稿里的纸放在它们里面。
六档都在 `PhoneRadius`（`macos/Sources/MomentsPhone/Design/PhoneMetrics.swift`），转角一样用连续曲线；圆的东西用 `Capsule` 或 `Circle`。

<!-- ui: phone-corners -->
| 名字 | 圆角 | 用在哪 |
|---|---|---|
| `PhoneRadius.thumbnail` | 12 | 一行字旁边的小照片（列表里 52 点的缩略图） |
| `PhoneRadius.field` | 18 | 嵌在玻璃里的输入框；面板里引用的一小段 |
| `PhoneRadius.photo` | 22 | 单独展示的照片：一天的大图、轮播、地图 |
| `PhoneRadius.group` | 24 | 弹出面板里成组的行（`phoneGroup`） |
| `PhoneRadius.card` | 26 | 页面上的卡片和列表（`phoneCard`）、提示卡（`PhoneNotice`） |
| `PhoneRadius.panel` | 34 | 全屏照片上的玻璃面板（`phoneGlassPanel`） |
<!-- end ui -->

### 距离

- 卡片、列表、照片离屏幕左右 `PhoneMetrics.screenInset`（16），标题和正文离屏幕左右 `PhoneMetrics.textInset`（20）。
- 玻璃按钮高 `PhoneMetrics.control`（44，也是圆按钮的直径），玻璃小标高 `PhoneMetrics.chip`（32），卡片上的小标高 `PhoneMetrics.smallChip`（26）。
- 其余间距照第 6 节的档。

### 共用件

页面只用这些。
除了注明在 `Paper.swift` 的（两端共用），都在 `macos/Sources/MomentsPhone/Design/`。
调试版里的「共用件展示」页（`macos/Sources/MomentsPhone/Debug/PhoneShowcase.swift`）把它们都摆出来：启动参数 `-MomentsPhoneShowcase`，后面跟一节的名字只看那一节；启动时（`macos/Sources/MomentsPhone/App/MomentsPhoneApp.swift`）查 `PhoneShowcase.isRequested`，是就显示它而不是底栏几页。
改了共用件，在那一页浅色、深色、最大字号下各看一眼。

| 要做的 | 用 | 说明 |
|---|---|---|
| 浮在页面或照片上的按钮 | `PhoneGlassButton` | 系统的原生液态玻璃按钮样式（`.buttonStyle(.glass)` / `.buttonStyle(.glassProminent)`），44 高，自动响应 `@Environment(\.isEnabled)`（禁用时关闭按压光晕）。只有图标时是圆的（`iconOnly`，标题照样给，读屏念它），有字时是胶囊。`.regular` 在纸上；`.prominent` 是一页唯一的主操作（强调色玻璃、白字）；`.onPhoto` 压在照片上（更透、暗一点、白字）。挨着的几个放进 `GlassEffectContainer` |
| 回答页面的按钮 | `PhoneActionButton` | 主回答是系统原生强调色液态玻璃（`.buttonStyle(.glassProminent)`）、白字并自动响应禁用态；第二个回答是不带玻璃的强调色字（`.plain`）。`.large` 占满宽、52 高，放页面或弹出面板底部；`.small` 44 高，放提示卡和卡片里。最多两行；`.plain` 在辅助功能大字下不限行数，字要全部显示 |
| 小标 | `PhoneGlassChip` | 玻璃胶囊，32 高：照片上的篇章名、「还没写的」；卡片上的「共享中」用 `.small`（26 高）。前面可以放头像；可点按跳转的胶囊（如「最近」里的篇章芯片）传 `isInteractive: true` 启用系统玻璃按压形变 |
| 缩略图加载与失败重试 | `PhoneTileLoadingView`、`PhoneTileRetryButton` | iPhone 缩略图使用柔和呼吸占位（时刻网格用 `MotionTiming.breath` 0.9 秒，卡片占位 `PhoneTileLoadingView` 用 1.15 秒，开启「减弱动态效果」时保持静止）；iCloud 拉图失败时叠加 `PhoneTileRetryButton`，可见按钮保持紧凑，隐形点击热区扩展至 44×44 点（`PhoneMetrics.control`） |
| 照片上的面板 | `phoneGlassPanel()` | 写回忆、读回忆时压在全屏照片上的玻璃，圆角 34；`solid: true` 更实，长字好读 |
| 底栏 | `phoneTabBar()` | 系统的玻璃底栏，选中的是强调色；往下滚时收起，往上滚时回来；开着旁白或切换控制时一直不收起（`PhoneTabBarShrinking`）。在页面上横滑切到相邻的标签，快滑和慢滑一样（maple 2026-12-13）：快滑时起手读不到的距离和速度用允许起手那一刻看到的补上（`PhoneNativeTabSwipeStart`），手指在系统开始切页动画之前就抬起时，松手等动画开始后再交给它（`PhoneTabSwipeInteraction`） |
| 卡片、列表 | `phoneCard()` | 比底色亮一档、圆角 26、柔和阴影，不描边；夜里阴影深一些，再加一圈很淡的亮边 |
| 提示卡 | `PhoneNotice` | 强调色图标和一句话、灰色说明、回答按钮（`PhoneActionButton` 的 `.small`），磨砂玻璃、圆角 26 |
| 弹出面板（含可推出子页） | `PhoneNavigationSheet`、`PhoneSheetPage` | 全端 iPhone 弹窗统一使用系统原生 `NavigationStack` 弹窗壳（单页弹窗可省略 `path`）：系统行内标题栏、返回键、关闭键（`Button(role: .close)`）及滚动边缘液态玻璃羽化。每一页用 `PhoneSheetPage` 排（能滚，左右边距对齐 `PhoneMetrics.screenInset`，底为系统玻璃上铺 0.75 的 `Paper.raised`；占满屏的面板如设置加 `.phoneSheetFillsScreen()` 改为实心 `Paper.raised` 与 well 组底）。里面成组的行用 `phoneGroup()`；开关自动用 `.phoneSwitch`。简单的重命名确认用系统原生 `.alert` 带输入框 |
| 页面搜索 | 系统的 `.searchable` | maple 2026-12-12 拍板改用系统原生组件：「篇章」「时刻」的搜索是系统的搜索栏（在导航栏里、大标题上面），不再画纸色胶囊 |
| 几选一 | 系统的分段控件（`Picker` 加 `.pickerStyle(.segmented)`，`PhoneFilterSegmentBar`） | maple 2026-12-12 拍板改用系统原生组件：筛选面板「全部 / 还没写的 / 写过的」和类型一行。辅助功能大字号下系统控件会截字，这时改成竖排的纸色按钮 |
| 长按菜单 | 系统的 `contextMenu` 带浮起预览：`phonePhotoContextMenu`（照片）、`chapterCardContextMenu`（篇章卡片）；「时刻」网格是 `UICollectionView`，用它自己的长按菜单，浮起的是同一个 `PhonePhotoContextPreview`，菜单项也相同 | maple 2026-12-12 拍板改用系统原生组件，和相册一样：长按照片浮起整张照片（按它自己的长宽比），长按篇章卡片浮起封面大图和日期、名字、城市、张数。预览不在页面里，`PhoneThumbnails`、`ChapterShelf` 要显式传给它，否则会崩 |
| 从照片上起手的横滑 | `phoneSidewaysSwipeGuard()`（`PhoneSidewaysSwipeGuard`） | 横滑先给底栏切页和滑回上一页；两者都不要的（最右一页往左、最左一页往右、根页从左边缘起手、推入页往左），由它接住、什么也不做，起手那张照片或卡片不会被当成点按打开（maple 2026-12-12）。三个标签的根页和篇章阅读页都装；看大图页自己有翻页，不装 |
| 开关 | `.toggleStyle(.phoneSwitch)`（`PhoneSwitchStyle`） | 和样稿一样打开时是绿色，不跟强调色。用调色板里的绿（`Paper.positive`），是最接近样稿那个绿（#4F9A5E）的，不为开关另加颜色。`PhoneNavigationSheet` 里自动用它 |
| 头像 | `PhoneAvatar` | 和 Mac 同一张脸（maple 11-27）。六档：行内 20、小标里 24、建议的一行 46、「最近」的人物面板里 60、人物格子 84、一个人的页面顶上 116。小的加一圈白边（夜里是底色），大的加一圈细边和阴影，一个人的页面顶上那张加一圈宽的浅边，选中的加强调色圈；还没有脸时是 well 色 |
| 谁写过 | `writerDot(_:)`（`PhoneWriterDot`） | 照片左下角往里 8 点的 10 点小圆点，带白边：赤陶色是我，紫色是对方，一半一半是两个人都写了 |
| 等待 | `WaitingIndicator`（`Paper.swift`） | 和 Mac 一样的三档；iPhone 上小圆底是系统的玻璃 |
| 空页面、出错或成功的一行 | `PaperEmptyState`、`PaperStatus`（`Paper.swift`） | 和 Mac 一样；空页面的图标在 iPhone 上跟着字号变 |
| 首次打开的纸飞机 | `PaperPlaneMark`（`macos/Sources/Moments/Design/PaperPlaneMark.swift`） | 和 Mac 一样；深色外观下用深色图标的配色（`PaperPlaneArtwork`） |
| 写完回忆的纸飞机 | `PhonePaperPlaneSent` | `trigger` 变一次播一次，页面再出现不重播。直接画在这张照片上，不装框（maple 12-04）：左右居中，中心在屏幕高 40%，宽是屏幕的 61%；照片亮用浅色图标的配色，暗用深色图标的，带一圈很淡的光晕；淡入、飞完停一会儿、淡出。数在 `docs/design/motion.md` 第 4 节 |
| 写回忆右上角快发组合键 | `RecipientSendControl` | 位于全屏看图写作右上角的 `GlassEffectContainer` 组合液态玻璃件（`MomentsPhone/Design/RecipientSendControl.swift`，2026-12-15 拍板）：左侧为压图深玻璃头像胶囊（单圈、多圈数量、最多 2 枚可点 `×` 移出的端侧人物预选胶囊，或不发日常时的「不发到日常」，不带锁；定稿里确定只有自己看得到时写「仅自己」、带锁，由 `WordsAudience` 判断，先由 `PhotoAudience.saysOnlyMe` 关着），右侧为 44×44 点 `.prominent` 赤陶纸飞机圆钮（选不发日常时平滑形变为 `✓`，长按也可拉起收件人面板）；头像角标复用 `DailyRecipientBadge` |
| 发出后 5 秒撤回条 | `UndoSendBanner` | 浮在底栏上方的暖纸玻璃撤回条（`MomentsPhone/Design/UndoSendBanner.swift`，2026-12-15 拍板）：左侧收件人迷你叠头像，中间显示已发对象与等宽倒计时秒数（5 秒客户端真延迟、期间零网络请求），右侧「撤回」胶囊，底边贴一条随倒计时收窄的赤陶细进度线；开启「减弱动态效果」时进度线平稳步进 |
| 日常没发出去的提示 | `FailedSendNotice` | 撤回条说过「已发给」、结果没发出去时，在同一个位置出现的 `PhoneNotice`（`MomentsPhone/Design/FailedSendNotice.swift`）：说明没发出去，带上这次写的话的开头，「再试一次」用同一份草稿重发（又有 5 秒可撤回），「关闭」后不再提，写的话留在那张照片里。重开 App 还在；正在看照片、有撤回条或对方的新动态时先不出现 |
| 两处轻震 | `phoneFeedback(_:trigger:)`、`phoneFeedback(_:crossed:)` | 只有这两处：回忆写完发出去（`.memorySent`）；往下拉照片，过了松手就关的那一点（`.closeThreshold`） |

Mac 的 `PaperSheet`、`paperCard`、`paperWell`、`paperChip`、`paperFloatingPanel`、`PaperBanner` 是 Mac 的样子。
iPhone 上分别用 `PhoneNavigationSheet`、`phoneCard`、`phoneGroup`、`PhoneGlassChip`、`phoneGlassPanel`、`PhoneNotice`。
