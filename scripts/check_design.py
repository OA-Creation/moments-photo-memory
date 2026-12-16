#!/usr/bin/env python3
"""Hold the app to its shared design, shared components and architecture.

Reads the Swift sources and String Catalogs (comments and string contents
are ignored) and fails, in about a second, when code adds:

  UI            a hard-coded colour, system colour, font size, corner radius
                or animation; a text style or spacing off the scale in
                docs/design/ui.md; a square-cornered rounded rectangle; white
                as a surface; an outline in Paper.line; colours defined
                outside Paper.swift; a bare spinner, a system text field, the
                system's empty page or a sheet without the shared shell; an
                NSAlert; a shadow that is not Paper's
  flicker       a thumbnail cell that blanks while it reloads (clears its
                picture before the load, or has no stand-in of any size:
                thumb-fallback); a page that corrects itself after its first
                frame (scrollTo in onAppear, a state write after
                DispatchQueue.main.async: deferred-fix)
  architecture  logging around MomentsLog, a save that can fail silently,
                image decoding outside the shared decoders, a whole-table
                @Query of photos or faces in a view, UI or Apple-only
                frameworks in MomentsCore, AppKit in a file the iPhone app
                shares
  copy          a catalog entry without German or Chinese; a word or mark
                that the glossary in docs/design/copy.md rules out (章节
                for Chapters…); half-width punctuation, or no space
                between Chinese and Latin letters or digits, in Chinese
  iPhone        everything above in macos/Sources/MomentsPhone too
                (colours even in its Design/, since they live only in
                Paper.swift); in its pages (not App/ or Debug/) any
                reading or writing of the store, iCloud or Photos; outside
                its Design/ a UIAlertController; anywhere in it, shown text
                Localizable.xcstrings lacks.
                iPhone code is never on the list below: it starts clean.

Code that broke a rule before the rule existed is listed per rule and file
in scripts/design_baseline.json. A file may only go down on that list:
more cases than listed fails, and so does fewer in a file the pull request
changed (run --update to lower the list, so nobody can add the case back
later). With --base the list is also held to the base branch's, so raising a
number by hand fails; a renamed file keeps its count. A single line that
truly needs an exception says so at its end, or on a line of its own just
above it:
    // design-allow: <rule> <reason>

Usage:
  check_design.py [--base REF]   check; with --base, mark lines the branch added,
                                 hold the files it changed to the list and the
                                 list to REF's
  check_design.py --update       lower the list to what is left (never raises
                                 a rule's total)
  check_design.py --update --add-rule RULE
                                 also list the cases of a rule just added to
                                 the check (only a rule the list has no entry for)
  check_design.py --list RULE    print every listed case of one rule
  check_design.py --advisory     print places worth a look when a page flickers
                                 (task keys that re-run, loading branches); only
                                 hints, never a failure, and the guard skips it
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pr_commits  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
APP = 'macos/Sources/Moments/'
CORE = 'macos/MomentsCore/Sources/MomentsCore/'
DESIGN = APP + 'Design/'
# The iPhone app: pages only lay out and handle gestures (docs/architecture.md,
# "Where iPhone code goes"). Its Design/ holds the iPhone's shared components;
# App/ and Debug/ wire the data and sync in and are not pages.
PHONE = 'macos/Sources/MomentsPhone/'
PHONE_DESIGN = PHONE + 'Design/'
PHONE_PLUMBING = (PHONE + 'App/', PHONE + 'Debug/')
# What an iPhone sheet may be built on: the Mac's shell, or the iPhone's own
# in MomentsPhone/Design/ (docs/design/ui.md, iPhone).
# PhoneNavigationSheet: an iPhone sheet whose rows push subpages (maple
# 2026-12-12), docs/design/ui.md, iPhone shared components.
SHEET_SHELLS = ('PaperSheet', 'PhoneSheet', 'PhoneNavigationSheet')
# String Catalogs under Resources/ that SwiftUI Text/String(localized:) can look up
# (Localizable is the default; per-feature tables like Translation, Recent, Review
# and Settings are selected explicitly with table:/tableName:). InfoPlist holds
# bundle metadata only.
STRINGS_DIR = APP + 'Resources/'
DEFAULT_STRINGS_TABLE = 'Localizable'
EXCLUDED_STRINGS_TABLES = frozenset({'InfoPlist'})
PAPER = DESIGN + 'Paper.swift'
BASELINE = 'scripts/design_baseline.json'
SHARED_LIST = 'macos/ios-shared-sources.txt'
UI_SPEC = 'docs/design/ui.md'

SYSTEM_COLORS = r'(?:red|green|blue|orange|yellow|purple|pink|gray|grey|teal|mint|indigo|brown|cyan)'
# UIKit's colours that change with light and dark: the iPhone's way around the
# Paper pairs.
UI_SEMANTIC = (r'(?:label|secondaryLabel|tertiaryLabel|quaternaryLabel|separator|opaqueSeparator|link|'
               r'placeholderText|lightText|darkText|tintColor|\w*[sS]ystem\w*(?:Background|Fill)\w*)')


class Rule:
    def __init__(self, rule_id, scope, pattern, message, exclude=(), flags=0):
        self.id = rule_id
        # 'app-ui'     how things look, in Mac and iPhone code outside Design/
        # 'mac-ui'     how things look, in Mac code outside Design/
        # 'ui-colour'  colours: everywhere but the Mac's Design/ (Paper.swift)
        # 'phone-ui'   how things look, in iPhone code outside its Design/
        # 'phone-page' iPhone code that is not App/ or Debug/
        # 'app'        Mac and iPhone app code; 'core' the package; 'app+core'
        self.scope = scope
        self.pattern = re.compile(pattern, flags) if isinstance(pattern, str) else pattern
        self.message = message
        self.exclude = tuple(exclude)

    def applies(self, path: str) -> bool:
        if any(path == e or path.startswith(e) for e in self.exclude):
            return False
        mac_ui = path.startswith(APP) and not path.startswith(DESIGN)
        phone_ui = path.startswith(PHONE) and not path.startswith(PHONE_DESIGN)
        if self.scope == 'app-ui':
            return mac_ui or phone_ui
        if self.scope == 'mac-ui':
            return mac_ui
        if self.scope == 'ui-colour':
            return mac_ui or path.startswith(PHONE)
        if self.scope == 'phone-ui':
            return phone_ui
        if self.scope == 'phone-page':
            return path.startswith(PHONE) and not path.startswith(PHONE_PLUMBING)
        if self.scope == 'app':
            return path.startswith((APP, PHONE))
        if self.scope == 'core':
            return path.startswith(CORE)
        return path.startswith((APP, CORE, PHONE))


class SpinnerCall:
    """Finds a ProgressView that spins: one with no value (`ProgressView()`,
    `ProgressView("Loading")`, `ProgressView { … }`). A progress bar passes:
    `value:` or `timerInterval:` among its arguments, or a single Progress
    object named as one (`ProgressView(progress)`, `ProgressView(model.importProgress)`)."""

    START = re.compile(r'\bProgressView\s*([({])')
    PROGRESS_OBJECT = re.compile(r'\s*(?:[a-z_]\w*\.)*\w*[pP]rogress\w*\s*$')
    DETERMINATE = re.compile(r'\b(?:value|timerInterval)\s*:')

    def search(self, text: str):
        for match in self.START.finditer(text):
            if match.group(1) == '{':
                return match
            depth, i = 1, match.end()
            while i < len(text) and depth:
                depth += {'(': 1, ')': -1}.get(text[i], 0)
                i += 1
            arguments = text[match.end():i - 1] if not depth else text[match.end():]
            if self.DETERMINATE.search(arguments) or self.PROGRESS_OBJECT.match(arguments) and arguments.strip():
                continue
            return match
        return None


def paper_steps(root: Path = ROOT) -> frozenset[float]:
    """The spacing steps above 8 points, read from `PaperMetrics.steps` in
    Paper.swift so the check and the design layer cannot disagree."""
    text = (root / PAPER).read_text(encoding='utf-8')
    match = re.search(r'static\s+let\s+steps\s*:\s*\[CGFloat\]\s*=\s*\[([^\]]*)\]', text)
    if not match:
        raise SystemExit(f'{PAPER} 里找不到 `PaperMetrics.steps`（间距档位），规范检查要读它。请恢复。')
    return frozenset(float(v) for v in re.findall(r'\d+(?:\.\d+)?', match.group(1)))


class OffScaleSpacing:
    """Finds a padding or stack spacing written as a number above 8 points
    that is not one of `PaperMetrics.steps`. Small values fit small things
    and are free; a value worked out in code is not a literal."""

    LIMIT = 8
    PADDING = re.compile(r'\.padding\(\s*(?:\.\w+\s*,\s*|\[[^\]]*\]\s*,\s*)?(\d+(?:\.\d+)?)\s*\)')
    SPACING = re.compile(r'\b(?:spacing|horizontalSpacing|verticalSpacing)\s*:\s*(\d+(?:\.\d+)?)\b(?!\s*[-+*/.])')
    INSETS = re.compile(r'\bEdgeInsets\(([^()]*)\)')

    def __init__(self):
        self._steps = None

    @property
    def steps(self) -> frozenset[float]:
        if self._steps is None:
            self._steps = paper_steps()
        return self._steps

    def off(self, value: str) -> bool:
        number = float(value)
        return number > self.LIMIT and number not in self.steps

    def search(self, text: str):
        found = [m for m in self.PADDING.finditer(text) if self.off(m.group(1))]
        found += [m for m in self.SPACING.finditer(text) if self.off(m.group(1))]
        found += [m for m in self.INSETS.finditer(text)
                  if any(self.off(v) for v in re.findall(r':\s*(\d+(?:\.\d+)?)\b(?!\s*[-+*/.])', m.group(1)))]
        return min(found, key=lambda m: m.start()) if found else None


LINE_RULES = [
    Rule('color-literal', 'ui-colour',
         # Numbers written in; a colour computed from values (a synthetic
         # thumbnail's hue) is not a design value.
         r'\b(?:Color|NSColor|UIColor|CGColor)\s*\(\s*(?:\.\w+\s*,\s*)?(?:red|hue|white|srgbRed|calibratedRed|'
         r'deviceRed|displayP3Red|calibratedWhite|genericGray|calibratedHue|deviceWhite)\s*:\s*[\d.]|#colorLiteral',
         '颜色写死了。用 Paper 色板里有名字的颜色（Paper.ink、muted、accent、canvas、raised、well、line、'
         'shadow…，见 macos/Sources/Moments/Design/Paper.swift）。色板里没有合适的，先在 Paper 里加一个'
         '有名字、写明用途的颜色；新颜色要 maple 看过。'),
    Rule('system-color', 'ui-colour',
         rf'\b(?:Color|NSColor|UIColor)\.(?:{SYSTEM_COLORS}|system[A-Z]\w*)\b|'
         rf'\bUIColor\.(?:{UI_SEMANTIC})\b|\bColor\(\s*(?:uiColor\s*:\s*)?(?:UIColor)?\.(?:system[A-Z]\w*|{UI_SEMANTIC})\b|'
         rf'\b(?:foregroundStyle|foregroundColor|fill|tint|background|stroke|strokeBorder|border)\(\s*\.{SYSTEM_COLORS}\b',
         '用了系统颜色（.red、.green…），它不在 Paper 色板里，和暖纸配色不搭。换成 Paper 里的颜色。'
         '出错、成功用 PaperStatus（出错是强调色的警示三角 + 墨色字，不用红；成功是 Paper.positive 的鼠尾草绿），'
         '对方用 Paper.partner。压在照片或强调色上的白字可以用 .white。见 docs/design/ui.md。'),
    Rule('font-size', 'app-ui',
         r'\.system\(\s*size\s*:|\bFont\.custom\(|\.custom\(\s*"|\bNSFont\.(?:systemFont|boldSystemFont|'
         r'monospacedSystemFont)\(\s*ofSize|\bNSFont\(\s*name\s*:|'
         r'\bUIFont\.(?:systemFont|boldSystemFont|italicSystemFont|monospacedSystemFont|'
         r'monospacedDigitSystemFont)\(\s*ofSize|\bUIFont\(\s*name\s*:',
         '字号写死了。衬线标题用 PaperType：hero 30（欢迎语）、title 21（卡片、弹窗、分段、每天的标题）、'
         'heading 17（页面或面板里的小标题）；正文和说明用系统文字档（.body、.callout、.caption、.headline，'
         '会跟着系统的字号设置走）；SF Symbols 图标也用文字档或 .imageScale。这几档都不合适，先带图问 maple，'
         '再在 Paper 里加一档。画进 PDF、明信片这类固定尺寸的图，或看不见的占位按钮，在这一行写 '
         '`// design-allow: font-size <原因>`。见 docs/design/ui.md。'),
    Rule('animation-literal', 'app-ui',
         r'(?<![\w.])(?<!progressViewStyle\()(?:Animation)?\.(?:easeInOut|easeIn|easeOut|linear|spring|interpolatingSpring|'
         r'interactiveSpring|snappy|smooth|bouncy|timingCurve)\b(?!\s*:)|\bwithAnimation\s*\{|\.animation\(\s*\.default\b|'
         r'\bAnimation\.default\b',
         '动画写了自己的时长或曲线。从 Motion 的八档里选（Motion.press、quick、move、open、close、toss、'
         'pop；淡入淡出用 Motion.fadeIn、fadeOut、settle），并用 Motion.animation(_, reduceMotion:) 包一层，'
         '让「减弱动态效果」打开时不播。不带参数的 withAnimation { } 用的是系统默认动画，也要换成 Motion '
         '的档位。档位不够用，先改 MotionTempo.swift 并让 maple 看过。'),
    Rule('raw-spinner', 'app-ui',
         SpinnerCall(),
         '直接用了系统的转圈 ProgressView。等待状态用 WaitingIndicator：0.4 秒内不显示，之后是居中的小圆底'
         '转圈，2 秒后再说明在等什么（maple 定的三档）。带进度的进度条（ProgressView(value:)、'
         'ProgressView(某个 Progress)）不受影响。'),
    Rule('rounded-field', 'app-ui',
         r'\.textFieldStyle\(\s*\.roundedBorder\b|\bRoundedBorderTextFieldStyle\b',
         '输入框用了系统圆角框。用 .textFieldStyle(.paper)：浅色底，聚焦时边缘加深、外面一圈淡光，'
         '全 App 一样。贴在文字里的就地编辑可以用 .plain。'),
    Rule('ns-alert', 'app-ui',
         r'\bNSAlert\s*(?:\(|\.init\b)',
         '用了 AppKit 的 NSAlert。提示和确认用 SwiftUI 的 .alert 或 .confirmationDialog，'
         '让样子、按钮顺序和快捷键全 App 一致。'),
    Rule('shadow', 'app-ui',
         re.compile(r'\.shadow\((?![^)]*\b(?:Paper|LibraryPalette)\.shadow\b)'),
         '阴影没用 Paper 的暖色（Paper.shadow），会是冷灰或黑色。卡片用 paperCard，浮在地图上的面板用 '
         'paperFloatingPanel；确实要自己画阴影，颜色用 Paper.shadow 加透明度。'),
    Rule('text-style', 'mac-ui',
         r'\.font\(\s*(?:Font)?\.(?:footnote|subheadline|largeTitle)\b|'
         r'\.system\(\s*\.(?:footnote|subheadline|caption2|largeTitle|title|title2|title3|headline)\s*,\s*design\s*:\s*\.serif\b',
         '字的档位不在规范里。无衬线只用四档：.body（控件、正文）、.callout（说明）、.caption（日期、张数这类'
         '小字，数字加 .monospacedDigit()）、.headline（面板里的小标题）。Mac 上 footnote、caption2 和 caption '
         '一样大，用 .caption；subheadline 用 .callout。衬线标题用 PaperType.hero / title / heading，人写的回忆'
         '和评论用 PaperType.memory / comment。iPhone 的档位见 docs/design/ui.md 的 iPhone 一节。'),
    # The iPhone's text styles differ in size where the Mac's do not, so it
    # uses more of them (docs/design/ui.md, iPhone); titles and serif text
    # still come only from PaperType.
    Rule('text-style', 'phone-ui',
         r'\.font\(\s*(?:Font)?\.(?:largeTitle|title|title2|title3)\b|'
         r'\.system\(\s*\.(?:largeTitle|title|title2|title3)\b|'
         r'\.system\(\s*\.\w+\s*,\s*design\s*:\s*\.serif\b|\bdesign\s*:\s*\.serif\b|\.fontDesign\(\s*\.serif\b',
         '字的档位不在规范里。iPhone 的无衬线用系统文字档：.body（正文、行）、.callout（说明）、.subheadline'
         '（按钮、次要的行）、.footnote（分组标题、灰色说明）、.caption（日期、张数，数字加 .monospacedDigit()）、'
         '.caption2（小徽章）、.headline（无衬线小标题），都会跟着系统的字号设置走。标题和衬线字只用 PaperType：'
         'hero（页面大标题、封面上的篇章名）、title（卡片、弹出面板、每天的标题）、heading（面板里的小标题）、'
         'memory（回忆）、comment（留言）。见 docs/design/ui.md 的 iPhone 一节。'),
    Rule('corner-radius', 'app-ui',
         r'\bcornerRadius\s*:\s*\d|\.cornerRadius\(\s*\d',
         '圆角写死了。用 PaperRadius 的六档：mark 4（小标记）、photo 6（照片、缩略图）、control 8（输入框、'
         '按钮、小块）、group 10（成组的行、抬头条）、card 12（卡片、提示条）、panel 14（地图上的浮动面板）；'
         '圆的用 Capsule 或 Circle。iPhone 用 PhoneRadius 的六档：thumbnail 12、field 18、photo 22、group 24、'
         'card 26、panel 34（MomentsPhone/Design/PhoneMetrics.swift）。都不合适，先带图问 maple，再加一档。'),
    Rule('corner-style', 'app-ui',
         r'\bRoundedRectangle\(\s*cornerRadius\s*:(?:(?!\bstyle\s*:)[^()])*\)|\.cornerRadius\(',
         '转角没用连续曲线。写成 RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous)，或用 '
         '.rect(cornerRadius:)，和全 App 的卡片、按钮一样圆润；.cornerRadius() 已过时，换成 '
         '.clipShape(.rect(cornerRadius: …))。'),
    Rule('spacing-scale', 'app-ui',
         OffScaleSpacing(),
         '间距不在档位上。8 点以下可以随意微调；8 点以上只用 PaperMetrics.steps 里的 10、12、14、16、20、24、'
         '32、40、48。页面左右边距用 PaperMetrics.screenInset（34），弹窗边距用 PaperMetrics.sheetInset（24）；'
         'iPhone 页面左右边距用 PhoneMetrics.screenInset（16），文字离屏幕边用 PhoneMetrics.textInset（20）。'
         '取最近的一档；差 1–2 点肉眼看不出。'),
    Rule('white-surface', 'app-ui',
         re.compile(r'\.(?:fill|background)\((?:[^()]|\([^()]*\))*?(?:\bColor\.white\b|(?<![\w.])\.white\b)'),
         '白色当了底色。暖纸里没有纯白：纸面用 Paper.raised（比底色亮一档），照片的白边用 Paper.printPaper。'
         '压在照片或强调色上的白字、白图标照旧用 .white。'),
    Rule('outline', 'app-ui',
         r'\.(?:stroke|strokeBorder)\((?:[^()]|\([^()]*\))*?\b(?:Paper|LibraryPalette)\.line\b',
         '用细线描了边。暖纸靠深浅和柔和阴影分层，不靠线：卡片用 paperCard，页面顶上的提示条用 PaperBanner，'
         '成组的行用 paperWell。Paper.line 只用作分隔线。'),
    Rule('empty-state', 'app-ui',
         r'\bContentUnavailableView\b',
         '空页面用 PaperEmptyState（淡棕图标、衬线标题、一句说明，需要时带按钮），不用系统的 '
         'ContentUnavailableView：它的粗黑体标题和灰色大图标和暖纸不搭。'),
    Rule('ui-alert', 'phone-ui',
         r'\bUIAlertController\b',
         '用了 UIKit 的 UIAlertController。iPhone 上的提示和确认也用 SwiftUI 的 .alert 或 .confirmationDialog，'
         '和 Mac 用同一套写法、同样的按钮顺序。'),
    Rule('phone-data', 'phone-page',
         r'^\s*(?:@\w+\s+)*import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?'
         r'(?:SwiftData|CoreData|CloudKit|Photos)\b|'
         r'\b(?:ModelContext|ModelContainer|FetchDescriptor|NSFetchRequest|NSManagedObjectContext)\b|'
         r'\bCK[A-Z]\w*|\bPH(?!Picker)[A-Z]\w*|@Query\b|\.model(?:Context|Container)\b',
         'iPhone 页面只管排版和手势，不直接读写数据库、iCloud 或相册。要显示什么从共用层拿（LibraryStore、'
         'PhotoReplica、TimelineDocument 和各页面的显示计算），缺什么就去扩它们，Mac 和 iPhone 一起受益；'
         '把数据和同步接进来的代码放 MomentsPhone/App/。见 docs/architecture.md 的「Where iPhone code goes」。'),
    Rule('palette', 'ui-colour',
         r'\bextension\s+(?:Paper|LibraryPalette)\b|\btypealias\s+\w+\s*=\s*Paper\b',
         '颜色只在 macos/Sources/Moments/Design/Paper.swift 里定义（iPhone 也用它，浅色深色成对），别处不加色、'
         '不起别名，直接用 Paper.xxx。'
         '需要新颜色，先带图问 maple，定了加进 Paper 并写进 docs/design/ui.md。'),
    Rule('log', 'app+core',
         r'(?<![\w.])(?:Swift\.)?(?:print|debugPrint|NSLog)\s*\(|(?<![\w.])(?:os\.)?(?:os_log|Logger)\s*\(',
         '日志要走 MomentsLog（App 唯一的日志出口，进系统日志和诊断报告，并去掉个人信息）。print、NSLog '
         '或自建 Logger 的输出进不了诊断，还可能把个人数据打到控制台。',
         exclude=(APP + 'Diagnostics/MomentsLog.swift',)),
    Rule('silent-save', 'app',
         r'\btry\?\s*(?:[\w.?]*\.)?(?:\w*[cC]ontext|ctx)\??\.save\(\s*\)',
         '保存用 context.saveOrReport()：失败会记日志并在窗口底部提示，改动留在屏幕上等下一次保存，'
         '不会像 try? save() 那样悄悄丢掉。',
         exclude=(APP + 'Diagnostics/SaveProblems.swift',)),
    Rule('image-decode', 'app',
         r'\b(?:NSImage|UIImage|CIImage)\s*\(\s*(?:contentsOf|contentsOfFile|data|byReferencing)\b|'
         r'\bCGImageSourceCreate(?:WithURL|WithData|Incremental)\b',
         '直接解码图片了。图片要在主线程外解码：用 ImageDecoding 和 ThumbnailCache，从 Apple 照片取图用 '
         'PhotoKitAssetSource。只读元数据、不解码像素的话，在这一行加 '
         '`// design-allow: image-decode 只读元数据`。',
         exclude=(APP + 'Library/ImageDecoding.swift', APP + 'Library/ThumbnailCache.swift',
                  APP + 'Import/Photos/PhotoKitAssetSource.swift')),
    Rule('whole-table-query', 'app',
         # Matched on the attribute joined with the declaration after it.
         r'@Query\b.*?\bvar\s+\w+\s*:\s*\[\s*(?:MediaItem|FaceObservation)\s*\]',
         '用 @Query 读照片或人脸：SwiftData 在主线程上把匹配的行全读进来，5 万张时会卡住（加了筛选条件'
         '也一样）。照片列表读 LibraryStore，搭页面读 PhotoReplica 的记录（见 docs/architecture.md 的 '
         'shared paths）。'),
]

# MomentsCore imports are read with the #if branches Linux and the iPhone
# build take (scan_swift).
CORE_IMPORT_MESSAGE = ('MomentsCore 要在 Linux 上编译，还要给 iPhone 共用：不能引界面或 Apple 专属框架。要用就放进 '
                       'App（macos/Sources/Moments），或包在 #if canImport(...) 里并给 Linux 留一条路。')

# Rules checked outside LINE_RULES (scan_swift, sheet_shell, scan_catalog, scan).
OTHER_RULES = {'core-import', 'sheet-shell', 'ios-shared', 'catalog-languages', 'glossary',
               'copy-punctuation', 'catalog-json', 'phone-copy', 'thumb-fallback', 'deferred-fix',
               'vision-lane'}

CATALOG_LANGUAGES = ('de', 'zh-Hans')

# The copy guide holds two tables the catalog check reads, so the guide and
# the check can never disagree: the glossary (a new term is one row there,
# not a change here) and the entries maple approved as they are.
COPY_SPEC = 'docs/design/copy.md'
LANGUAGES = {'中文': 'zh-Hans', '德文': 'de', '英文': 'en'}
LANGUAGE_NAMES = {code: name for name, code in LANGUAGES.items()}
COPY_RULES = ('glossary', 'copy-punctuation')
GLOSSARY_HEADER = ['语言', '不要写', '要写', '为什么']
EXCEPTIONS_HEADER = ['英文键', '规则', '原因']
# A pull request that takes a term out of the glossary says why in a commit
# message, since only maple changing a term is a reason.
GLOSSARY_REMOVED = re.compile(r'^[ \t]*Glossary-removed[ \t]*[:：][ \t]*([^\s<].{3,}?)\s*$', re.I | re.M)


class Term:
    def __init__(self, language: str, wrong: str, right: str, why: str):
        self.language, self.wrong, self.right, self.why = language, wrong, right, why


class CopyGuide:
    def __init__(self, terms: list[Term], exceptions: dict[str, set[str]]):
        self.terms, self.exceptions = terms, exceptions


class BadCopyGuide(Exception):
    def __init__(self, line: int, message: str):
        super().__init__(message)
        self.line = line


def read_table(text: str, name: str, header: list[str]) -> tuple[int, list[tuple[int, list[str]]]]:
    """(line of the start marker, [(line, cells)]) of the one table between
    `<!-- NAME -->` and `<!-- end NAME -->`. It starts with exactly `header`
    and the line under it; anything else that is not a full row is an error,
    so a mistyped row never quietly stops checking."""
    start, end, rows, seen = None, None, [], 0
    for number, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if re.fullmatch(rf'<!--\s*{name}\s*-->', stripped):
            if start is not None:
                raise BadCopyGuide(number, f'{COPY_SPEC} 里有两张 {name} 表。只留一张（`<!-- {name} -->` 只写一次）。')
            start = number
            continue
        if re.fullmatch(rf'<!--\s*end {name}\s*-->', stripped):
            if start is None or end is not None:
                raise BadCopyGuide(number, f'{COPY_SPEC} 里 `<!-- end {name} -->` 前面没有对应的 `<!-- {name} -->`。')
            end = number
            continue
        if start is None or end is not None or not stripped:
            continue
        seen += 1
        cells = [c.strip() for c in stripped.strip('|').split('|')] if stripped.startswith('|') else []
        if seen == 1:
            if cells != header:
                raise BadCopyGuide(number, (
                    f'{COPY_SPEC} 的 {name} 表第一行要是表头「| {" | ".join(header)} |」。'))
            continue
        if seen == 2:
            if not re.fullmatch(r'\|[\s:|-]+\|', stripped):
                raise BadCopyGuide(number, f'{COPY_SPEC} 的 {name} 表第二行要是表头下面的「|---|…|」。')
            continue
        if len(cells) != len(header) or '\\' in stripped:
            raise BadCopyGuide(number, (
                f'{COPY_SPEC} 第 {number} 行读不懂：每行 {len(header)} 格（{" | ".join(header)}），'
                '格子里不能有竖线或反斜杠。'))
        rows.append((number, cells))
    if start is None or end is None:
        raise BadCopyGuide(start or 1, (
            f'{COPY_SPEC} 里找不到完整的 {name} 表（`<!-- {name} -->` 到 `<!-- end {name} -->`）。'
            '它是字串表检查的规则来源，请恢复。'))
    return start, rows


def code_cell(cell: str) -> str | None:
    match = re.fullmatch(r'`([^`]+)`', cell)
    return match.group(1) if match else None


def read_copy_guide(text: str) -> CopyGuide:
    start, rows = read_table(text, 'glossary', GLOSSARY_HEADER)
    terms = []
    for number, (language, wrong, right, why) in rows:
        if language not in LANGUAGES or not code_cell(wrong) or not code_cell(right) or not re.search(r'\w', why):
            raise BadCopyGuide(number, (
                f'术语表第 {number} 行读不懂：语言写 中文、德文 或 英文，两个写法都用反引号括起来，并写上为什么。'))
        terms.append(Term(LANGUAGES[language], code_cell(wrong), code_cell(right), why))
    if not terms:
        raise BadCopyGuide(start, f'{COPY_SPEC} 的术语表是空的。它是字串表检查的规则来源，请恢复。')
    exceptions: dict[str, set[str]] = defaultdict(set)
    for number, (key, rule, why) in read_table(text, 'copy-exceptions', EXCEPTIONS_HEADER)[1]:
        if not code_cell(key) or rule not in COPY_RULES or len(why) < 2 or not re.search(r'\w', why):
            raise BadCopyGuide(number, (
                f'例外表第 {number} 行读不懂：英文键用反引号括起来，规则写 {" 或 ".join(COPY_RULES)}，'
                '原因写清 maple 哪天定的。'))
        exceptions[code_cell(key)].add(rule)
    return CopyGuide(terms, dict(exceptions))


# Chinese typography the catalogs already follow everywhere.
HAN = '\u3400-\u4dbf\u4e00-\u9fff'
CHINESE_MARKS = (
    (re.compile(rf'[{HAN}] ?[,.:;?!]|(?<=\w)[,.:;?!] ?[{HAN}]'),
     '中文里的逗号、句号、冒号、分号、问号、叹号用全角（，。：；？！）。'),
    (re.compile(rf'[{HAN}]\(|\)[{HAN}]'),
     '中文里的括号用全角（）。'),
    (re.compile(rf'[{HAN}](?:[A-Za-z0-9]|%(?:\d+\$)?(?:lld|ld|d|f|\.\df))|[A-Za-z0-9%][{HAN}]'),
     '汉字和英文、数字、数字占位（%lld）之间空一格，比如「在这台 Mac 上」「%lld 张照片」；'
     '名字、地名这类 %@ 占位紧挨汉字，不空格（「关于%@」）。'),
)


class Finding:
    def __init__(self, rule: str, path: str, line: int, text: str, message: str):
        self.rule, self.path, self.line, self.text, self.message = rule, path, line, text, message


# ---------------------------------------------------------------- reading Swift

TOP_TOKEN = re.compile(r'//|/\*|(#*)("""|")')
NESTED_TOKEN = re.compile(r'//|/\*|(#*)("""|")|[()]')


