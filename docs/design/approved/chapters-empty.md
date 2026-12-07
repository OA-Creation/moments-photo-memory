# 篇章空页面（整体审查第 18 条）

maple 2026-12-05 整体审查第 18 条「按推荐」：篇章页没有照片时不再说「点 +」（这一页没有「+」），直接给两个导入按钮；有照片、但都是日常还没有篇章时，不再只放一张空纸，说清楚并给「新建篇章」。样稿是审查报告第 18 条的改后图（没有照片的那一状态）；只有日常照片的那一状态没有图，照报告推荐的话写。按钮的字用 App 里已有的写法（`docs/design/copy.md`：「照片」App），图上简写成「从「照片」导入…」。

<!-- approved: macos/Sources/Moments/Timeline/TripsScreen.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| chapters-empty.no-photos | 篇章页 · 还没有照片 | 纸色底，中间「还没有篇章」，下面一行「导入照片后，篇章会自动出现在这里。」，再下面两个按钮「导入文件夹…」（实心）和「从「照片」App 导入…」；不提「+」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/18-empty-chapters.png | 12-02 | `MomentsUITests/MomentsUITests/testEmptyChaptersOfferImportsAndDailyLifeOffersANewChapter` |
| chapters-empty.daily-life | 篇章页 · 有照片、都是日常 | 不是一张空纸：说「这些照片都是日常，还没有成篇章的日子」，给「新建篇章」按钮 | 2026-12-05 | https://claude.ai/artifact/HYPvwQAnGHQL2f4So4cbo9 （报告第 18 条的推荐，没有图） | 12-04 | `MomentsUITests/MomentsUITests/testEmptyChaptersOfferImportsAndDailyLifeOffersANewChapter` |
