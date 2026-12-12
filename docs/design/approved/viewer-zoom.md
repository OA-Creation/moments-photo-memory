# Mac 看大图时放大（事项 127）

maple 2026-12-12 看过 Mac 改前改后的录屏对比，同意按推荐把 Mac 照片缩放换成系统原生的缩放容器（和 iPhone 一样），并要求修掉原型的两处毛病：捏合时手指下的点要不动，缩回适屏时要直接居中。
他的原则：尽量用系统的；系统没问题、是我们的写法和系统冲突的，改我们的代码去适配系统，不绕开系统自己画。
样稿是那份录屏对比（左边旧实现，右边系统容器；每一段下面写了差异）。

<!-- approved: macos/Sources/Moments/Library/PhotoViewer.swift macos/Sources/Moments/Library/PhotoZoomView.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| viewer-zoom.pinch | 大图 · 触控板捏合放大 | 用系统原生的缩放容器（2026-12-12 maple 拍板改为系统原生组件）；放大时手指下的那一点一直留在手指下，不往中间漂；读屏和测试读得到缩放比例（「250%」） | 2026-12-12 | 项目文件夹 item126/compare/zoom-mac/index.html（第 1 段） | — 巡检截不到手势过程 | `MomentsUITests/MomentsViewerZoomUITests/testPinchKeepsThePointUnderTheFingersAndZoomingOutStaysCentred` |
| viewer-zoom.fit | 大图 · 捏合缩回适屏 | 缩到比适屏还小再松手：回到 100%，过程中照片一直居中，不先偏到左上再滑回中间；放到超过最大也停在 500% | 2026-12-12 | 项目文件夹 item126/compare/zoom-mac/index.html（第 3、3b 段） | — 巡检截不到手势过程 | `MomentsUITests/MomentsViewerZoomUITests/testPinchKeepsThePointUnderTheFingersAndZoomingOutStaysCentred` |
| viewer-zoom.pan | 大图 · 放大后平移 | 两指平移带系统的惯性，扫到边冲过头再弹回（系统的回弹）；鼠标按住也能拖动；放大时两指左右是平移，不翻页 | 2026-12-12 | 项目文件夹 item126/compare/zoom-mac/index.html（第 2、2b 段） | — 巡检截不到手势过程 | `MomentsUITests/MomentsViewerZoomUITests/testTwoFingersSidewaysTurnThePageAtFitAndPanAZoomedPhoto` |
| viewer-zoom.double-click | 大图 · 双击 | 双击以点击处为准放到 200%，再双击回到适屏并居中 | 2026-12-12 | 项目文件夹 item126/compare/zoom-mac/index.html（第 4、4b 段） | — 巡检截不到手势过程 | `MomentsUITests/MomentsViewerZoomUITests/testDoubleClickZoomsAtTheClickAndBackToFit` |
| viewer-zoom.paging | 大图 · 适屏时两指左右 | 适屏时两指左右照常跟手翻页，翻到的照片从适屏开始 | 2026-12-12 | 项目文件夹 item126/compare/zoom-mac/index.html（第 5 段） | — 巡检截不到手势过程 | `MomentsUITests/MomentsViewerZoomUITests/testTwoFingersSidewaysTurnThePageAtFitAndPanAZoomedPhoto` |