def code_only(source: str) -> str:
    """The source with comments and string contents blanked to spaces, so
    line numbers stay and no word inside a comment or string can match.
    String interpolations count as code, strings inside them included."""
    return _code(source, 0, nested=False)[0]


def _code(src: str, i: int, nested: bool) -> tuple[str, int]:
    """Code from i; when nested (inside an interpolation), stop before the
    `)` that closes it."""
    out, n, depth = [], len(src), 0
    token = NESTED_TOKEN if nested else TOP_TOKEN
    while i < n:
        match = token.search(src, i)
        if not match:
            out.append(src[i:])
            return ''.join(out), n
        out.append(src[i:match.start()])
        text, i = match.group(0), match.end()
        if text == '//':
            j = src.find('\n', i)
            j = n if j < 0 else j
            out.append(blank(src[match.start():j]))
            i = j
        elif text == '/*':
            depth_c, j = 1, i
            while j < n and depth_c:
                if src.startswith('/*', j):
                    depth_c, j = depth_c + 1, j + 2
                elif src.startswith('*/', j):
                    depth_c, j = depth_c - 1, j + 2
                else:
                    j += 1
            out.append(blank(src[match.start():j]))
            i = j
        elif text == '(':
            depth += 1
            out.append(text)
        elif text == ')':
            if depth == 0:
                return ''.join(out), match.start()
            depth -= 1
            out.append(text)
        else:
            literal, i = _string(src, i, match.group(1), match.group(2))
            out.append(literal)
    return ''.join(out), n


