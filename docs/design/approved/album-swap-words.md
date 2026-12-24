# Mac 和 iPhone · 回忆册换照片时的一行小字

2026-12-24 按推荐先选的说法 A 和样稿，maple 还没有亲自定，看过后可能再改；下面「定稿」一栏是选用的日期，不是他同意的日期。要改字，只改这份清单和字串；要整个去掉，撤回加这一行的 PR 就行。

<!-- approved: macos/Sources/Moments/Export/AlbumPageEditor.swift macos/Sources/MomentsPhone/Export/PhoneAlbumBook.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| album-swap-words.mac | Mac 回忆册 · 换照片，原来那张有字 | 「换成哪一张」下面的说明后多一段同样字号、同样颜色的小字「原来那张的字也离开这一页，在 Moments 里还在。」，在照片上方，没有图标和按钮 | 2026-12-24 | /mnt/project-files/design/album-swap-hint-2026-12-24/01-Mac-现在和加提示.png | — 巡检没有换照片这一站 | `MomentsUITests/MomentsChaptersRecapPDFUITests/testWholeBookCanBeLookedThrough` |
| album-swap-words.phone | iPhone 回忆册 · 换照片，原来那张有字 | 同一句话、同样的位置，浅色和深色都是说明文字的颜色 | 2026-12-24 | /mnt/project-files/design/album-swap-hint-2026-12-24/02-iPhone-浅色和深色.png | — 看 iPhone 巡检「回忆册换照片」那一站 | `MomentsPhoneUITests/ExportUITests/testSwappingAPhotoChangesTheOpenPage` |
| album-swap-words.none | 换照片，原来那张没有字，或这页已经不要字 | 没有这一行，和以前一样 | 2026-12-24 | /mnt/project-files/design/album-swap-hint-2026-12-24/README.md | — 巡检只截有字的一张 | `MomentsPhoneUITests/ExportUITests/testSwappingAPhotoChangesTheOpenPage` |
