# 篇章的日期、天数、张数（整体审查第 19 条）

maple 2026-12-05 整体审查第 19 条「按推荐」：同一个篇章在时刻页、篇章卡、篇章页上，日期用同一种写法，天数按日历数，照片和视频分开数（报告推荐的「日期范围」和「篇章摘要」）。
样稿是审查报告第 19 条的改后图，图上的例子是演示数据的 journeyA、journeyB。
视频的量词用 App 里已有的「段」（「2 段视频」），图上写的是「个」。
12-06 起篇章页顶部是封面（[chapter-open.md](chapter-open.md)，#352），改后图上篇章页顶部那几样字写在封面上，写法和算法不变；往下滚以后标题条里的日期和天数也一样算。

<!-- approved: macos/Sources/Moments/Timeline/TripsScreen.swift macos/Sources/Moments/Timeline/ChapterFlight.swift macos/Sources/Moments/Library/LibraryView.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| chapter-counts.moments-heading | 时刻页 · 一个篇章那一段的标题 | 篇章名后面是日期，和篇章卡同一种写法「2000 年 2 月 1 日至 7 日」（不再是「2000年2月1日 – 2000年2月7日」）；右边张数，有视频时照片和视频分开数 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/19-dates-counts.png | 01-01 | `MomentsUITests/MomentsUITests/testChapterDatesAndCountsReadAsTheAfterImageInChinese` |
| chapter-counts.card | 篇章页 · 篇章卡 | 第一行「2000 年 2 月 1 日至 7 日 · 7 天」：日期同一种写法，天数按日历；下面张数，照片和视频分开数（「13 张照片 · 2 段视频」） | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/19-dates-counts.png | 04-01 | `MomentsUITests/MomentsUITests/testChapterDatesAndCountsReadAsTheAfterImageInChinese` |
| chapter-counts.page-top | 打开一个篇章 · 顶部 | 日期同一种写法「2000 年 1 月 1 日至 7 日」，后面是「7 天 · 1 个地点 · 13 张照片 · 2 段视频」，天数和篇章卡一样，照片和视频分开数（有封面时都在封面上篇章名下面一行；没有封面时日期是大字，这行字在它下面） | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/19-dates-counts.png | 04-05 | `MomentsUITests/MomentsUITests/testChapterDatesAndCountsReadAsTheAfterImageInChinese` |
| chapter-counts.day-number | 打开一个篇章 · 每一天的「第 N 天」 | 按日历数：中间有一天没照片也照样算一天，2 月 3 日是「第 3 天」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/19-dates-counts.png | 04-06 | `MomentsUITests/MomentsUITests/testChapterCardAndPageCountTheSameDaysAndPhotos` |