def _string(src: str, i: int, hashes: str, quote: str) -> tuple[str, int]:
    """A string literal whose opening ends at i: its delimiters, its
    interpolations as code and everything else blanked."""
    out, n = [hashes + quote], len(src)
    closing, escape = quote + hashes, '\\' + hashes
    while i < n:
        if src.startswith(closing, i):
            out.append(closing)
            return ''.join(out), i + len(closing)
        if quote == '"' and src[i] == '\n':
            return ''.join(out), i  # unterminated: stop at the line end
        if src.startswith(escape + '(', i):
            out.append(escape + '(')
            inner, i = _code(src, i + len(escape) + 1, nested=True)
            out.append(inner)
            if i < n:
                out.append(')')
                i += 1
            continue
        if src.startswith(escape, i) and i + len(escape) < n:
            out.append(blank(src[i:i + len(escape) + 1]))
            i += len(escape) + 1
            continue
        out.append(blank(src[i]))
        i += 1
    return ''.join(out), i


def blank(text: str) -> str:
    return re.sub(r'[^\n]', ' ', text)


def logical_lines(code_lines: list[str], reach: int = 8) -> list[str]:
    """Each line joined with the lines after it while its parentheses are
    open (up to `reach` lines), so a call written over several lines is
    read whole."""
    joined = []
    for number, line in enumerate(code_lines):
        depth = line.count('(') - line.count(')')
        parts, k = [line], number + 1
        while depth > 0 and k < len(code_lines) and k <= number + reach:
            parts.append(code_lines[k])
            depth += code_lines[k].count('(') - code_lines[k].count(')')
            k += 1
        joined.append(' '.join(parts))
    return joined


