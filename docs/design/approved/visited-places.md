# 去过的城市和国家：查不到名字的地方（整体审查第 14 条）

maple 2026-12-05 对第二批推荐第 14 条回「同意这个做法」：永远不写「海上」；先按真实照片的位置查，被限流就等一会儿再查；查不到用 App 自带的离线数据说国家和附近城市；前后照片隔得又远又快就写「在路上」；最后只标位置；不换别的地图服务。
那份推荐没有图，下面照推荐原文的写法（摘录见「样稿」那一列）。
审查报告第 14 条原来那张改后图（「2 个地方查不到地名（可能在海上或偏远地方）」）被这次决定取代，不算定稿。
查地名的节奏（全 App 一分钟约 40 次、被限流就等）不在界面上，由单元测试守着。

<!-- approved: macos/Sources/Moments/Map/MapScreen.swift macos/Sources/Moments/Map/MapTogetherFootprints.swift macos/Sources/Moments/Map/MacWishlistPanel.swift macos/Sources/Moments/Footprints/FootprintsModels.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| visited-places.near-town | 地图 · 去过的城市 · 苹果说不出名字的地方（没联网或查不到） | App 自带的离线数据说出国家和附近城市，一行「日本 · 京都附近」，国家名用系统自带的中文名；不写「海上」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/execution-D/item14/recommendation-item14.md | — 巡检不打开去过的城市，云端 Mac 也不会没联网；界面测试离线截图 | `MomentsUITests/MomentsUITests/testOfflineVisitedPlacesReadAsTheRecommendationInChinese` |
| visited-places.on-the-way | 地图 · 去过的城市 · 前后照片隔得又远又快（像在飞机上） | 一行「在路上 · 可能在飞机上（上海 → 东京）」；这些照片不算进去过的国家和城市 | 2026-12-05 | /mnt/project-files/review-2026-12-05/execution-D/item14/recommendation-item14.md | — 巡检不打开去过的城市，演示照片里也没有坐飞机的一段；界面测试用合成照片截图 | `MomentsUITests/MomentsUITests/testOfflineVisitedPlacesReadAsTheRecommendationInChinese` |
| visited-places.unknown | 地图 · 去过的城市 · 离线数据也说不出的地方（比如海里） | 只标位置：「未知地点 · 北纬 30.12°，东经 122.45°」，地图上照样钉在原处；不写「海上」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/execution-D/item14/recommendation-item14.md | — 巡检不打开去过的城市；界面测试离线截图 | `MomentsUITests/MomentsUITests/testOfflineVisitedPlacesReadAsTheRecommendationInChinese` |
| visited-places.countries | 地图 · 去过的国家 · 离线数据认出的国家 | 离线数据认出的国家照样列进去过的国家，用系统自带的中文名（macOS 写作「中国大陆」「日本」） | 2026-12-05 | /mnt/project-files/review-2026-12-05/execution-D/item14/recommendation-item14.md | — 巡检不打开去过的国家；界面测试离线截图 | `MomentsUITests/MomentsUITests/testOfflineVisitedPlacesReadAsTheRecommendationInChinese` |
| visited-places.together-toggle | 足迹 · 顶栏「全部足迹 / 一起去过」切换 | 一级「足迹」页顶栏右侧提供原生分段切换「全部足迹 \| 一起去过」（无共享且无恋人时隐藏）；切到「一起去过」后仅展示结伴篇章与同城同日双人足迹，左上统计条与国家/城市列表同步为共同足迹计数 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-Map/04-mac-map-together-toggle.png | — 巡检为单人演示库不显示切换，由界面测试双态截图验证 | `MomentsUITests/MomentsMapTogetherUITests/testFootprintsTogetherSwitchFiltersPlacesAndCountsInChinese` |
| visited-places.wishlist-popover | 足迹 · 左上统计条「N 想去」浮卡与地图虚线标点 | 左上浮动统计条并入「N 想去」按钮并弹出原生心愿清单浮卡（仅地点 + 谁提的 + 选填一句理由，底栏提供「在地图上显示想去标点」开关与可展开的「已经去过的愿望」）；地图默认叠加空心暖纸虚线标点 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-Couple-B/01-mac-map-before-after.png | — 巡检演示库不含心愿单样本，由界面测试开 `-MomentsUITestWishlistSamples` 截图验证 | `MomentsUITests/MomentsMapWishlistUITests/testFootprintsWishlistPopoverAndPinsInChinese` |
| visited-places.wishlist-arrival | 足迹 · 心愿城市到达亮起提示与归档 | 拍到心愿城市新照时，足迹顶栏下方安静浮出一次到达提示条（「你们终于去到了「…」」+「划进足迹」/「先留着」）；点「划进足迹」鼠尾草绿确认并归档进「已经去过的愿望」，点「先留着」写入本机不再重复打扰 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-Couple-B/03-arrived-glow-loop.png | — 巡检演示库不含心愿单到达样本，由界面测试开 `-MomentsUITestWishlistSamples` 截图验证 | `MomentsUITests/MomentsMapWishlistUITests/testFootprintsWishlistArrivalLightUpAndDismissInChinese` |
