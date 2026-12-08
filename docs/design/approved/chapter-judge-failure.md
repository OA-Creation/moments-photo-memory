# AI 没判成篇章类型：篇章页一条横条，先按规则写着

maple 2026-12-05 对整体审查第 7 条选「按推荐」（第一批交接单「线程 B」）。
样稿是审查报告的改后图 /mnt/project-files/review-2026-12-05/images/07-chapter-judge-failure.png 右边「改后」：篇章页最上面一条横条，下面的篇章卡上照常写着规则判的类型。
图下的说明：横条用篇章页已有的「有 1 段我拿不准，想问问你」那种样式；修好设置后，这些篇章重新问一次 AI；会改变篇章类型，所以放在开关后面（`ChapterJudgeMisses`，开发时默认关），用 E5 留出考试验证准确度不降，再另开 PR 打开。

<!-- approved: macos/Sources/Moments/Timeline/ChapterJudgeViews.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| chapter-judge-failure.banner | 篇章 · 判断类型时服务回 401（密钥不对） | 篇章页最上面一条横条，样式同「有 1 段我拿不准，想问问你」：三角，「AI 没判成 1 个篇章的类型（密钥不对），先按规则写着。修好以后会重新判断。」，右边「去设置」按钮；下面的篇章卡上照常写着规则判的类型 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/07-chapter-judge-failure.png | — 巡检没有假服务，造不出出错；开关也还关着 | `MomentsUITests/MomentsChapterJudgeMissUITests/testChaptersTheAICouldNotJudgeSaySoAndAreJudgedAgainOnceItWorks` |