ALLOW = re.compile(r'//\s*design-allow:\s*([\w-]+)\s+(\S.*)$')


def allowances(source: str, code_lines: list[str]) -> dict[int, set[str]]:
    """Lines (1-based) where a rule is allowed: the comment's own line, or,
    for a comment on a line of its own, the next line."""
    allowed = defaultdict(set)
    for number, line in enumerate(source.split('\n'), 1):
        match = ALLOW.search(line)
        if match:
            alone = not code_lines[number - 1].strip() if number <= len(code_lines) else True
            allowed[number + 1 if alone else number].add(match.group(1))
    return allowed


# ---------------------------------------------------------------- #if branches

# What each build that matters can see. A condition the table cannot decide
# counts as maybe, and maybe counts as reached.
LINUX = {
    'os': {'Linux': True},
    'canImport': {'Foundation': True, 'FoundationNetworking': True, 'Glibc': True, 'Dispatch': True,
                  'XCTest': True, 'Testing': True},
    'apple': False,  # every Apple framework and platform
}
IPHONE = {
    'os': {'iOS': True},
    'canImport': {'UIKit': True, 'SwiftUI': True, 'Foundation': True, 'AppKit': False, 'Cocoa': False},
    'apple': None,
}
APPLE_PLATFORMS = {'macOS', 'iOS', 'tvOS', 'watchOS', 'visionOS', 'macCatalyst', 'OSX'}
APPLE_MODULES = {'SwiftUI', 'AppKit', 'UIKit', 'Cocoa', 'SwiftData', 'Photos', 'PhotosUI', 'Vision', 'MapKit',
                 'CloudKit', 'CoreImage', 'ImageIO', 'AVFoundation', 'CoreML', 'CoreGraphics', 'CoreLocation',
                 'Combine', 'OSLog', 'os', 'Darwin', 'UniformTypeIdentifiers', 'CoreText', 'QuartzCore'}

CONDITION_TOKEN = re.compile(r'\s*(?:(&&|\|\||!|\(|\))|(\w+)\s*\(([^()]*)\)|(\w+))')


def condition(text: str, build: dict):
    """True, False or None (cannot tell) for an #if condition in `build`."""
    tokens, pos = [], 0
    while pos < len(text):
        match = CONDITION_TOKEN.match(text, pos)
        if not match:
            if text[pos:].strip():
                return None
            break
        pos = match.end()
        if match.group(1):
            tokens.append(match.group(1))
        elif match.group(2):
            tokens.append(('atom', atom(match.group(2), match.group(3).split(',')[0].strip(), build)))
        else:
            word = match.group(4)
            tokens.append(('atom', {'true': True, 'false': False}.get(word)))
    try:
        value, rest = _or(tokens)
    except (IndexError, ValueError):
        return None
    return value if not rest else None


def atom(kind: str, argument: str, build: dict):
    if kind == 'os':
        if argument in build['os']:
            return build['os'][argument]
        return False if build is LINUX or argument in APPLE_PLATFORMS or argument == 'Linux' else None
    if kind == 'canImport':
        if argument in build['canImport']:
            return build['canImport'][argument]
        return build['apple'] if argument in APPLE_MODULES else None
    if kind in ('swift', 'compiler'):
        return True
    return None  # arch, targetEnvironment, flags


def _not(v):
    return None if v is None else not v


def _and(a, b):
    if a is False or b is False:
        return False
    return None if a is None or b is None else True


def _or_values(a, b):
    if a is True or b is True:
        return True
    return None if a is None or b is None else False


def _or(tokens):
    value, tokens = _and_expr(tokens)
    while tokens and tokens[0] == '||':
        right, tokens = _and_expr(tokens[1:])
        value = _or_values(value, right)
    return value, tokens


def _and_expr(tokens):
    value, tokens = _unary(tokens)
    while tokens and tokens[0] == '&&':
        right, tokens = _unary(tokens[1:])
        value = _and(value, right)
    return value, tokens


def _unary(tokens):
    head = tokens[0]
    if head == '!':
        value, rest = _unary(tokens[1:])
        return _not(value), rest
    if head == '(':
        value, rest = _or(tokens[1:])
        if not rest or rest[0] != ')':
            raise ValueError('unbalanced')
        return value, rest[1:]
    if isinstance(head, tuple):
        return head[1], tokens[1:]
    raise ValueError(head)


def unreached_lines(code_lines: list[str], build: dict) -> set[int]:
    """Lines (1-based) that `build` certainly skips because of #if."""
    skipped, stack = set(), []   # each frame: [this branch's value, any earlier branch taken]
    for number, line in enumerate(code_lines, 1):
        stripped = line.strip()
        if stripped.startswith('#if'):
            value = condition(stripped[3:], build)
            stack.append([value, value])
            continue
        if stripped.startswith('#elseif') and stack:
            earlier = stack[-1][1]
            value = _and(_not(earlier), condition(stripped[7:], build))
            stack[-1] = [value, _or_values(earlier, value)]
            continue
        if stripped.startswith('#else') and stack:
            earlier = stack[-1][1]
            stack[-1] = [_not(earlier), True]
            continue
        if stripped.startswith('#endif'):
            if stack:
                stack.pop()
            continue
        if any(frame[0] is False for frame in stack):
            skipped.add(number)
    return skipped


IMPORT = re.compile(r'^\s*(?:@\w+\s+)*import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?(\w+)')
CORE_FORBIDDEN = APPLE_MODULES


def scan_swift(path: str, source: str, shared: bool, catalog_keys=None) -> list[Finding]:
    code = code_only(source)
    lines = source.split('\n')
    code_lines = code.split('\n')
    whole = logical_lines(code_lines)
    allowed = allowances(source, code_lines)
    findings = []

    def add(rule_id, number, message):
        if rule_id not in allowed.get(number, ()):
            findings.append(Finding(rule_id, path, number, lines[number - 1].strip(), message))

    for rule in LINE_RULES:
        if not rule.applies(path):
            continue
        for number, line in enumerate(code_lines, 1):
            if rule.id == 'whole-table-query':
                if '@Query' not in line:
                    continue
                # The attribute and the declaration it belongs to: the first
                # `var` after it, perhaps a few lines down.
                joined = ' '.join(code_lines[number - 1:number + 5])
                start = joined.index('@Query')
                declared = re.compile(r'\bvar\s+\w+\s*:\s*([^={\n]*)').search(joined, start)
                element = re.match(r'\s*(?:\[\s*(\w+)\s*\]|Array\s*<\s*(\w+)\s*>)', declared.group(1)) \
                    if declared else None
                if not element or (element.group(1) or element.group(2)) not in ('MediaItem', 'FaceObservation'):
                    continue
            else:
                # Read the whole call, but only count a match that starts on
                # this line: the next line is read on its own turn.
                match = rule.pattern.search(whole[number - 1])
                if not match or match.start() >= len(line):
                    continue
            add(rule.id, number, rule.message)
    if path.startswith(CORE):
        linux_skips, iphone_skips = unreached_lines(code_lines, LINUX), unreached_lines(code_lines, IPHONE)
        for number, line in enumerate(code_lines, 1):
            match = IMPORT.match(line)
            if not match:
                continue
            module = match.group(1)
            if module in CORE_FORBIDDEN and number not in linux_skips or \
                    module in ('AppKit', 'Cocoa') and number not in iphone_skips:
                add('core-import', number, CORE_IMPORT_MESSAGE)
    if path.startswith(APP) or path.startswith(PHONE):
        findings += vision_lane(path, code, lines, allowed)
    if path.startswith(APP) and not path.startswith(DESIGN):
        findings += sheet_shell(path, code_lines, lines, allowed)
        findings += flicker(path, code, lines, allowed)
    elif path.startswith(PHONE) and not path.startswith(PHONE_DESIGN):
        findings += sheet_shell(path, code_lines, lines, allowed, SHEET_SHELLS)
        findings += flicker(path, code, lines, allowed)
    if path.startswith(PHONE) and catalog_keys is not None:
        findings += phone_copy(path, source, code, lines, allowed, catalog_keys)
    if shared:
        iphone_skips = unreached_lines(code_lines, IPHONE)
        for number, line in enumerate(code_lines, 1):
            match = IMPORT.match(line)
            if match and match.group(1) in ('AppKit', 'Cocoa') and number not in iphone_skips:
                add('ios-shared', number, (
                    f'这个文件在 iPhone 共用清单里（{SHARED_LIST}），不能直接 import AppKit。'
                    '包进 #if os(macOS)，或把 Mac 专属的部分搬出这个文件。'))
    return findings


VISION_CALL = re.compile(r'\b(?:ChapterCoverLooks\.focus|VNImageRequestHandler)\s*\(')
VISION_LANE_RUN = re.compile(r'\bVisionLane\.run\s*(?:\(\s*)?\{')
# Dedicated Vision workers that are themselves invoked via `VisionLane.run` or
# on dedicated non-cooperative queues.
VISION_LANE_WORKERS = (
    APP + 'Timeline/ChapterCoverLooks.swift',
    APP + 'Timeline/ChapterCoverPicking.swift',
    APP + 'Timeline/ChapterJudging.swift',
    APP + 'People/PeopleEngine.swift',
    APP + 'Stacks/PhotoStackAnalysis.swift',
    APP + 'Import/ScreenImageSweep.swift',
    APP + 'Library/VisualSceneTagger.swift',
)
VISION_LANE_MESSAGE = (
    '直接调用了 Vision 同步推理（ChapterCoverLooks.focus / VNImageRequestHandler）而没有走 VisionLane.run。'
    '在 Swift 并发协同线程池里同步跑 Vision 会占满线程引发死锁，必须包进 `await VisionLane.run { … }`。')


def vision_lane(path, code, lines, allowed) -> list[Finding]:
    """Flag direct `ChapterCoverLooks.focus` or `VNImageRequestHandler` calls
    outside `VisionLane.run { … }` (except dedicated Vision worker files)."""
    if path in VISION_LANE_WORKERS:
        return []
    lane_spans = []
    for run in VISION_LANE_RUN.finditer(code):
        start = run.end() - 1
        lane_spans.append((start, closing_brace(code, start)))
    findings = []
    for match in VISION_CALL.finditer(code):
        pos = match.start()
        if any(start < pos < end for start, end in lane_spans):
            continue
        number = line_at(code, pos)
        if 'vision-lane' not in allowed.get(number, ()):
            findings.append(Finding('vision-lane', path, number, lines[number - 1].strip(), VISION_LANE_MESSAGE))
    return findings


SHEET_STRUCT = re.compile(r'\bstruct\s+(\w+Sheet)\s*(?:<[^>]*>)?\s*:\s*(?:[\w.]+\s*,\s*)*View\b')


def sheet_shell(path, code_lines, lines, allowed, shells=('PaperSheet',)) -> list[Finding]:
    """A view named *Sheet in a file that never uses the shared shell."""
    used = re.compile(r'\b(?:' + '|'.join(shells) + r')\b')
    if any(used.search(line) for line in code_lines):
        return []
    findings = []
    for number, line in enumerate(code_lines, 1):
        match = SHEET_STRUCT.search(line)
        if match and 'sheet-shell' not in allowed.get(number, ()):
            findings.append(Finding('sheet-shell', path, number, lines[number - 1].strip(), (
                f'弹窗 {match.group(1)} 没用统一外壳。用 {" 或 ".join(shells)}（衬线标题、统一边距、底部按钮条），'
                '让所有弹窗的标题、边距和按钮位置一样。')))
    return findings


# Calls whose first argument, written as a literal, is shown to the person
# and looked up in the String Catalog.
# ---------------------------------------------------------------- flicker

# Two ways a page shows a wrong frame before the right one (docs/design/motion.md,
# "防闪三问"). Both read whole closures, so they run on the file, not per line.
IMAGE_STATE = (r'\w*(?:[iI]mage|[tT]humbnail|[pP]review|[cC]over|[pP]icture|[sS]harp|[pP]hase|[sS]napshot|'
               r'[dD]ocument|[pP]oster|[fF]rame)')
CLEAR_IMAGE = re.compile(r'(?:self\.)?(' + IMAGE_STATE + r')\s*=\s*(?:nil|\[\]|\.empty|\.loading|\.idle)\b')
THUMB_LOADER = re.compile(r'\bawait\s+(?:\w+\.)*(?:thumbnails|ThumbnailCache\.shared)\.image\(')
THUMB_FALLBACK = re.compile(r'\bbestCachedImage\b')
VIEW_STRUCT = re.compile(r'\bstruct\s+(\w+)\s*(?:<[^>{]*>)?\s*:\s*[^{]*\bView\b[^{]*\{')
CLOSURE_MODIFIER = re.compile(r'\.(task|onAppear)\b')
DEFERRED = re.compile(r'\bDispatchQueue\.main\.async(?:After)?\b')
STATE_WRITE = re.compile(r'(?<![=!<>+\-*/])([\w.?]+)\s*=(?!=)')

THUMB_FALLBACK_MESSAGE = (
    '缩略图在加载时会先露出底色再淡入（先清空了旧图，或没有任何尺寸的兜底）。按 已加载的图 → 这个尺寸的缓存 → '
    'bestCachedImage（同一张照片任意尺寸的缓存）取图，换尺寸或编辑后不先清空，只有换成另一张照片时才清空，'
    '加载失败保留旧图；Mac 和 iPhone 都可以用 ThumbnailSlot（Library/ThumbnailCache.swift）。新的加载器也走 '
    'ThumbnailCache / PhoneThumbnails。见 docs/design/motion.md 的「防闪三问」。')
DEFERRED_FIX_MESSAGE = (
    '页面出现后才纠正位置或状态（onAppear 里 scrollTo，或 DispatchQueue.main.async 之后再写），'
    '用户会先看到错的一帧再跳。在第一个布局里就给对：scrollPosition(id:)、defaultScrollAnchor 或状态的初始值。'
    '只把焦点放到输入框上不算。见 docs/design/motion.md 的「防闪三问」。')


def closing_brace(code: str, start: int) -> int:
    """The index of the `}` that closes the `{` at start (or the end)."""
    depth = 0
    for i in range(start, len(code)):
        if code[i] == '{':
            depth += 1
        elif code[i] == '}':
            depth -= 1
            if depth == 0:
                return i
    return len(code) - 1


def modifier_closures(code: str, names: re.Pattern):
    """(name, arguments, body start, body end) for `.task(id: x) { … }`,
    `.onAppear { … }`, `.onAppear(perform: { … })` and the like."""
    for match in names.finditer(code):
        j, arguments = match.end(), ''
        if code.startswith('(', j):
            depth, k = 0, j
            while k < len(code):
                depth += {'(': 1, ')': -1}.get(code[k], 0)
                if depth == 0:
                    break
                k += 1
            arguments, j = code[j + 1:k], k + 1
            inner = re.match(r'\s*perform\s*:\s*\{', arguments)
            if inner:
                b = match.end() + 1 + inner.end() - 1
                yield match.group(1), '', b, closing_brace(code, b)
                continue
        lead = re.match(r'\s*\{', code[j:j + 200])
        if lead:
            b = j + lead.end() - 1
            yield match.group(1), arguments, b, closing_brace(code, b)


def line_at(code: str, index: int) -> int:
    return code.count('\n', 0, index) + 1


def flicker(path, code, lines, allowed) -> list[Finding]:
    """`thumb-fallback` and `deferred-fix` (see their messages)."""
    found = {}

    def add(rule, index, message):
        number = line_at(code, index)
        if rule not in allowed.get(number, ()) and (rule, number) not in found:
            found[(rule, number)] = Finding(rule, path, number, lines[number - 1].strip(), message)

    for name, arguments, b, e in modifier_closures(code, CLOSURE_MODIFIER):
        body = code[b + 1:e]
        if name == 'task':
            # An image cleared at the top of the closure, before the first
            # await: every re-run (a new size, an edit) blanks the cell.
            first = re.search(r'\bawait\b', body)
            before = body if first is None else body[:first.start()]
            depth = 0
            for i, char in enumerate(before):
                depth += {'{': 1, '}': -1}.get(char, 0)
                if depth or (i and re.match(r'[\w.]', before[i - 1])):
                    continue
                if CLEAR_IMAGE.match(before, i) and (first is not None):
                    add('thumb-fallback', b + 1 + i, THUMB_FALLBACK_MESSAGE)
        for deferred in DEFERRED.finditer(body):
            brace = body.find('{', deferred.end())
            if brace < 0:
                continue
            later = body[brace:closing_brace(body, brace) + 1]
            writes = [w for w in STATE_WRITE.findall(later) if not re.search(r'(?i)focus|field', w)]
            if 'scrollTo(' in later or writes:
                add('deferred-fix', b + 1 + deferred.start(), DEFERRED_FIX_MESSAGE)
        if name == 'onAppear':
            scroll = re.search(r'\bscrollTo\(', body)
            if scroll and not DEFERRED.search(body[:scroll.start()]):
                add('deferred-fix', b + 1 + scroll.start(), DEFERRED_FIX_MESSAGE)
    # A cell that reloads per key (`.task(id:)`) from the shared thumbnail
    # loader with no stand-in of any size while it loads.
    for match in VIEW_STRUCT.finditer(code):
        b = match.end() - 1
        body = code[b + 1:closing_brace(code, b)]
        if THUMB_LOADER.search(body) and re.search(r'\.task\(\s*id\s*:', body) and not THUMB_FALLBACK.search(body):
            add('thumb-fallback', match.start(1), THUMB_FALLBACK_MESSAGE)
    return sorted(found.values(), key=lambda f: (f.line, f.rule))


# Hints for a person reviewing a new page by hand (`--advisory`), never a
# failure: most of what they find is deliberate (docs/design/motion.md, "防闪三问").
VOLATILE_KEY = re.compile(r'(?i)revision|version|edition|generation|\bsize\b|width|height|scale|count|buildkey')
LOADING_CONDITION = re.compile(r'(?i)loading|isempty|==\s*nil|!\s*\w*(?:built|ready|loaded)|'
                               r'\b(?:built|ready|loaded)\b|phase|isBuilding|waiting')
PLACEHOLDER_VIEW = re.compile(r'\b(?:WaitingIndicator|PaperEmptyState|Paper\.canvas|ProgressView|Paper\.well|'
                              r'PhoneTileLoadingView)\b')
ADVISORY_NOTES = {
    'task-key': '.task(id:) 的 key 里有 revision、尺寸或计数：它一变闭包就重跑。重跑时屏幕上的旧内容还在吗？视频、滚动、输入会不会被重置？',
    'loading-branch': '加载或空的分支换掉了内容：数据已在内存时，第一帧会不会先走这个分支再换成内容？',
}


class Hint:
    """A place worth a look (`--advisory`); not a rule, never a failure."""
    def __init__(self, kind: str, path: str, line: int, text: str):
        self.kind, self.path, self.line, self.text = kind, path, line, text


def advisory(path, code, lines) -> list[Hint]:
    """Places worth a look when a page flickers; see ADVISORY_NOTES."""
    found = []
    for name, arguments, b, e in modifier_closures(code, re.compile(r'\.(task)\b')):
        if re.match(r'\s*id\s*:', arguments) and VOLATILE_KEY.search(arguments):
            number = line_at(code, b)
            found.append(Hint('task-key', path, number, lines[number - 1].strip()))
    for match in re.finditer(r'(?m)^\s*(?:\}\s*else\s+)?if\s+([^{\n]+)\{', code):
        if not LOADING_CONDITION.search(match.group(1)):
            continue
        b = match.end() - 1
        e = closing_brace(code, b)
        if PLACEHOLDER_VIEW.search(code[b + 1:e]) and e - b < 1200 and re.match(r'\s*else\b', code[e + 1:e + 40]):
            number = line_at(code, b)
            found.append(Hint('loading-branch', path, number, lines[number - 1].strip()))
    return found


def run_advisory(root: Path) -> int:
    found = []
    for path in tracked(root):
        if path.endswith('.swift') and path.startswith((APP, PHONE)) and not path.startswith((DESIGN, PHONE_DESIGN)):
            source = (root / path).read_text(encoding='utf-8')
            found += advisory(path, code_only(source), source.split('\n'))
    for kind, note in ADVISORY_NOTES.items():
        cases = [f for f in found if f.kind == kind]
        print(f'[{kind}] {len(cases)} 处。{note}')
        for f in cases:
            print(f'  {f.path}:{f.line}: {f.text}')
    print('只是提示，不算错，guard 不跑这一项；多数是有意的写法。')
    return 0


SHOWN_TEXT = re.compile(
    r'(?:\b(?:Text|Button|Label|Toggle|Section|NavigationLink|Link|Menu|TextField|SecureField|Picker|'
    r'LabeledContent|Tab|LocalizedStringKey|LocalizedStringResource|'
    # The iPhone's own components (MomentsPhone/Design/) take a title the
    # same way, translated from the catalog.
    r'PhoneGlassButton|PhoneGlassChip|PhoneActionButton|PhoneNotice|PhoneSheet)\s*\(|'
    r'\bString\s*\(\s*localized\s*:|'
    r'\.(?:navigationTitle|help|accessibilityLabel|accessibilityHint|accessibilityValue|alert|'
    r'confirmationDialog|badge)\s*\()\s*"')
FORMAT_SPEC = r'%(?:\d+\$)?(?:@|lld|ld|d|llu|lu|u|f|lf|\.\d+f|\.\d+lf)'
HOLE = '\0'  # where an interpolation stood


TABLE_ARG = re.compile(
    r'\b(?:tableName|table)\s*:\s*(?:"([^"]+)"|L10nTable\.([A-Za-z_]\w*)(?:\.rawValue)?)'
)


def literal_span(source: str, start: int) -> tuple[str, int] | None:
    # The one-line plain string literal whose opening quote is at `start`,
    # returning (text with escapes resolved and each interpolation as HOLE,
    # index of closing quote); None for anything else.
    out, i, n = [], start + 1, len(source)
    while i < n:
        char = source[i]
        if char == '\n':
            return None
        if char == '"':
            return ''.join(out), i
        if char == '\\' and i + 1 < n:
            nxt = source[i + 1]
            if nxt == '(':
                depth, j = 1, i + 2
                while j < n and depth:
                    depth += {'(': 1, ')': -1}.get(source[j], 0)
                    j += 1
                out.append(HOLE)
                i = j
                continue
            out.append({'n': '\n', 't': '\t'}.get(nxt, nxt))
            i += 2
            continue
        out.append(char)
        i += 1
    return None


def literal_at(source: str, start: int) -> str | None:
    span = literal_span(source, start)
    return None if span is None else span[0]


def call_table(source: str, code: str, call_start: int, quote: int, close_quote: int) -> str:
    """Return the String Catalog table name for the call at `call_start`, or
    DEFAULT_STRINGS_TABLE when no explicit `table:` / `tableName:` is given."""
    open_paren = source.rfind('(', call_start, quote)
    if open_paren < 0:
        return DEFAULT_STRINGS_TABLE
    depth = 1
    tail_chars = []
    for i in range(close_quote + 1, len(code)):
        ch = code[i]
        if ch == '(':
            depth += 1
            tail_chars.append(' ')
        elif ch == ')':
            depth -= 1
            if depth == 0:
                break
            tail_chars.append(' ')
        elif depth == 1:
            tail_chars.append(source[i])
        else:
            tail_chars.append(' ')
    match = TABLE_ARG.search(''.join(tail_chars))
    if not match:
        return DEFAULT_STRINGS_TABLE
    if match.group(1):
        return match.group(1)
    member = match.group(2)
    return member[0].upper() + member[1:]


def in_catalog(text: str, keys: frozenset[str]) -> bool:
    """Whether the catalogs have `text` as a key; an interpolation matches
    the format specifier Xcode writes for it (%@, %lld…)."""
    if HOLE not in text:
        return text in keys
    pattern = re.compile(FORMAT_SPEC.join(re.escape(part) for part in text.split(HOLE)))
    return any(pattern.fullmatch(key) for key in keys)


def phone_copy(path, source, code, lines, allowed, keys) -> list[Finding]:
    """Text an iPhone file shows, written as a literal, that the String
    Catalogs do not have: everyone would see it in English."""
    tables = keys if isinstance(keys, dict) else {DEFAULT_STRINGS_TABLE: frozenset(keys)}
    findings = []
    for match in SHOWN_TEXT.finditer(source):
        # Only calls in code: code_only blanks a call written in a comment
        # or a string, and keeps every offset.
        if not code[match.start()].strip():
            continue
        quote = match.end() - 1
        span = literal_span(source, quote)
        if span is None:
            continue
        text, close_quote = span
        table = call_table(source, code, match.start(), quote, close_quote)
        table_keys = tables.get(table, frozenset())
        if not re.search(r'[^\W\d_]', text.replace(HOLE, '')) or in_catalog(text, table_keys):
            continue
        number = source.count('\n', 0, quote) + 1
        if 'phone-copy' in allowed.get(number, ()):
            continue
        shown = text.replace(HOLE, '\\(…)')
        if table == DEFAULT_STRINGS_TABLE:
            hint = (
                f'「{shown}」不在字串表里（Localizable.xcstrings），iPhone 上所有人都会看到英文。'
                '新增字串用 scripts/add_translations.py --table <功能表> 加进对应功能字串表并在代码里传 '
                'table:/tableName:，或复用 Localizable.xcstrings 里已有的键（英文是键，中文和德文一起加；'
                '叫法照 docs/design/copy.md）。不给人看的字（测试标识）用 Text(verbatim:)。'
            )
        else:
            hint = (
                f'「{shown}」不在字串表里（{table}.xcstrings），iPhone 上所有人都会看到英文。'
                f'用 scripts/add_translations.py --table {table} 把它加进 '
                f'macos/Sources/Moments/Resources/{table}.xcstrings（英文是键，中文和德文一起加；'
                '叫法照 docs/design/copy.md）。不给人看的字（测试标识）用 Text(verbatim:)。'
            )
        findings.append(Finding('phone-copy', path, number, lines[number - 1].strip(), hint))
    return findings


# ---------------------------------------------------------------- catalogs

def scan_catalog(path: str, text: str, guide: CopyGuide | None = None) -> list[Finding]:
    glossary = guide.terms if guide else []
    exceptions = guide.exceptions if guide else {}
    findings = []
    data = json.loads(text)
    lines = text.splitlines()

    def line_of(needle: str) -> int:
        quoted = json.dumps(needle, ensure_ascii=False)
        for number, line in enumerate(lines, 1):
            if quoted in line:
                return number
        return 1

    for key, entry in data.get('strings', {}).items():
        if entry.get('shouldTranslate') is False:
            continue
        if not re.search(r'[^\W\d_]', re.sub(r'%(\d+\$)?(lld|ld|d|@|f|\.\df)', '', key)):
            continue
        localizations = entry.get('localizations', {})
        missing = [lang for lang in CATALOG_LANGUAGES if not translated(localizations.get(lang))]
        if missing and entry.get('extractionState') != 'stale':
            names = '、'.join({'de': '德文', 'zh-Hans': '中文'}[m] for m in missing)
            findings.append(Finding('catalog-languages', path, line_of(key), key, (
                f'字串「{key}」少了{names}。用 scripts/add_translations.py 补上：英文是键，中文和德文都要有。')))
        texts = {
            'en': [key] + [v for v in values(localizations.get('en')) if v != key],
            'de': values(localizations.get('de')),
            'zh-Hans': values(localizations.get('zh-Hans')),
        }
        allowed = exceptions.get(key, set())
        for term in glossary if 'glossary' not in allowed else ():
            for value in texts[term.language]:
                if term.wrong in value:
                    findings.append(Finding('glossary', path, line_of(value), value, (
                        f'{LANGUAGE_NAMES[term.language]}「{value}」里写了「{term.wrong}」，应为「{term.right}」。'
                        f'{term.why}（术语表见 {COPY_SPEC}）')))
        for value in texts['zh-Hans'] if 'copy-punctuation' not in allowed else ():
            # A name or place (%@) may sit right against anything; three
            # dots are the glossary's to report.
            plain = re.sub(r'%(\d+\$)?@', '§', value).replace('...', '…').replace('%%', '%')
            for pattern, why in CHINESE_MARKS:
                if pattern.search(plain):
                    findings.append(Finding('copy-punctuation', path, line_of(value), value, (
                        f'中文「{value}」：{why}（文案规范见 {COPY_SPEC}）')))
    return findings


def values(localization) -> list[str]:
    if not localization:
        return []
    found = []
    unit = localization.get('stringUnit')
    if unit and unit.get('value'):
        found.append(unit['value'])
    for variation in localization.get('variations', {}).values():
        for case in variation.values():
            found += values(case)
    return found


def translated(localization) -> bool:
    return bool(values(localization))


# ---------------------------------------------------------------- the repository

def tracked(root: Path) -> list[str]:
    out = subprocess.run(['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard'],
                         cwd=root, capture_output=True, check=True).stdout
    return sorted(n for n in out.decode().split('\0') if n and (root / n).exists())


def shared_files(root: Path) -> set[str]:
    path = root / SHARED_LIST
    if not path.exists():
        return set()
    return {APP + line.strip() for line in path.read_text().splitlines()
            if line.strip() and not line.lstrip().startswith('#')}


def load_copy_guide(root: Path, findings: list[Finding]) -> CopyGuide | None:
    spec = root / COPY_SPEC
    if not spec.exists():
        findings.append(Finding('glossary', COPY_SPEC, 1, COPY_SPEC, (
            f'文案规范 {COPY_SPEC} 不见了。它的术语表是字串表检查的规则来源，请恢复。')))
        return None
    try:
        return read_copy_guide(spec.read_text(encoding='utf-8'))
    except BadCopyGuide as error:
        findings.append(Finding('glossary', COPY_SPEC, error.line, COPY_SPEC, str(error)))
        return None


def glossary_removals(root: Path, base: str) -> list[str]:
    """Terms the branch took out of the glossary without saying why."""
    fork = subprocess.run(['git', 'merge-base', base, 'HEAD'], cwd=root, capture_output=True, text=True,
                          check=True).stdout.strip()
    shown = subprocess.run(['git', 'show', f'{fork}:{COPY_SPEC}'], cwd=root, capture_output=True, text=True)
    spec = root / COPY_SPEC
    if shown.returncode != 0 or not spec.exists():
        return []
    try:
        before = {(t.language, t.wrong) for t in read_copy_guide(shown.stdout).terms}
        now = {(t.language, t.wrong) for t in read_copy_guide(spec.read_text(encoding='utf-8')).terms}
    except BadCopyGuide:
        return []  # reported by the scan
    gone = sorted(before - now)
    if not gone:
        return []
    if GLOSSARY_REMOVED.search(pr_commits.own_messages(root, base)):
        return []
    names = '、'.join(f'{LANGUAGE_NAMES[language]}「{wrong}」' for language, wrong in gone)
    return [show(COPY_SPEC, 1, (
        f'[glossary] 术语表少了 {names} 这几行。术语表只许变长：只有 maple 改了主意才删，那时在提交说明里加一行 '
        '`Glossary-removed: <maple 哪天怎么说的>`；不是有意删的，把这几行加回来。'))]


def catalog_keys(root: Path, files: list[str]) -> dict[str, frozenset[str]]:
    tables: dict[str, set[str]] = {}
    for path in files:
        if path.startswith(STRINGS_DIR) and path.endswith('.xcstrings'):
            table = Path(path).stem
            if table in EXCLUDED_STRINGS_TABLES:
                continue
            try:
                entries = json.loads((root / path).read_text(encoding='utf-8')).get('strings', {})
            except json.JSONDecodeError:
                continue  # reported as catalog-json
            tables.setdefault(table, set()).update(entries)
    return {name: frozenset(keys) for name, keys in tables.items()}


def scan(root: Path) -> list[Finding]:
    files = tracked(root)
    shared = shared_files(root)
    findings = []
    guide, loaded = None, False
    keys = catalog_keys(root, files) if any(p.startswith(PHONE) for p in files) else {}
    for path in files:
        if path.endswith('.swift') and path.startswith((APP, CORE, PHONE)):
            source = (root / path).read_text(encoding='utf-8')
            findings += scan_swift(path, source, path in shared, keys)
        elif path.endswith('.xcstrings') and path.startswith('macos/'):
            if not loaded:
                guide, loaded = load_copy_guide(root, findings), True
            try:
                findings += scan_catalog(path, (root / path).read_text(encoding='utf-8'), guide)
            except json.JSONDecodeError as error:
                findings.append(Finding('catalog-json', path, error.lineno, error.msg, (
                    f'这个字串表读不出来（第 {error.lineno} 行：{error.msg}），多半是手改坏了 JSON。'
                    '用 Xcode 打开修好，或撤回手改的部分；加字串用 scripts/add_translations.py。')))
    present = set(files)
    for path in sorted(shared - present):
        findings.append(Finding('ios-shared', SHARED_LIST, 1, path, (
            f'iPhone 共用清单里的 {path[len(APP):]} 不存在了。文件改名或搬走时，把清单一起改。')))
    return findings


def counts(findings) -> dict[str, dict[str, int]]:
    table = defaultdict(lambda: defaultdict(int))
    for f in findings:
        table[f.rule][f.path] += 1
    return {rule: dict(sorted(files.items())) for rule, files in sorted(table.items())}


def load_baseline(root: Path) -> dict[str, dict[str, int]]:
    path = root / BASELINE
    if not path.exists():
        return {}
    return read_list(path.read_text(), str(BASELINE))


class BadList(Exception):
    pass


def read_list(text: str, where: str) -> dict[str, dict[str, int]]:
    try:
        return json.loads(text)['rules']
    except (json.JSONDecodeError, KeyError, TypeError) as error:
        raise BadList(f'{where} 读不出来（{error}），多半是合并冲突没解好。取 main 上的版本，再跑 '
                      '`python3 scripts/check_design.py --update`。') from error


def known_rules() -> list[str]:
    return sorted({r.id for r in LINE_RULES} | OTHER_RULES)


def ui_rules() -> list[str]:
    """The rules about how the app looks; docs/design/ui.md lists each one."""
    return sorted({r.id for r in LINE_RULES if r.scope in ('app-ui', 'mac-ui', 'ui-colour', 'phone-ui')} |
                  {'sheet-shell', 'thumb-fallback', 'deferred-fix'})


def write_baseline(root: Path, table) -> None:
    # Every rule is written, an empty one too, so a rule missing from a list
    # can only be one the check did not have yet (see `allowance`).
    table = {rule: table.get(rule, {}) for rule in sorted(set(known_rules()) | set(table))}
    data = {
        'about': ('Cases that broke a design rule before scripts/check_design.py existed, per rule and '
                  'file. Numbers may only go down: run `python3 scripts/check_design.py --update` after '
                  'fixing some. Never raise one by hand.'),
        'rules': table,
    }
    (root / BASELINE).write_text(json.dumps(data, ensure_ascii=False, indent=1, sort_keys=False) + '\n')


def added_lines(root: Path, base: str) -> dict[str, set[int]]:
    out = subprocess.run(['git', 'diff', '-U0', '--no-color', f'{base}...HEAD'],
                         cwd=root, capture_output=True, text=True, check=True).stdout
    added, current = defaultdict(set), None
    for line in out.splitlines():
        if line.startswith('+++ '):
            current = line[6:] if line.startswith('+++ b/') else None
        elif line.startswith('@@') and current:
            match = re.search(r'\+(\d+)(?:,(\d+))?', line)
            start, length = int(match.group(1)), int(match.group(2) or 1)
            added[current].update(range(start, start + length))
    return added


def branch_changes(root: Path, base: str) -> tuple[set[str], dict[str, str]]:
    """(every path the branch touched, old names included; new name → old
    name for files it renamed)."""
    out = subprocess.run(['git', 'diff', '--name-status', '-M', '--no-color', f'{base}...HEAD'],
                         cwd=root, capture_output=True, text=True, check=True).stdout
    changed, renamed = set(), {}
    for line in out.splitlines():
        fields = line.split('\t')
        if len(fields) < 2:
            continue
        changed.update(fields[1:])
        if fields[0].startswith('R') and len(fields) == 3:
            renamed[fields[2]] = fields[1]
    return changed, renamed


def base_baseline(root: Path, base: str):
    """The list where the branch left its base (the merge base, like every
    other comparison here, so a branch behind its base is not blamed for
    what the base fixed since), or None before the list existed."""
    fork = subprocess.run(['git', 'merge-base', base, 'HEAD'], cwd=root, capture_output=True, text=True,
                          check=True).stdout.strip()
    shown = subprocess.run(['git', 'show', f'{fork}:{BASELINE}'], cwd=root, capture_output=True, text=True)
    if shown.returncode != 0:
        return None
    return read_list(shown.stdout, f'{base} 上的 {BASELINE}')


def allowance(listed, before, renamed):
    """What each file may hold: the list as the branch has it, but never more
    than its base listed for that file (or the file it was renamed from), so
    raising a number by hand gains nothing. Returns (allowance, raised)."""
    if before is None:
        return listed, []
    allowed, raised = {}, []
    for rule in sorted(set(listed) | set(before)):
        if rule not in before:
            # A rule the base's list never had: this branch adds it to the
            # check and lists what was there before it.
            allowed[rule] = dict(listed[rule])
            continue
        mine, theirs = listed.get(rule, {}), before.get(rule, {})
        allowed[rule] = {}
        for path in sorted(set(mine) | set(theirs) | set(renamed)):
            old = renamed.get(path)
            value = mine.get(path, 0) + (mine.get(old, 0) if old else 0)
            cap = theirs.get(path, 0) + (theirs.get(old, 0) if old else 0)
            if mine.get(path, 0) > cap:
                raised.append((rule, path, cap, mine[path]))
            allowed[rule][path] = min(value, cap)
    return allowed, raised


def show(path: str, line: int, message: str) -> str:
    if os.environ.get('GITHUB_ACTIONS'):
        return f'::error file={path},line={line}::{message}'.replace('\n', '%0A')
    return f'{path}:{line}: {message}'


def compare(findings, baseline, new_lines=None, changed=None):
    """(problems, places the branch must lower on the list, places anyone may).

    A file with fewer cases than listed has to be lowered by the branch that
    changed it. Elsewhere, such as on `main` after two branches each fixed a
    case in one file, it is only a note: the next change there lowers it."""
    current = counts(findings)
    by_place = defaultdict(list)
    for f in findings:
        by_place[(f.rule, f.path)].append(f)
    problems, lower, may_lower = [], [], []
    for rule in sorted(set(current) | set(baseline)):
        now, before = current.get(rule, {}), baseline.get(rule, {})
        for path in sorted(set(now) | set(before)):
            # iPhone code is clean from its first line: the list never covers it.
            have, listed = now.get(path, 0), 0 if path.startswith(PHONE) else before.get(path, 0)
            if have > listed:
                cases = by_place[(rule, path)]
                # Lines this branch added, when known; otherwise every case
                # in the file, since any of them may be the new one.
                fresh = [c for c in cases if new_lines and c.line in new_lines.get(path, set())]
                head = (f'[{rule}] 这个文件名单上有 {listed} 处，现在 {have} 处。' if listed
                        else f'[{rule}] ')
                for case in fresh or cases:
                    problems.append(show(path, case.line, head + case.message + f'\n    {case.text}'))
            elif have < listed:
                line = f'{rule} · {path}: 名单 {listed} 处，现在 {have} 处'
                if changed is not None and path in changed:
                    lower.append(line)
                else:
                    may_lower.append(line)
    return problems, lower, may_lower


def update(root: Path, findings, new_rules=()) -> int:
    baseline = load_baseline(root)
    current = counts(findings)
    raised, seeded = [], []
    for rule in new_rules:
        if rule not in known_rules():
            print(f'没有叫 {rule} 的规则。有这些：{"、".join(known_rules())}')
            return 2
        if rule in baseline:
            print(f'{rule} 已经在名单上了，--add-rule 只给检查新加的规则用。')
            return 2
    for rule, files in current.items():
        total = sum(files.values())
        if rule in new_rules:
            # New to the check: its list starts with what is there now.
            seeded.append(f'{rule}: 新规则，记下现有的 {total} 处')
            continue
        before = sum(baseline.get(rule, {}).values())
        if total > before:
            raised.append(f'{rule}: 名单共 {before} 处，现在 {total} 处')
    phone = sorted({f'{f.rule} · {f.path}' for f in findings if f.path.startswith(PHONE)})
    if phone:
        print('iPhone 的代码（macos/Sources/MomentsPhone/）不能进旧问题名单，要一开始就干净。先改掉这些：')
        for line in phone:
            print('  ' + line)
        return 1
    if raised:
        print('名单只能变短，这次不能更新：')
        for line in raised:
            print('  ' + line)
        print('先把新加的改掉，或在确实要例外的那一行写 `// design-allow: <规则> <原因>`。')
        return 1
    write_baseline(root, current)
    for line in seeded:
        print(line)
    print(f'名单已按现状更新：{sum(sum(f.values()) for f in current.values())} 处（{BASELINE}）。')
    return 0


def main(argv=None, root: Path = ROOT) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--base', help='the branch a pull request merges into, e.g. origin/main')
    parser.add_argument('--update', action='store_true', help='lower the list to what is left')
    parser.add_argument('--list', metavar='RULE', help='print every case of one rule')
    parser.add_argument('--advisory', action='store_true',
                        help='print places worth a look for flicker (never fails; not run by the guard)')
    parser.add_argument('--add-rule', metavar='RULE', action='append', default=[],
                        help='list the cases of a rule just added to the check (implies --update)')
    args = parser.parse_args(argv)
    try:
        return run(args, root)
    except BadList as error:
        print(error)
        return 2


def run(args, root: Path) -> int:
    if args.advisory:
        return run_advisory(root)
    findings = scan(root)
    if args.list:
        known = known_rules()
        if args.list not in known:
            print(f'没有叫 {args.list} 的规则。有这些：{"、".join(known)}')
            return 2
        for f in findings:
            if f.rule == args.list:
                print(f'{f.path}:{f.line}: {f.text}')
        return 0
    if args.update or args.add_rule:
        return update(root, findings, tuple(args.add_rule))
    if args.base:
        try:
            new_lines = added_lines(root, args.base)
            changed, renamed = branch_changes(root, args.base)
        except subprocess.CalledProcessError:
            print(f'读不到 {args.base} 的历史（先 `git fetch origin main`）。')
            return 2
        listed = load_baseline(root)
        allowed, raised = allowance(listed, base_baseline(root, args.base), renamed)
        problems, _, _ = compare(findings, allowed, new_lines, changed)
        _, lower, may_lower = compare(findings, listed, new_lines, changed)
        problems += [show(BASELINE, 1, (
            f'[{rule}] 名单只能变短：{path} 在 {args.base} 上是 {cap} 处，这里改成了 {value} 处。把名单改回去'
            '（或跑 --update）；新加的违规要改掉，确实要例外就在那一行写 `// design-allow: <规则> <原因>`。'))
            for rule, path, cap, value in raised]
        problems += glossary_removals(root, args.base)
    else:
        problems, lower, may_lower = compare(findings, load_baseline(root))
    for problem in problems:
        print(problem)
    if lower:
        print('这次改动让这些地方比名单上少了，好事。请跑 `python3 scripts/check_design.py --update` '
              '把名单收紧，和这次改动一起提交，免得以后有人又加回去：')
        for line in lower:
            print('  ' + line)
    if may_lower:
        print('提示：这些地方已经比名单上少了（不算错），下次改到这些文件时跑 --update 收紧：')
        for line in may_lower:
            print('  ' + line)
    if problems or lower:
        print(f'规范检查：{len(problems)} 处要改，{len(lower)} 处名单要收紧。改名的文件跑 --update 就行；'
              '从别的文件搬来的旧代码也算新加的，顺手改掉，或在那一行写 `// design-allow: <规则> <原因>`。'
              f'规范见 {UI_SPEC} 和 docs/architecture.md；规则写在 scripts/check_design.py 开头。')
        return 1
    print(f'规范检查通过：名单上还有 {len(findings)} 处旧问题，没有新增。')
    return 0


if __name__ == '__main__':
    sys.exit(main())
