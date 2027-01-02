import AppKit
import XCTest

/// The release tour: every page, sheet, menu, popover, alert, notice and
/// empty state once, on synthetic data, so the owner can look over the whole
/// app on one overview image before a release (`scripts/preflight.py`).
///
/// It runs only when the tour is asked for (ui-tests.yml, suite "tour", on a
/// GitHub Mac), once per language: `MOMENTS_TOUR_LANGUAGE` (set by the
/// workflow as `TEST_RUNNER_MOMENTS_TOUR_LANGUAGE`). Without it every group
/// is skipped, so a run of the whole scheme on a Mac never tours (the tour
/// opens the Photos import, which asks for the real library).
/// Each shot is the part of the screen the app covers (its window plus any
/// open sheet, popover or menu), named `tour.<language>.<id>`; each group
/// leaves a JSON list of its shots with their Chinese names, which
/// `scripts/contact_sheet.py` lays out. A stop that cannot be reached is
/// listed as missing and fails the test at the end, after every other shot
/// was taken, so one broken path never hides the rest of the tour.
final class MomentsVisualTourUITests: XCTestCase {
    private let timeout: TimeInterval = 12
    private var app = XCUIApplication()
    private var group = ""
    private var groupTitle = ""
    private var shots: [[String: String]] = []
    private var stopped: [String] = []
    /// Set by `finish()`. A group that never got there stopped early, and
    /// its last issue says why. Other issues (the app's runtime warnings,
    /// finish()'s own list of missing stops) do not mean that.
    private var finishing = false

    override func setUpWithError() throws {
        try super.setUpWithError()
        let asked: String = ProcessInfo.processInfo.environment["MOMENTS_TOUR_LANGUAGE"] ?? ""
        try XCTSkipIf(asked.isEmpty, "The release tour runs only when asked for (ui-tests.yml, suite tour)")
        // Stop at a hard failure so a lost window never gets clicks. Stops
        // that cannot be reached are recorded instead of asserted.
        continueAfterFailure = false
        shots = []
        stopped = []
        finishing = false
    }

    override func record(_ issue: XCTIssue) {
        print("TOUR-ISSUE \(language) \(group): \(issue.compactDescription)")
        stopped.append(issue.compactDescription)
        super.record(issue)
    }

    override func tearDown() {
        // Written even when the group stopped early, so the overview shows
        // where it stopped.
        if !group.isEmpty {
            if !finishing, let reason = stopped.last {
                shots.append(["id": "\(group)-99", "group": groupTitle, "title": "本组在此中断", "status": "missing", "note": reason])
            }
            let manifest: [String: Any] = ["language": language, "group": group, "groupTitle": groupTitle, "shots": shots]
            if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) {
                let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
                attachment.name = "tour.\(language).manifest.\(group)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            app.terminate()
        }
        super.tearDown()
    }

    // MARK: The groups, in the order of the overview

    /// Recent: the default landing page and the fixed 4-item sidebar.
    func test00Recent() {
        begin("00", "最近", arguments: [])
        guard find("recent.page", timeout: 20) != nil else {
            missing("01", "最近与四项侧边栏", "默认没有打开「最近」")
            return finish()
        }
        settle(1.0)
        shot("01", "最近与四项侧边栏")
        finish()
    }

    /// Recent couple rituals (CA1b): days-together capsule, Important Days sheet,
    /// the ⋯ menu, the time capsule list, its seal sheet, and the letter reader.
    func test00bRecentCoupleRituals() {
        begin("00b", "最近：天数与时光胶囊", arguments: ["-MomentsCoupleRituals", "YES", "-MomentsUITestCoupleRitualsSeed"])
        guard find("recent.daysTogether", timeout: 20) != nil else {
            missing("01", "天数胶囊与到期时光胶囊", "没有出现「在一起天数」胶囊")
            return finish()
        }
        settle(0.8)
        shot("01", "天数胶囊与到期时光胶囊")

        if let days = find("recent.daysTogether", timeout: 4) {
            days.click()
            if find("milestones.sheet", timeout: 5) != nil {
                settle(0.6)
                shot("02", "重要日子弹窗")
                escape()
                settle(0.4)
            } else {
                missing("02", "重要日子弹窗", "点天数胶囊没有弹出「重要日子」")
            }
        }

        if let more = find("recent.more", timeout: 4) {
            more.click()
            if let item = find("recent.more.capsules", timeout: 5) {
                settle(0.3)
                shot("05", "最近「⋯」菜单")
                item.click()
                if find("capsules.list.sheet", timeout: 5) != nil {
                    settle(0.6)
                    shot("06", "时光胶囊列表")
                    if let compose = find("recent.capsules.compose", timeout: 4) {
                        compose.click()
                        if find("capsule.seal.sheet", timeout: 5) != nil {
                            settle(0.6)
                            shot("03", "封进时光胶囊弹窗")
                            if let chapter = find("capsule.seal.chapter", timeout: 4) {
                                chapter.click()
                                settle(0.4)
                                shot("07", "关于哪个篇章 · 下拉菜单")
                                find("capsule.chapter.option.journeyB", timeout: 4)?.click()
                                settle(0.4)
                                shot("08", "封进时光胶囊 · 选了篇章")
                            } else {
                                missing("07", "关于哪个篇章 · 下拉菜单", "封存页没有「关于哪个篇章」")
                                missing("08", "封进时光胶囊 · 选了篇章", "封存页没有「关于哪个篇章」")
                            }
                            escape()
                            settle(0.4)
                        } else {
                            missing("03", "封进时光胶囊弹窗", "列表里点封进时光胶囊没有弹出封存页")
                        }
                    }
                    find("capsules.list.close", timeout: 4)?.click()
                    settle(0.4)
                } else {
                    missing("06", "时光胶囊列表", "菜单里点「时光胶囊」没有打开列表")
                }
            } else {
                missing("05", "最近「⋯」菜单", "点「⋯」没有出菜单")
                escape()
            }
        } else {
            missing("05", "最近「⋯」菜单", "「最近」右上角没有「⋯」")
        }

        if let openDue = find("recent.todayCapsule.open", timeout: 4) {
            openDue.click()
            if find("capsule.read.sheet", timeout: 5) != nil {
                settle(0.6)
                shot("04", "拆封时光胶囊读信页")
                escape()
            } else {
                missing("04", "拆封时光胶囊读信页", "点拆封没有弹出读信页")
            }
        }
        finish()
    }

    /// The Library: photos, the row of faces, selection, menus, filters,
    /// search, the sheets reached from a photo, and the bars after a change.
    func test01Library() {
        begin("01", "时刻", arguments: ["-MomentsUITestPeople"])
        guard let photo = firstPhoto() else { return finish() }
        let photoID = String(photo.identifier.dropFirst("library.photo.".count))
        shot("01", "时刻（有人物行）")

        let photos = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
        let second = photos.element(boundBy: 1)
        photo.click()
        if second.waitForExistence(timeout: timeout) {
            XCUIElement.perform(withKeyModifiers: .command) { second.click() }
            settle(0.4)
            shot("02", "选中两张照片")
        } else {
            missing("02", "选中两张照片", "「时刻」里不到两张照片")
        }
        photo.click()
        settle(0.3)

        photo.rightClick()
        if app.menus.firstMatch.waitForExistence(timeout: timeout) {
            settle(0.3)
            shot("03", "照片右键菜单")
        } else {
            missing("03", "照片右键菜单", "右键没有出菜单")
        }
        escape()

        if let plus = find("toolbar.import") {
            plus.click()
            if app.menus.firstMatch.waitForExistence(timeout: timeout) {
                settle(0.3)
                shot("04", "＋ 导入菜单")
            } else {
                missing("04", "＋ 导入菜单", "点 ＋ 没有出菜单")
            }
            escape()
        } else {
            missing("04", "＋ 导入菜单", "工具栏没有 ＋")
        }

        if let filter = find("toolbar.filter") {
            filter.click()
            if app.popovers.firstMatch.waitForExistence(timeout: timeout) {
                settle(0.4)
                shot("05", "筛选")
                if let date = find("filter.date", timeout: 4) {
                    date.click()
                    settle(0.6)
                    shot("06", "筛选：按日期")
                    escape()
                } else {
                    missing("06", "筛选：按日期", "筛选里没有日期")
                }
            } else {
                missing("05", "筛选", "筛选没有打开")
                missing("06", "筛选：按日期", "筛选没有打开")
            }
            escape()
            escapeAll()
        } else {
            missing("05", "筛选", "工具栏没有筛选按钮")
            missing("06", "筛选：按日期", "工具栏没有筛选按钮")
        }

        let search = app.searchFields.firstMatch
        if search.waitForExistence(timeout: timeout) {
            search.click()
            search.typeText("Alex")
            settle(1.0)
            shot("07", "搜索人名")
            search.typeKey("a", modifierFlags: .command)
            search.typeText("zzqx")
            settle(1.0)
            shot("08", "搜索没有结果")
            search.typeKey("a", modifierFlags: .command)
            search.typeKey(.delete, modifierFlags: [])
            escape()
            settle(0.6)
        } else {
            missing("07", "搜索人名", "没有搜索框")
            missing("08", "搜索没有结果", "没有搜索框")
        }

        if let memory = find("library.memory.\(photoID)") {
            memory.click()
            memory.typeText("Synthetic memory for the tour, long enough to wrap onto a second line under the photo")
            settle(0.8)
            shot("09", "在照片下写回忆")
            memory.typeText("\r")
            settle(0.6)
        } else {
            missing("09", "在照片下写回忆", "照片下没有回忆栏")
        }

        if openPhotoMenuItem(photo, "Adjust Date and Time…") {
            if find("viewer.date.done") != nil {
                settle(0.4)
                shot("10", "调整日期和时间")
            } else {
                missing("10", "调整日期和时间", "菜单项没有打开调整日期")
            }
            escape()
            waitForNoSheet()
        } else {
            missing("10", "调整日期和时间", "右键菜单里没有「调整日期和时间」")
        }

        if openPhotoMenuItem(photo, "Set Location…") {
            if let field = find("location.search") {
                settle(0.6)
                shot("11", "设置地点")
                field.click()
                field.typeText("Demo")
                settle(1.5)
                shot("12", "设置地点：搜索结果")
            } else {
                missing("11", "设置地点", "菜单项没有打开设置地点")
                missing("12", "设置地点：搜索结果", "菜单项没有打开设置地点")
            }
            if let cancel = find("location.cancel", timeout: 3) { cancel.click() } else { escape() }
            waitForNoSheet()
        } else {
            missing("11", "设置地点", "右键菜单里没有「设置地点」")
            missing("12", "设置地点：搜索结果", "右键菜单里没有「设置地点」")
        }

        photo.click()
        app.typeKey(.delete, modifierFlags: [])
        if app.sheets.firstMatch.waitForExistence(timeout: timeout) || app.dialogs.firstMatch.waitForExistence(timeout: 2) {
            settle(0.4)
            shot("13", "删除前确认")
            if let confirm = find("delete.confirm", timeout: 3) { confirm.click() } else { app.typeKey(.return, modifierFlags: []) }
            if find("delete.bar") != nil {
                settle(0.4)
                shot("14", "删除后可撤销")
            } else {
                missing("14", "删除后可撤销", "删除后没有撤销条")
            }
            app.typeKey("z", modifierFlags: .command)
            settle(0.8)
        } else {
            missing("13", "删除前确认", "按删除键没有确认")
            missing("14", "删除后可撤销", "按删除键没有确认")
        }

        if let place = findPrefix("library.place.") {
            place.click()
            if let field = find("library.scope.place") {
                settle(0.8)
                shot("15", "某个地点的照片")
                field.click()
                field.typeKey("a", modifierFlags: .command)
                field.typeText("Harbour\r")
                if find("correction.bar") != nil {
                    settle(0.4)
                    shot("16", "改正后可撤销")
                    find("correction.undo", timeout: 3)?.click()
                    settle(0.6)
                } else {
                    missing("16", "改正后可撤销", "改地名后没有撤销条")
                }
            } else {
                missing("15", "某个地点的照片", "点地名没有打开这个地点")
                missing("16", "改正后可撤销", "点地名没有打开这个地点")
            }
            back()
        } else {
            missing("15", "某个地点的照片", "照片下没有地名")
            missing("16", "改正后可撤销", "照片下没有地名")
        }

        if let person = find("library.person.Alex") {
            person.click()
            if find("library.scope") != nil {
                settle(0.8)
                shot("17", "某个人的照片")
                if let relation = find("library.scope.relation", timeout: 4) {
                    relation.click()
                    if app.menus.firstMatch.waitForExistence(timeout: timeout) {
                        settle(0.3)
                        shot("18", "人物关系菜单")
                        let own = app.menuItems[localized("Write your own…")].firstMatch
                        if own.waitForExistence(timeout: 3) {
                            own.click()
                            if app.sheets.firstMatch.waitForExistence(timeout: timeout) || app.dialogs.firstMatch.waitForExistence(timeout: 2) {
                                settle(0.4)
                                shot("19", "自己写关系")
                            } else {
                                missing("19", "自己写关系", "「自己写」没有弹出输入框")
                            }
                        } else {
                            missing("19", "自己写关系", "关系菜单里没有「自己写」")
                        }
                    } else {
                        missing("18", "人物关系菜单", "点关系没有出菜单")
                        missing("19", "自己写关系", "点关系没有出菜单")
                    }
                    escapeAll()
                } else {
                    missing("18", "人物关系菜单", "人物标题没有关系")
                    missing("19", "自己写关系", "人物标题没有关系")
                }
                if let face = find("library.scope.face", timeout: 4) {
                    face.click()
                    if app.popovers.firstMatch.waitForExistence(timeout: timeout) {
                        settle(0.4)
                        shot("20", "换代表脸")
                    } else {
                        missing("20", "换代表脸", "点头像没有出选择")
                    }
                    escapeAll()
                } else {
                    missing("20", "换代表脸", "人物标题没有头像")
                }
            } else {
                missing("17", "某个人的照片", "点人脸没有打开这个人")
            }
            back()
        } else {
            missing("17", "某个人的照片", "人物行里没有 Alex")
        }

        if let unnamed = find("library.person.unnamed") {
            unnamed.click()
            if find("library.scope") != nil {
                settle(0.8)
                shot("21", "没起名的人：这是谁？")
            } else {
                missing("21", "没起名的人：这是谁？", "点没起名的脸没有打开")
            }
            back()
        } else {
            missing("21", "没起名的人：这是谁？", "人物行里没有没起名的人")
        }
        finish()
    }

    /// The large viewer and what opens from it.
    func test02Viewer() {
        begin("02", "大图", arguments: ["-MomentsUITestPeople"])
        guard firstPhoto() != nil else { return finish() }
        // One of Alex's photos, so the viewer shows a face to name.
        if let person = find("library.person.Alex") {
            person.click()
            _ = find("library.scope")
            settle(0.8)
        }
        guard let photo = findPrefix("library.photo.") else {
            missing("01", "大图", "没有照片可开")
            return finish()
        }
        let photoID = String(photo.identifier.dropFirst("library.photo.".count))
        // A memory under the photo, so the viewer shows it with its comments.
        if let memory = find("library.memory.\(photoID)") {
            memory.click()
            memory.typeText("Synthetic memory: rain all afternoon, cards in the café\r")
            settle(0.6)
        }
        photo.doubleClick()
        guard find("viewer") != nil else {
            missing("01", "大图", "双击没有打开大图")
            return finish()
        }
        settle(1.2)
        shot("01", "大图")

        let date: XCUIElement = app.buttons["viewer.date"]
        if date.waitForExistence(timeout: timeout) {
            // As in the core viewer test: SwiftUI may report the date with the
            // info column's frame, and XCUITest's own click then tries to
            // scroll the column and ends the group. 30 pt under the top of
            // whichever frame it reports is on the date.
            print("TOUR-FRAME viewer.date \(date.frame)")
            date.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0)).withOffset(CGVector(dx: 40, dy: 30)).click()
            if let done = find("viewer.date.done") {
                settle(0.4)
                shot("02", "大图：改日期")
                // Done, not Escape: Escape also closes the viewer.
                done.click()
            } else if app.popovers.firstMatch.waitForExistence(timeout: 2) {
                settle(0.4)
                shot("02", "大图：改日期")
                escape()
            } else {
                missing("02", "大图：改日期", "点日期没有打开")
            }
        } else {
            missing("02", "大图：改日期", "大图没有日期")
        }

        // Each stop below starts in the viewer, opened again if the last one closed it.
        let inViewer: () -> Bool = { [unowned self] in
            if self.find("viewer", timeout: 2) != nil { return true }
            self.find("library.photo.\(photoID)", timeout: 4)?.doubleClick()
            let back: Bool = self.find("viewer") != nil
            if back { self.settle(1.0) }
            return back
        }
        if inViewer(), let place = control("viewer.location.menu", timeout: 4) ?? control("viewer.location.set", timeout: 2) {
            press(place)
            if app.menus.firstMatch.waitForExistence(timeout: timeout) || app.sheets.firstMatch.waitForExistence(timeout: 2) {
                settle(0.4)
                shot("03", "大图：地点菜单")
            } else {
                missing("03", "大图：地点菜单", "点地点没有出菜单")
            }
            escape()
            waitForNoSheet()
        } else {
            missing("03", "大图：地点菜单", "大图没有地点按钮")
        }

        let faceMenu = NSPredicate(format: "identifier BEGINSWITH %@ AND NOT (identifier BEGINSWITH %@) AND NOT (identifier BEGINSWITH %@) AND elementType != %@",
                                   "viewer.face.", "viewer.face.photos.", "viewer.face.ignored.", NSNumber(value: XCUIElement.ElementType.scrollView.rawValue))
        let face: XCUIElement = app.descendants(matching: .any).matching(faceMenu).firstMatch
        if inViewer(), face.waitForExistence(timeout: timeout) {
            press(face)
            if app.menus.firstMatch.waitForExistence(timeout: timeout) {
                settle(0.3)
                shot("04", "大图：人脸菜单")
            } else {
                missing("04", "大图：人脸菜单", "点人脸没有出菜单")
            }
            escape()
        } else {
            missing("04", "大图：人脸菜单", "这张照片上没有人脸")
        }

        if inViewer(), let postcard = find("viewer.postcard") {
            postcard.click()
            if find("postcard.sheet") != nil {
                settle(1.5)
                shot("05", "做明信片：正面")
                let messageSide = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", localized("Message Side"))).firstMatch
                if messageSide.waitForExistence(timeout: 4) {
                    messageSide.click()
                    settle(1.0)
                    shot("06", "做明信片：写字的一面")
                } else {
                    missing("06", "做明信片：写字的一面", "没有「写字的一面」")
                }
                if let cancel = find("postcard.cancel", timeout: 3) { cancel.click() } else { escape() }
                waitForNoSheet()
            } else {
                missing("05", "做明信片：正面", "信封没有打开明信片")
                missing("06", "做明信片：写字的一面", "信封没有打开明信片")
            }
        } else {
            missing("05", "做明信片：正面", "大图没有信封按钮")
            missing("06", "做明信片：写字的一面", "大图没有信封按钮")
        }

        if inViewer(), let trash = find("viewer.delete") {
            trash.click()
            if app.sheets.firstMatch.waitForExistence(timeout: timeout) || app.dialogs.firstMatch.waitForExistence(timeout: 2) {
                settle(0.4)
                shot("07", "大图：删除前确认")
            } else {
                missing("07", "大图：删除前确认", "垃圾桶没有确认")
            }
            escape()
            waitForNoSheet()
        } else {
            missing("07", "大图：删除前确认", "大图没有垃圾桶")
        }
        escape()
        finish()
    }

    /// The line under the chapter of a shared photo, and its explanation.
    func test02bViewerAudience() {
        begin("02b", "大图：谁看得到", arguments: ["-MomentsUITestPartnerSharedChapter", "journeyA", "-MomentsUITestPhotoAudience",
                                               "-moments.people.partnerName", "Synthetic Kai"])
        guard firstPhoto() != nil, let photo = find("library.photo.D0003", timeout: 25) else {
            missing("01", "大图：谁看得到", "没有结伴篇章里的照片")
            return finish()
        }
        photo.doubleClick()
        if let line = find("viewer.audience") {
            line.click()
            if find("viewer.audience.openChapter") != nil {
                settle(0.5)
                shot("01", "大图：谁看得到")
            } else {
                missing("01", "大图：谁看得到", "点小字没有出说明")
            }
        } else {
            missing("01", "大图：谁看得到", "篇章下面没有小字")
        }
        finish()
    }

    /// A burst shown as one stack, in the grid and in the viewer.
    func test03Stack() {
        begin("03", "连拍", arguments: ["-MomentsUITestBurst"])
        find("sidebar.library")?.click()
        guard let stack = findPrefix("library.stack.", timeout: 20) else {
            missing("01", "「时刻」里的连拍", "没有连拍")
            return finish()
        }
        settle(0.6)
        shot("01", "「时刻」里的连拍")
        stack.doubleClick()
        if find("viewer.stack") != nil {
            settle(1.0)
            shot("02", "大图里的连拍")
        } else {
            missing("02", "大图里的连拍", "大图没有连拍条")
        }
        escape()
        finish()
    }

    /// Chapters: the shelf, a chapter, and everything that opens from them.
    func test04Chapters() {
        begin("04", "篇章", arguments: ["-MomentsUITestPeople", "-moments.people.myName", "Synthetic Robin", "-moments.people.partnerName", "Synthetic Kai"])
        guard let trips = find("sidebar.trips") else { return finish() }
        trips.click()
        guard let card = find("trips.card.journeyA", timeout: 20) else {
            missing("01", "篇章", "篇章页没有卡片")
            return finish()
        }
        settle(1.2)
        shot("01", "篇章")

        if let front = find("trips.cover.front.journeyA", timeout: 4) {
            front.click()
            if findPrefix("trips.cover.pick.") != nil {
                settle(0.6)
                shot("02", "换封面")
            } else {
                missing("02", "换封面", "点封面没有出照片")
            }
            escapeAll()
        } else {
            missing("02", "换封面", "卡片没有封面")
        }

        if let dates = find("trips.card.dates.journeyA", timeout: 4) {
            dates.click()
            if find("trips.dates.preview") != nil {
                settle(0.5)
                shot("03", "改篇章日期")
            } else {
                missing("03", "改篇章日期", "点日期没有打开")
            }
            escapeAll()
        } else {
            missing("03", "改篇章日期", "卡片没有日期")
        }

        if let plus = find("trips.new", timeout: 4) {
            plus.click()
            if find("trips.new.name") != nil {
                settle(0.6)
                shot("04", "新建篇章")
            } else {
                missing("04", "新建篇章", "＋ 没有打开新建篇章")
            }
            escape()
            waitForNoSheet()
        } else {
            missing("04", "新建篇章", "篇章页没有 ＋")
        }

        card.click()
        guard find("trips.memory.trip") != nil else {
            missing("05", "打开一个篇章", "点卡片没有打开篇章")
            return finish()
        }
        settle(1.5)
        shot("05", "打开一个篇章")
        // Down to the days, scrolling where the chapter is.
        app.windows.firstMatch.scroll(byDeltaX: 0, deltaY: -500)
        settle(0.8)
        shot("06", "篇章：往下翻（按天）")

        let dayMenus = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.day.menu."))
        if dayMenus.firstMatch.waitForExistence(timeout: timeout),
           let day = dayMenus.allElementsBoundByIndex.first(where: { $0.isHittable }) ?? Optional(dayMenus.firstMatch) {
            press(day)
            if app.menus.firstMatch.waitForExistence(timeout: timeout) {
                settle(0.3)
                shot("07", "某一天的菜单")
            } else {
                missing("07", "某一天的菜单", "点「…」没有出菜单")
            }
            escape()
        } else {
            missing("07", "某一天的菜单", "篇章里没有某一天的「…」")
        }

        if let more = find("trips.more") {
            more.click()
            if app.menus.firstMatch.waitForExistence(timeout: timeout) {
                settle(0.3)
                shot("08", "篇章：更多菜单")
            } else {
                missing("08", "篇章：更多菜单", "「更多」没有出菜单")
            }
            escape()
            if openMenuItem(more, identifier: "trips.exportBook", title: "Make a Memory Book…") {
                if find("memoryBook.sheet") != nil {
                    _ = find("recapPDF.nextPage", timeout: 20)
                    settle(1.5)
                    shot("09", "做成回忆册")
                } else {
                    missing("09", "做成回忆册", "没有打开回忆册")
                }
                if let cancel = find("memoryBook.cancel", timeout: 3) { cancel.click() } else { escape() }
                waitForNoSheet()
            } else {
                missing("09", "做成回忆册", "「更多」里没有「做成回忆册」")
            }
            if openMenuItem(more, identifier: "trips.nottrip", title: "This is not a trip…") {
                if app.sheets.firstMatch.waitForExistence(timeout: timeout) {
                    settle(0.6)
                    shot("10", "这不是旅行")
                } else {
                    missing("10", "这不是旅行", "没有打开「这不是旅行」")
                }
                escape()
                waitForNoSheet()
            } else {
                missing("10", "这不是旅行", "「更多」里没有「这不是旅行」")
            }
        } else {
            missing("08", "篇章：更多菜单", "篇章没有「更多」")
            missing("09", "做成回忆册", "篇章没有「更多」")
            missing("10", "这不是旅行", "篇章没有「更多」")
        }
        back()
        if let mode = find("trips.mode", timeout: 4),
           let recapSegment = modeSegment(in: mode, id: "trips.mode.recap", titleKey: "Recap", index: 1) {
            recapSegment.click()
            if find("recap.heading", timeout: 8) != nil {
                settle(0.8)
                shot("11", "年度回顾")
                find("recap.exportPDF")?.click()
                if find("recapPDF.checked", timeout: 20) != nil {
                    settle(0.8)
                    shot("13", "年度回忆册：挑照片")
                    tourTheYearBook()
                } else {
                    missing("13", "年度回忆册：挑照片", "没有显示自动挑选的照片")
                }
                find("recapPDF.cancel", timeout: 3)?.click()
                settle(0.4)
                find("recap.page", timeout: 2)?.scroll(byDeltaX: 0, deltaY: -800)
                settle(0.4)
                if let smartCard = find("recap.smart.bothOfUsInFrame", timeout: 4) {
                    smartCard.click()
                    if find("smartCollections.picker", timeout: 8) != nil {
                        settle(0.8)
                        shot("12", "自动专题")
                    } else {
                        missing("12", "自动专题", "点专题卡片没有打开自动专题")
                    }
                    find("smartCollections.back", timeout: 4)?.click()
                    settle(0.4)
                } else {
                    missing("12", "自动专题", "年度回顾下方没有三组自动专题卡片")
                }
            } else {
                missing("11", "年度回顾", "切到「回顾」没有显示年度回顾")
                missing("12", "自动专题", "切到「回顾」没有显示年度回顾")
            }
            if let shelfSegment = modeSegment(in: mode, id: "trips.mode.shelf", titleKey: "Shelf", index: 0) {
                shelfSegment.click()
            }
        } else {
            missing("11", "年度回顾", "篇章顶栏没有「书架 | 回顾」切换")
        }
        finish()
    }

    /// The year's whole book, then one of its pages in the right column.
    private func tourTheYearBook() {
        find("recapPDF.next", timeout: 3)?.click()
        guard let next = find("recapPDF.nextPage", timeout: 20) else {
            missing("14", "年度回忆册：翻整本", "没有排出整本")
            missing("15", "年度回忆册：改一页", "没有排出整本")
            return
        }
        next.click()
        next.click()
        settle(1.0)
        shot("14", "年度回忆册：翻整本")
        find("recapPDF.page", timeout: 4)?.click()
        if find("recapPDF.restorePage", timeout: 8) != nil {
            settle(0.8)
            shot("15", "年度回忆册：改一页")
        } else {
            missing("15", "年度回忆册：改一页", "点一页，右边没有换成这一页")
        }
    }

    /// The question about what some days were, from its banner.
    func test05ChapterQuestion() {
        begin("05", "篇章：问一问", arguments: ["-MomentsUITestChapterQuestion"])
        find("sidebar.trips")?.click()
        guard let look = find("chapters.judge.banner.look", timeout: 30) else {
            missing("01", "篇章上方的提问", "篇章页没有提问")
            return finish()
        }
        settle(0.8)
        shot("01", "篇章上方的提问")
        look.click()
        if find("chapters.ask") != nil {
            settle(1.0)
            shot("02", "这些天是什么？")
            if let other = find("chapters.ask.choice.other", timeout: 4) {
                other.click()
                settle(0.6)
                shot("03", "这些天是什么？自己写")
            } else {
                missing("03", "这些天是什么？自己写", "没有「其他」")
            }
        } else {
            missing("02", "这些天是什么？", "提问没有打开")
            missing("03", "这些天是什么？自己写", "提问没有打开")
        }
        escapeAll()
        finish()
    }

    /// A long stay and a place you often go, on the shelf and opened.
    func test06LongStay() {
        begin("06", "篇章：长住和常去", arguments: ["-MomentsUITestLongStay"])
        find("sidebar.trips")?.click()
        guard findPrefix("trips.card.often.", timeout: 45) != nil else {
            missing("01", "常去的地方", "没有常去地方的卡片")
            return finish()
        }
        settle(1.0)
        shot("01", "常去的地方")
        // Only when the synthetic year has places to confirm.
        if find("places.banner", timeout: 2) != nil {
            shot("02", "认一认常去的地方")
        }
        let stay = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.card.stay.")).firstMatch
        let shelf = find("trips.shelf", timeout: 4)
        var scrolls = 0
        while !stay.exists && scrolls < 8 {
            shelf?.scroll(byDeltaX: 0, deltaY: -300)
            settle(0.5)
            scrolls += 1
        }
        if stay.exists {
            shelf?.scroll(byDeltaX: 0, deltaY: -250)
            settle(0.8)
            shot("03", "长住")
            if let name = findPrefix("trips.card.name.stay.") {
                name.click()
                if find("window.back") != nil {
                    settle(1.2)
                    shot("04", "打开长住")
                } else {
                    missing("04", "打开长住", "点名字没有打开")
                }
                back()
            } else {
                missing("04", "打开长住", "长住卡片没有名字")
            }
        } else {
            missing("03", "长住", "没有长住的卡片")
            missing("04", "打开长住", "没有长住的卡片")
        }
        finish()
    }

    /// The large map: the globe, the photos' places, one place's photos and
    /// the counts of countries and cities.
    func test07Map() {
        begin("07", "地图", arguments: [])
        guard let footprints = find("sidebar.footprints", timeout: 20) else {
            missing("01", "大地图：地球", "侧边栏没有「足迹」")
            return finish()
        }
        footprints.click()
        guard find("map.view", timeout: 30) != nil else {
            missing("01", "大地图：地球", "「足迹」没有打开大地图")
            return finish()
        }
        settle(2.0)
        shot("01", "大地图：地球")
        // The countries and cities show only over the whole globe, once the
        // places are looked up: before "Fit All" zooms in.
        if find("map.stats", timeout: 30) == nil {
            print("TOUR-NOTE the globe shows no countries card")
        }
        for (id, identifier, title) in [("02", "map.stats.countries", "地图：去过的国家"), ("03", "map.stats.cities", "地图：去过的城市")] {
            if let button = find(identifier, timeout: 4) {
                press(button)
                if app.popovers.firstMatch.waitForExistence(timeout: timeout) {
                    settle(0.5)
                    shot(id, title)
                } else {
                    missing(id, title, "点了没有打开")
                }
                escapeAll()
            } else {
                missing(id, title, "地球上没有这个数字")
            }
        }
        if let fit = find("map.fit") {
            settle(1.0)
            fit.click()
            settle(2.5)
            shot("04", "大地图：照片所在的地方")
        } else {
            missing("04", "大地图：照片所在的地方", "没有「看全部」")
        }
        if let marker = find("map.marker.D0001", timeout: 6) ?? findPrefix("map.marker.") {
            marker.click()
            if find("map.panel") != nil {
                settle(1.2)
                shot("05", "地图：一个地方的照片")
            } else {
                missing("05", "地图：一个地方的照片", "点地点没有出照片")
            }
            escape()
        } else {
            missing("05", "地图：一个地方的照片", "地图上没有地点")
        }
        finish()
    }

    /// Recently Deleted, with a deleted photo and one Moments hid on its own
    /// as a screenshot.
    func test08RecentlyDeleted() {
        begin("08", "最近删除", arguments: ["-MomentsUITestHiddenScreenImage"])
        guard let photo = firstPhoto() else { return finish() }
        let photoID = String(photo.identifier.dropFirst("library.photo.".count))
        photo.click()
        // ⌘⌫ deletes without asking.
        app.typeKey(.delete, modifierFlags: .command)
        guard let trash = find("sidebar.recently-deleted") else {
            missing("01", "最近删除", "侧栏没有最近删除")
            return finish()
        }
        trash.click()
        guard let deleted = find("recently-deleted.photo.\(photoID)") else {
            missing("01", "最近删除", "删掉的照片不在最近删除里")
            return finish()
        }
        settle(1.0)
        shot("01", "最近删除")
        deleted.rightClick()
        if app.menus.firstMatch.waitForExistence(timeout: timeout) {
            settle(0.3)
            shot("02", "最近删除：右键菜单")
        } else {
            missing("02", "最近删除：右键菜单", "右键没有出菜单")
        }
        escape()
        if let all = find("recently-deleted.delete", timeout: 4) {
            all.click()
            if app.sheets.firstMatch.waitForExistence(timeout: timeout) || app.dialogs.firstMatch.waitForExistence(timeout: 2) {
                settle(0.4)
                shot("03", "永久删除前确认")
            } else {
                missing("03", "永久删除前确认", "「全部删除」没有确认")
            }
            escape()
            waitForNoSheet()
        } else {
            missing("03", "永久删除前确认", "没有「全部删除」")
        }
        finish()
    }

    /// Settings, from top to bottom, and the sheets it opens.
    func test09Settings() {
        begin("09", "设置", arguments: [])
        guard let settings = openSettings() else { return finish() }
        // Settings opens on General; each of its four tabs holds only its
        // own rows, so every stop first shows the tab its row is on.
        settle(1.0)
        shot("01", "设置·通用（上）", base: settings)
        let page = find("settings.page", timeout: 2)
        for _ in 0..<4 { page?.scroll(byDeltaX: 0, deltaY: -420) }
        settle(0.8)
        shot("02", "设置·通用（下）", base: settings)

        if let add = find("settings.places.add", timeout: 4) {
            press(add)
            if find("settings.places.add.search") != nil || app.sheets.firstMatch.waitForExistence(timeout: 2) {
                settle(0.8)
                shot("05", "添加我的地方", base: settings)
            } else {
                missing("05", "添加我的地方", "没有打开添加地方")
            }
            escape()
            waitForNoSheet()
        } else {
            missing("05", "添加我的地方", "设置「通用」里没有「添加地方」")
        }

        showSettingsTab(.sharing)
        shot("03", "设置·共享与云端", base: settings)
        showSettingsTab(.aiFilms)
        shot("06", "设置·AI 与电影", base: settings)
        showSettingsTab(.backupAbout)
        shot("07", "设置·备份与关于", base: settings)

        if let privacy = find("settings.about-privacy", timeout: 4) {
            press(privacy)
            if find("privacy.sheet") != nil {
                settle(0.8)
                shot("08", "隐私说明", base: settings)
            } else {
                missing("08", "隐私说明", "没有打开隐私说明")
            }
            escape()
            waitForNoSheet()
        } else {
            missing("08", "隐私说明", "设置「备份与关于」里没有「隐私说明…」")
        }

        // "Restore from Backup…" is in group 12: the in-memory library here
        // has no backup folder, so the button is off.

        if let export = find("settings.export-memories", timeout: 4) {
            press(export)
            if find("memoryArchive.sheet") != nil {
                settle(0.8)
                shot("04", "把回忆存成文字", base: settings)
            } else {
                missing("04", "把回忆存成文字", "没有打开「把回忆存成文字」")
            }
            if let cancel = find("memoryArchive.cancel", timeout: 3) { cancel.click() } else { escape() }
            waitForNoSheet()
        } else {
            missing("04", "把回忆存成文字", "设置「备份与关于」里没有「把回忆存成文字」")
        }
        finish()
    }

    /// Chapter films in Settings, on the owner's Mac joined to the in-memory
    /// relay: connected, an invite for the partner, and the two confirmations.
    func test09bFilmSettings() {
        begin("09b", "做动画设置", arguments: ["-MomentsUITestFilm", "owner"])
        guard let settings = openSettings() else { return finish() }
        showSettingsTab(.aiFilms)
        let page = find("settings.page", timeout: 2)
        // The relay, the Macs on it, invite and disconnect sit under
        // Advanced, which starts folded (#550).
        let advanced = app.descendants(matching: .any).matching(identifier: "settings.film.advanced-toggle").firstMatch
        for _ in 0..<10 where !(advanced.exists && advanced.isHittable) { page?.scroll(byDeltaX: 0, deltaY: -300) }
        let status = app.descendants(matching: .any).matching(identifier: "settings.film.relay").firstMatch
        if !status.exists, advanced.waitForExistence(timeout: timeout) {
            press(advanced)
            settle(0.6)
        }
        for _ in 0..<10 where !(status.exists && status.isHittable) { page?.scroll(byDeltaX: 0, deltaY: -300) }
        guard status.waitForExistence(timeout: timeout) else {
            missing("01", "做动画：已连上", "设置「AI 与电影」里展开「高级」后没有中转站")
            return finish()
        }
        settle(1.0)
        shot("01", "做动画：已连上", base: settings)

        if let invite = find("settings.film.invite", timeout: 4) {
            invite.click()
            if let make = find("settings.film.invite.make") {
                settle(0.6)
                shot("02", "做动画：邀请对方（可勾自动同意）", base: settings)
                make.click()
                if find("settings.film.send-invite") != nil {
                    settle(0.6)
                    shot("03", "做动画：邀请做好了，发送邀请…", base: settings)
                } else {
                    missing("03", "做动画：邀请做好了，发送邀请…", "点「发送邀请…」后行里没有「发送邀请…」")
                }
            } else {
                missing("02", "做动画：邀请对方（可勾自动同意）", "点「邀请对方…」后没有弹出选项")
            }
        } else {
            missing("02", "做动画：邀请对方（可勾自动同意）", "没有「邀请对方…」")
        }

        if let remove = find("settings.film.remove", timeout: 4) {
            remove.click()
            if find("settings.film.remove.confirm") != nil {
                settle(0.6)
                shot("04", "做动画：移除对方的 Mac 前确认", base: settings)
            } else {
                missing("04", "做动画：移除对方的 Mac 前确认", "没有确认")
            }
            escape()
        } else {
            missing("04", "做动画：移除对方的 Mac 前确认", "没有对方的 Mac")
        }

        if let disconnect = find("settings.film.disconnect", timeout: 4) {
            disconnect.click()
            if find("settings.film.disconnect.confirm") != nil {
                settle(0.6)
                shot("05", "做动画：断开这台 Mac 前确认", base: settings)
            } else {
                missing("05", "做动画：断开这台 Mac 前确认", "没有确认")
            }
            escape()
        } else {
            missing("05", "做动画：断开这台 Mac 前确认", "没有「断开…」")
        }
        finish()
    }

    /// The owner's side of the partner's films: her request on the chapter
    /// (Cancel / Confirm), and Settings when the relay paused itself.
    func test09dFilmPartnerAsks() {
        begin("09d", "做动画：对方发起", arguments: ["-MomentsUITestFilm", "owner", "-MomentsUITestFilmCharacters",
                                                  "-MomentsUITestFilmAsk", "journeyA", "-MomentsUITestFilmPaused"])
        if let trips = find("sidebar.trips") {
            trips.click()
            if let card = find("trips.card.journeyA", timeout: 20) {
                card.click()
                if find("film.banner.confirm", timeout: 20) != nil {
                    settle(0.8)
                    shot("01", "做动画：对方发起，你确认或取消")
                } else {
                    missing("01", "做动画：对方发起，你确认或取消", "篇章顶上没有对方的请求")
                }
            } else {
                missing("01", "做动画：对方发起，你确认或取消", "篇章页没有卡片")
            }
        }
        guard let settings = openSettings() else { return finish() }
        showSettingsTab(.aiFilms)
        let page = find("settings.page", timeout: 2)
        let status = app.descendants(matching: .any).matching(identifier: "settings.film.relay").firstMatch
        for _ in 0..<10 where !(status.exists && status.isHittable) { page?.scroll(byDeltaX: 0, deltaY: -300) }
        if find("settings.film.resume", timeout: 10) != nil {
            settle(0.6)
            shot("02", "做动画：中转站停住了（只有你看得到）", base: settings)
        } else {
            missing("02", "做动画：中转站停住了（只有你看得到）", "设置「AI 与电影」里没有「继续」")
        }
        finish()
    }

    /// A style in the people's own words: the words, then the sample with
    /// how Claude understood them, against the in-memory relay.
    func test09eFilmOwnStyle() {
        begin("09e", "做动画：自己描述的画风", arguments: ["-MomentsUITestFilm", "owner", "-MomentsUITestFilmCharacters"])
        guard let trips = find("sidebar.trips") else { return finish() }
        trips.click()
        guard let card = find("trips.card.journeyA", timeout: 20) else {
            missing("01", "做动画：自己描述", "篇章页没有卡片")
            missing("02", "做动画：小样好了", "篇章页没有卡片")
            return finish()
        }
        card.click()
        guard let film = find("film.button", timeout: 10) else {
            missing("01", "做动画：自己描述", "篇章没有「动画」按钮")
            missing("02", "做动画：小样好了", "篇章没有「动画」按钮")
            return finish()
        }
        film.click()
        guard let own = find("film.style.custom") else {
            missing("01", "做动画：自己描述", "挑画风里没有「自己描述」")
            missing("02", "做动画：小样好了", "挑画风里没有「自己描述」")
            escapeAll()
            return finish()
        }
        own.click()
        if let words = find("film.start.words") {
            words.click()
            words.typeText("Coloured pencils in a squared exercise book, colour over the lines")
        }
        settle(0.6)
        shot("01", "做动画：自己描述")
        find("film.start.go")?.click()
        if let look = find("film.banner.sample", timeout: 60) {
            press(look)
            if find("film.sample.take") != nil {
                settle(0.8)
                shot("02", "做动画：小样好了")
            } else {
                missing("02", "做动画：小样好了", "点「看看」没有小样")
            }
        } else {
            missing("02", "做动画：小样好了", "小样一直没画好")
        }
        escapeAll()
        finish()
    }

    /// When no film relay is linked yet, the Film toolbar button stays visible
    /// and opens the inline setup popover on click.
    func test09fFilmSetupPopover() {
        begin("09f", "做动画：未绑定引导", arguments: [])
        guard let trips = find("sidebar.trips") else { return finish() }
        trips.click()
        guard let card = find("trips.card.journeyA", timeout: 20) else {
            missing("01", "做动画：未绑定引导", "篇章页没有卡片")
            return finish()
        }
        card.click()
        guard let film = find("film.button", timeout: 10) else {
            missing("01", "做动画：未绑定引导", "未绑定时篇章没有「动画」按钮")
            return finish()
        }
        film.click()
        if find("film.setup.popover", timeout: 10) != nil {
            settle(0.4)
            shot("01", "做动画：未绑定引导")
        } else {
            missing("01", "做动画：未绑定引导", "点未绑定的「动画」按钮没有弹出配置气泡")
        }
        escapeAll()
        finish()
    }

    /// Starts over with the stand-in's scene and opens the film page.
    private func opensDrawnFilm(_ scene: String, shows identifier: String) -> Bool {
        begin("09g", "画篇章动画", arguments: ["-MomentsDrawnFilm", "YES", "-MomentsDrawnFilmStandIn", scene])
        find("sidebar.trips")?.click()
        find("trips.card.journeyA", timeout: 20)?.click()
        find("drawnFilm.button", timeout: 10)?.click()
        guard find(identifier, timeout: 10) != nil else { return false }
        settle(0.6)
        return true
    }

    /// Films drawn with the person's own AI, on the stand-in: the page before
    /// it starts, while it is drawn, done, and the states that need an answer.
    func test09gDrawnFilm() {
        if opensDrawnFilm("fresh", shows: "drawnFilm.start") {
            shot("01", "画动画：开始前说明")
        } else {
            missing("01", "画动画：开始前说明", "这个状态没有出现（fresh）")
        }
        if opensDrawnFilm("first", shows: "drawnFilm.settings") {
            shot("02", "画动画：先连一次 AI")
        } else {
            missing("02", "画动画：先连一次 AI", "这个状态没有出现（first）")
        }
        if opensDrawnFilm("drawing", shows: "drawnFilm.stop") {
            shot("03", "画动画：边画边看")
        } else {
            missing("03", "画动画：边画边看", "这个状态没有出现（drawing）")
        }
        if opensDrawnFilm("done", shows: "drawnFilm.save") {
            shot("04", "画动画：画好了")
        } else {
            missing("04", "画动画：画好了", "这个状态没有出现（done）")
        }
        if opensDrawnFilm("stopped-offline", shows: "drawnFilm.resume") {
            shot("05", "画动画：没有网络")
        } else {
            missing("05", "画动画：没有网络", "这个状态没有出现（stopped-offline）")
        }
        if opensDrawnFilm("stopped-outOfCredit", shows: "drawnFilm.settings") {
            shot("06", "画动画：额度用完")
        } else {
            missing("06", "画动画：额度用完", "这个状态没有出现（stopped-outOfCredit）")
        }
        if opensDrawnFilm("broken", shows: "drawnFilm.part.s04") {
            shot("07", "画动画：有一段没画好")
        } else {
            missing("07", "画动画：有一段没画好", "这个状态没有出现（broken）")
        }
        finish()
    }

    /// Making a chapter into a film, against the in-memory relay: the
    /// characters first, their card, the styles, the script to read, the
    /// progress line and the poster. Nothing reaches a network or Claude.
    func test09cChapterFilm() {
        begin("09c", "做动画", arguments: ["-MomentsUITestFilm", "owner"])
        guard let trips = find("sidebar.trips") else { return finish() }
        trips.click()
        guard let card = find("trips.card.journeyA", timeout: 20) else {
            missing("01", "做动画：先画主角", "篇章页没有卡片")
            return finish()
        }
        card.click()
        guard let film = find("film.button", timeout: 10) else {
            missing("01", "做动画：先画主角", "篇章没有「动画」按钮")
            return finish()
        }
        film.click()
        guard let castStart = find("film.cast.start") else {
            missing("01", "做动画：先画主角", "第一次点「动画」没有「先画主角」")
            return finish()
        }
        settle(0.6)
        shot("01", "做动画：先画主角")
        castStart.click()

        if let look = find("film.banner.characters", timeout: 60) {
            settle(0.4)
            shot("02", "做动画：角色画好了（篇章页顶上）")
            press(look)
            if let approve = find("film.characters.approve") {
                settle(0.6)
                shot("03", "做动画：角色卡")
                approve.click()
            } else {
                missing("03", "做动画：角色卡", "点「看看」没有角色卡")
                escapeAll()
            }
        } else {
            missing("02", "做动画：角色画好了（篇章页顶上）", "角色一直没画好")
            missing("03", "做动画：角色卡", "角色一直没画好")
        }

        film.click()
        if let go = find("film.start.go") {
            settle(0.6)
            shot("04", "做动画：挑画风")
            go.click()
        } else {
            missing("04", "做动画：挑画风", "点「动画」没有挑画风")
            escapeAll()
        }
        if find("film.steps", timeout: 10) != nil {
            shot("05", "做动画：进度（写剧本）")
        } else {
            missing("05", "做动画：进度（写剧本）", "篇章页顶上没有进度")
        }

        if let read = find("film.banner.script", timeout: 60) {
            settle(0.4)
            shot("06", "做动画：剧本写好了")
            press(read)
            if let draw = find("film.script.draw") {
                settle(0.8)
                shot("07", "做动画：看剧本")
                draw.click()
            } else {
                missing("07", "做动画：看剧本", "点「看剧本」没有剧本")
                escapeAll()
            }
        } else {
            missing("06", "做动画：剧本写好了", "剧本一直没写好")
            missing("07", "做动画：看剧本", "剧本一直没写好")
        }

        if let poster = find("film.poster", timeout: 90) {
            settle(0.6)
            shot("08", "做动画：做好了的海报")
            press(poster)
            if find("film.player.save") != nil {
                settle(0.8)
                shot("09", "做动画：播放（存成视频…）")
            } else {
                missing("09", "做动画：播放（存成视频…）", "点海报没有打开动画")
            }
            tourChangesTheFilm()
        } else {
            missing("08", "做动画：做好了的海报", "动画一直没做好")
            missing("09", "做动画：播放（存成视频…）", "动画一直没做好")
            missing("10", "做动画：换画风", "动画一直没做好")
            missing("11", "做动画：改一改", "动画一直没做好")
            missing("12", "做动画：换回之前的版本", "动画一直没做好")
        }
        finish()
    }

    /// 09c-10 to 12: from the player, "Change Style" (closed again), "Change
    /// It" (started), and once the changed film is in, the versions menu.
    private func tourChangesTheFilm() {
        if let restyle = find("film.player.restyle"), restyle.isEnabled {
            restyle.click()
            if find("film.restyle.go") != nil {
                settle(0.6)
                shot("10", "做动画：换画风")
                app.typeKey(.escape, modifierFlags: [])
            } else {
                missing("10", "做动画：换画风", "点「换画风」没有挑画风")
            }
        } else {
            missing("10", "做动画：换画风", "播放页没有能点的「换画风」")
        }
        guard let revise = find("film.player.revise"), revise.isEnabled else {
            missing("11", "做动画：改一改", "播放页没有能点的「改一改」")
            missing("12", "做动画：换回之前的版本", "没能改一改")
            return escapeAll()
        }
        revise.click()
        guard let wish = find("film.revise.wish") else {
            missing("11", "做动画：改一改", "点「改一改」没有改一改")
            missing("12", "做动画：换回之前的版本", "没能改一改")
            return escapeAll()
        }
        wish.click()
        wish.typeText("Make the cat a little rounder")
        find("film.revise.shot.s02")?.click()
        settle(0.6)
        shot("11", "做动画：改一改")
        find("film.revise.go")?.click()
        guard waitForSecondVersion(), let poster = find("film.poster", timeout: 10) else {
            missing("12", "做动画：换回之前的版本", "改过的动画一直没做好")
            return
        }
        press(poster)
        guard let versions = find("film.player.versions") else {
            missing("12", "做动画：换回之前的版本", "播放页没有版本菜单")
            return escapeAll()
        }
        versions.click()
        settle(0.6)
        shot("12", "做动画：换回之前的版本")
        app.typeKey(.escape, modifierFlags: [])
        escapeAll()
    }

    /// The progress row goes away once the changed film is collected.
    private func waitForSecondVersion() -> Bool {
        guard let steps = find("film.steps", timeout: 10) else { return false }
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: steps)
        return XCTWaiter().wait(for: [gone], timeout: 90) == .completed
    }

    /// "Send Diagnostics…": the report first, before anything is sent. The
    /// address never resolves, and nothing is sent.
    func test10SendDiagnostics() {
        begin("10", "发送诊断", arguments: ["-MomentsFeedbackHostForTesting", "diagnostics.invalid", "-MomentsUITestOpensSendDiagnostics", "YES"])
        guard let settings = openSettings() else { return finish() }
        showSettingsTab(.backupAbout)
        let page = find("settings.page", timeout: 2)
        let send = app.descendants(matching: .any).matching(identifier: "settings.about-send-diagnostics").firstMatch
        for _ in 0..<8 where !send.exists { page?.scroll(byDeltaX: 0, deltaY: -400) }
        if find("diagnostics.preview") != nil {
            settle(1.0)
            shot("01", "发送诊断：先看报告", base: settings)
        } else {
            missing("01", "发送诊断：先看报告", "没有打开发送诊断")
        }
        escape()
        finish()
    }

    /// Notices: iCloud full on the Sharing rows, a save that failed, and
    /// leaving the share with changes not sent yet and no connection.
    func test11Notices() {
        begin("11", "提示", arguments: ["-MomentsUITestStorageFull"])
        if let settings = openSettings() {
            showSettingsTab(.sharing)
            settle(0.7)
            shot("01", "设置：iCloud 空间已满", base: settings)
            app.typeKey("w", modifierFlags: .command)
            settle(0.5)
        }
        app.terminate()

        launch(["-MomentsUITestFailSaveIn", "EditableTripTitle.swift"])
        find("sidebar.library")?.click()
        if let title = findPrefix("trip.title.", timeout: 20) {
            let tripID = String(title.identifier.dropFirst("trip.title.".count))
            title.doubleClick()
            if let field = find("trip.rename.\(tripID)") {
                field.typeKey("a", modifierFlags: .command)
                field.typeText("Synthetic unsaved title\r")
                if find("save.problem", timeout: 20) != nil {
                    settle(0.5)
                    shot("02", "没保存上的提示")
                } else {
                    missing("02", "没保存上的提示", "保存失败没有提示")
                }
            } else {
                missing("02", "没保存上的提示", "双击篇章名不能改名")
            }
        } else {
            missing("02", "没保存上的提示", "「时刻」里没有篇章名")
        }
        app.terminate()

        // The partner's page with 3 changes not sent yet, and no connection.
        launch(["-MomentsUITestLeaveOffline"])
        app.typeKey(",", modifierFlags: .command)
        if find("settings.page", timeout: 20) != nil, showSettingsTab(.sharing), let leave = find("sharing.leave", timeout: 6) {
            let settings: XCUIElement = app.windows.containing(.any, identifier: "settings.page").firstMatch
            press(leave)
            let alertTypes: [UInt] = [XCUIElement.ElementType.dialog.rawValue, XCUIElement.ElementType.sheet.rawValue]
            let question: XCUIElement = app.descendants(matching: .any).matching(NSPredicate(format: "elementType IN %@", alertTypes)).firstMatch
            if question.waitForExistence(timeout: timeout) {
                settle(0.6)
                shot("03", "退出共享：还有改动没发出去", base: settings)
                // The first button: "Sync first, then leave".
                app.typeKey(.return, modifierFlags: [])
                if find("sharing.exit-problem", timeout: timeout) != nil {
                    settle(0.6)
                    shot("04", "退出共享：要联网", base: settings)
                } else {
                    missing("04", "退出共享：要联网", "先同步再退出后没有说要联网")
                }
            } else {
                missing("03", "退出共享：还有改动没发出去", "按「退出」没有问")
                missing("04", "退出共享：要联网", "按「退出」没有问")
            }
        } else {
            missing("03", "退出共享：还有改动没发出去", "设置里没有她那边的「退出」")
            missing("04", "退出共享：要联网", "设置里没有她那边的「退出」")
        }
        app.terminate()

        launch(["-MomentsUITestLeaveOffline", "-MomentsUITestInvitationCard"])
        app.openSettings()
        if find("settings.page", timeout: 20) != nil, showSettingsTab(.sharing), find("sharing.card.send", timeout: 6) != nil {
            let settings: XCUIElement = app.windows.containing(.any, identifier: "settings.page").firstMatch
            settle(0.6)
            shot("13", "共享：邀请卡片", base: settings)
            find("sharing.card.style.receipt")?.click()
            settle(0.6)
            if find("sharing.card.style.receipt")?.isSelected == true {
                shot("14", "共享：换一张邀请卡片", base: settings)
            } else {
                missing("14", "共享：换一张邀请卡片", "点小票那张没有选中")
            }
        } else {
            missing("13", "共享：邀请卡片", "设置里没有打开邀请卡片")
            missing("14", "共享：换一张邀请卡片", "设置里没有打开邀请卡片")
        }
        app.terminate()

        // The Sharing section when the zone holds a newer sync format.
        launch(["-MomentsUITestNeedsUpdate"])
        app.openSettings()
        if find("settings.page", timeout: 20) != nil, showSettingsTab(.sharing), find("sharing.needs-update", timeout: 6) != nil {
            let settings: XCUIElement = app.windows.containing(.any, identifier: "settings.page").firstMatch
            settle(0.6)
            shot("05", "设置：要更新才能同步", base: settings)
        } else {
            missing("05", "设置：要更新才能同步", "设置里没有提示要更新才能同步")
        }
        app.terminate()

        // A sync problem in the app's own words: one that passes by itself
        // has a clock and nothing to press, one the person sees to has Send
        // Diagnostics beside it.
        if let settings = settingsWithSyncTrouble("offline") {
            shot("06", "同步：没联网", base: settings)
        } else {
            missing("06", "同步：没联网", "设置里没有同步出错的那一行")
        }
        app.terminate()
        if let settings = settingsWithSyncTrouble("signedOut") {
            shot("07", "同步：这台 Mac 退出了 iCloud", base: settings)
        } else {
            missing("07", "同步：这台 Mac 退出了 iCloud", "设置里没有同步出错的那一行")
        }
        app.terminate()
        // The lines the mock-up did not draw.
        if let settings = settingsWithSyncTrouble("busy") {
            shot("08", "同步：iCloud 太忙", base: settings)
        } else {
            missing("08", "同步：iCloud 太忙", "设置里没有同步出错的那一行")
        }
        app.terminate()
        if let settings = settingsWithSyncTrouble("notSavedHere") {
            shot("09", "同步：有些改动没能存进这台 Mac", base: settings)
        } else {
            missing("09", "同步：有些改动没能存进这台 Mac", "设置里没有同步出错的那一行")
        }
        app.terminate()
        if let settings = settingsWithSyncTrouble("other") {
            shot("10", "同步：出了别的问题", base: settings)
        } else {
            missing("10", "同步：出了别的问题", "设置里没有同步出错的那一行")
        }
        app.terminate()

        // Review item 10: signed out (updated explanation + Check Again), and
        // couldn't check the iCloud account offline (says why, no spinner).
        if let settings = settingsWithAccountProblem("signedOut") {
            shot("11", "共享：先登录 iCloud", base: settings)
        } else {
            missing("11", "共享：先登录 iCloud", "设置里没有没登录 iCloud 的那一行")
        }
        app.terminate()
        if let settings = settingsWithAccountProblem("offline") {
            shot("12", "共享：没能确认 iCloud 账号·没联网", base: settings)
        } else {
            missing("12", "共享：没能确认 iCloud 账号·没联网", "设置里没有没能确认 iCloud 账号的那一行")
        }
        app.terminate()
        if let settings = settingsWithAccountProblem("anothersLibrary") {
            shot("15", "共享：Apple 账号已更换", base: settings)
        } else {
            missing("15", "共享：Apple 账号已更换", "设置里没有 Apple 账号已更换的那一行")
        }
        finish()
    }

    /// Starts Moments with the Sharing page as if checking the iCloud account
    /// gave `problem` (`-MomentsUITestAccountProblem`), and opens Settings on
    /// it; nil when Settings did not open or the account row did not appear.
    private func settingsWithAccountProblem(_ problem: String) -> XCUIElement? {
        launch(["-MomentsUITestAccountProblem", problem])
        guard find("sidebar.library", timeout: 20) != nil else { return nil }
        app.openSettings()
        guard find("settings.page", timeout: 20) != nil, showSettingsTab(.sharing), find("settings.sharing-account", timeout: 10) != nil else { return nil }
        settle(1.5)
        return app.windows.containing(.any, identifier: "settings.page").firstMatch
    }

    /// Starts Moments with the Sharing page as if syncing had run into
    /// `trouble` (`-MomentsUITestSyncTrouble`), and opens Settings on it;
    /// nil when Settings did not open or its Sync row shows no problem.
    private func settingsWithSyncTrouble(_ trouble: String) -> XCUIElement? {
        launch(["-MomentsUITestSyncTrouble", trouble])
        guard find("sidebar.library", timeout: 20) != nil else { return nil }
        app.openSettings()
        guard find("settings.page", timeout: 20) != nil, showSettingsTab(.sharing), find("sharing.sync-trouble", timeout: 10) != nil else { return nil }
        settle(1.5)
        return app.windows.containing(.any, identifier: "settings.page").firstMatch
    }

    /// The first launch: an empty Library, Chapters and map. The test Mac
    /// keeps "first launch completed" from earlier runs, so the launch says
    /// it is not, as on a new person's Mac: the Library then shows its
    /// first-launch page, not the plain empty state.
    func test12Empty() {
        let store = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-tour-empty-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: store) }
        begin("12", "空的时候", arguments: ["-MomentsUITestStoreDirectory", store.path, "-moments.library.firstLaunchCompleted", "NO"])
        if find("library.firstLaunch", timeout: 20) != nil {
            settle(0.8)
            shot("01", "时刻：第一次打开")
        } else {
            missing("01", "时刻：第一次打开", "第一次打开没有出现「把照片带进 Moments」")
        }
        if let trips = find("sidebar.trips") {
            trips.click()
            settle(2.0)
            shot("02", "篇章：还没有篇章")
        } else {
            missing("02", "篇章：还没有篇章", "没有「篇章」")
        }
        // A library kept in a folder has a backup folder too, so "Restore
        // from Backup…" opens here; there is no backup yet.
        app.typeKey(",", modifierFlags: .command)
        if find("settings.page", timeout: 20) != nil, showSettingsTab(.backupAbout), let restore = find("settings.backup-restore", timeout: 6), restore.isEnabled {
            let settings: XCUIElement = app.windows.containing(.any, identifier: "settings.page").firstMatch
            restore.click()
            if find("backup.restore-sheet") != nil {
                settle(0.6)
                shot("03", "从备份恢复（还没有备份）", base: settings)
            } else {
                missing("03", "从备份恢复（还没有备份）", "没有打开恢复")
            }
            if let done = find("backup.done", timeout: 3) { done.click() } else { escape() }
            waitForNoSheet()
        } else {
            missing("03", "从备份恢复（还没有备份）", "设置里的「从备份恢复」按不了")
        }
        // Photos, but only daily life: no chapter yet.
        app.terminate()
        let daily = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-tour-daily-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: daily, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: daily) }
        launch(["-MomentsUITestStoreDirectory", daily.path, "-MomentsUITestStressCount", "40", "-MomentsUITestStressNoTrip"])
        if let trips = find("sidebar.trips") {
            trips.click()
            if find("trips.empty.everyday", timeout: 20) != nil {
                settle(0.8)
                shot("04", "篇章：只有日常照片")
            } else {
                missing("04", "篇章：只有日常照片", "只有日常照片时篇章页什么都没说")
            }
        } else {
            missing("04", "篇章：只有日常照片", "没有「篇章」")
        }
        finish()
    }

    /// A library Moments can't open (a newer version made it): the window
    /// says so and offers a backup, and Settings still has Backup while
    /// Sharing says the library isn't open. No library opens; the throwaway
    /// folder stands in for its folder.
    func test13LibraryUnopened() {
        let store = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-tour-unopened-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: store) }
        begin("13", "资料库打不开", arguments: ["-MomentsUITestStoreDirectory", store.path, "-MomentsUITestOpenProblem", "newer"])
        if find("store-unavailable", timeout: 20) != nil {
            settle(0.6)
            shot("01", "打不开：新版本建的")
        } else {
            missing("01", "打不开：新版本建的", "没有打不开时的页面")
        }
        if let restore = find("store-unavailable.restore", timeout: 6), restore.isEnabled {
            restore.click()
            if find("backup.restore-sheet") != nil {
                settle(0.6)
                shot("02", "打不开：从备份恢复")
            } else {
                missing("02", "打不开：从备份恢复", "没有打开恢复")
            }
            if let done = find("backup.done", timeout: 3) { done.click() } else { escape() }
            waitForNoSheet()
        } else {
            missing("02", "打不开：从备份恢复", "「从备份恢复」按不了")
        }
        app.typeKey(",", modifierFlags: .command)
        if find("settings.page", timeout: 20) != nil, showSettingsTab(.sharing), find("settings.sharing-no-library", timeout: 6) != nil {
            let settings: XCUIElement = app.windows.containing(.any, identifier: "settings.page").firstMatch
            settle(0.8)
            shot("03", "设置：资料库没打开", base: settings)
        } else {
            missing("03", "设置：资料库没打开", "设置里没有「资料库没打开」")
        }
        // A library that could not be read was set aside for a new, empty
        // one: the notice says where it went and leads to a backup.
        app.terminate()
        launch(["-MomentsUITestStoreDirectory", store.path, "-MomentsUITestLibrarySetAside"])
        let alertTypes: [UInt] = [XCUIElement.ElementType.dialog.rawValue, XCUIElement.ElementType.sheet.rawValue]
        let notice: XCUIElement = app.descendants(matching: .any).matching(NSPredicate(format: "elementType IN %@", alertTypes)).firstMatch
        if notice.waitForExistence(timeout: 20) {
            settle(0.6)
            shot("04", "资料库另存后：提示")
        } else {
            missing("04", "资料库另存后：提示", "没有另存后的提示")
        }
        finish()
    }

    /// Importing from Apple Photos, last: it asks for Photos access, and the
    /// system's prompt covers everything after it.
    func test14PhotosImport() {
        begin("14", "从「照片」App 导入", arguments: [])
        guard find("sidebar.library") != nil else { return finish() }
        app.typeKey("p", modifierFlags: [.command, .shift])
        if app.sheets.firstMatch.waitForExistence(timeout: timeout) {
            settle(1.5)
            shot("01", "从「照片」App 导入")
        } else {
            missing("01", "从「照片」App 导入", "⇧⌘P 没有打开")
        }
        declinePhotosAccess()
        escape()
        finish()
    }

    /// Automatic cross-language translation across Moments grid, large viewer
    /// (translated footnote, context menu, toggled original, earlier versions),
    /// chapter reading page, and Settings › Language switch.
    func test15Translation() {
        begin("15", "跨语言自动翻译", arguments: ["-MomentsUITestTranslation"])
        guard firstPhoto() != nil else { return finish() }
        settle(1.0)
        shot("01", "时刻网格：2 行纯译文无按钮")

        if let photo = findPrefix("library.photo.") {
            photo.doubleClick()
            if find("viewer") != nil {
                settle(1.0)
                shot("02", "大图侧栏与留言：译文注脚")

                if let partnerText = find("library.memory.other.translation-sample-partner-0.text", timeout: 4) {
                    partnerText.rightClick()
                    settle(0.6)
                    shot("03", "大图侧栏：右键精译菜单")
                    escape()
                    settle(0.4)
                } else {
                    missing("03", "大图侧栏：右键精译菜单", "大图里没有对方回忆")
                }

                if let toggle = find("library.memory.other.translation-sample-partner-0.toggle", timeout: 4) {
                    toggle.click()
                    settle(0.5)
                    shot("04", "大图侧栏：切回德语原文")
                    toggle.click()
                    settle(0.4)
                } else {
                    missing("04", "大图侧栏：切回德语原文", "没有译文切换注脚")
                }

                if let historyBtn = find("library.memory.history.translation-sample-partner-0", timeout: 4) {
                    historyBtn.click()
                    settle(0.6)
                    shot("05", "大图侧栏：以前的版本译文")
                    escape()
                    settle(0.4)
                } else {
                    missing("05", "大图侧栏：以前的版本译文", "没有以前的版本按钮")
                }

                escape()
                settle(0.5)
            } else {
                missing("02", "大图侧栏与留言：译文注脚", "双击没有打开大图")
            }
        } else {
            missing("02", "大图侧栏与留言：译文注脚", "没有照片可开")
        }

        if let chapters = find("sidebar.trips", timeout: 4) {
            chapters.click()
            settle(0.8)
            if let card = find("trips.card.journeyB", timeout: 5) {
                card.click()
                settle(1.0)
                shot("06", "篇章阅读页：标题与回忆译文")
            } else {
                missing("06", "篇章阅读页：标题与回忆译文", "没有找到示例篇章")
            }
        } else {
            missing("06", "篇章阅读页：标题与回忆译文", "侧栏没有篇章")
        }

        if let settings = openSettings() {
            settle(0.8)
            shot("07", "设置：语言区自动翻译开关", base: settings)
        } else {
            missing("07", "设置：语言区自动翻译开关", "没有打开设置")
        }
        finish()
    }

    /// Mac light daily feed inside Recent (S6-Mac) and small groups sheet.
    func test16MacDailyFeed() {
        begin("16", "日常流", arguments: ["-MomentsDailyCircles", "YES", "-MomentsUITestTranslation", "-MomentsUITestMacDailyFeed"])
        guard find("recent.daily", timeout: 20) != nil else {
            missing("01", "最近页：日常流与译文注脚", "没有显示日常流")
            return finish()
        }
        settle(1.0)
        shot("01", "最近页：日常流与译文注脚")

        if let groups = find("recent.daily.manageGroups", timeout: 4) {
            groups.click()
            if find("daily.groups.sheet", timeout: 4) != nil {
                settle(0.6)
                shot("02", "小群管理弹窗")
                if let done = find("daily.groups.done", timeout: 3) {
                    done.click()
                } else {
                    escape()
                }
                waitForNoSheet()
            } else {
                missing("02", "小群管理弹窗", "点小群没有打开弹窗")
            }
        } else {
            missing("02", "小群管理弹窗", "没有找到小群按钮")
        }

        let promote = app.scrollRecent(to: "recent.daily.promote.demo-daily-own-1")
        if promote.exists {
            promote.click()
            if find("daily.promote.sheet", timeout: 4) != nil {
                settle(0.6)
                shot("03", "收进篇章暖纸弹窗")
                if let cancel = find("daily.promote.cancel", timeout: 3) {
                    cancel.click()
                } else {
                    escape()
                }
                waitForNoSheet()
            } else {
                missing("03", "收进篇章暖纸弹窗", "点收进篇章没有打开弹窗")
            }
        } else {
            missing("03", "收进篇章暖纸弹窗", "没有找到本人日常收进篇章按钮")
        }
        finish()
    }

    /// Mac voice memories (V14-6a): partner plum strip + own terracotta strip,
    /// inline recorder bar, delete confirmation dialog, and 900×600 small window.
    func test17VoiceMemories() {
        begin("17", "语音回忆", arguments: ["-MomentsVoiceMemories", "YES", "-MomentsUITestVoiceSeed", "-MomentsUITestStartSmall"])
        app.openMomentsLibrary(timeout: 20)
        guard let photo = find("library.photo.D0021", timeout: 12) else {
            missing("01", "信息栏对方梅子紫与本人赤陶语音回忆", "没有找到示例照片 D0021")
            return finish()
        }
        settle(0.6)
        shot("04", "900×600 小窗网格波形小标")
        photo.doubleClick()
        guard find("viewer", timeout: 10) != nil else {
            missing("01", "信息栏对方梅子紫与本人赤陶语音回忆", "双击照片没有打开大图")
            return finish()
        }
        if find("library.memory.D0021", timeout: 3) == nil {
            app.typeKey("i", modifierFlags: .command)
        }
        guard find("voice.strip.v14-seed-own", timeout: 8) != nil else {
            missing("01", "信息栏对方梅子紫与本人赤陶语音回忆", "信息栏没有出现本人语音条")
            return finish()
        }
        if let infoScroll = app.scrollViews.allElementsBoundByIndex.max(by: { $0.frame.minX < $1.frame.minX }) {
            infoScroll.scroll(byDeltaX: 0, deltaY: -360)
        }
        settle(0.6)
        shot("01", "信息栏对方梅子紫与本人赤陶语音回忆")

        if let mic = find("voice.mic.D0021", timeout: 4) {
            mic.click()
            if find("voice.recorder.bar", timeout: 4) != nil {
                settle(0.5)
                shot("02", "信息栏行内录音条")
                find("voice.recorder.cancel", timeout: 3)?.click()
                let discard = app.descendants(matching: .button).matching(NSPredicate(format: "identifier == 'voice.recorder.discardConfirm' OR title == '放弃录音' OR title == 'Discard recording' OR title == 'Aufnahme verwerfen'")).firstMatch
                if discard.waitForExistence(timeout: 2) {
                    discard.click()
                }
                settle(0.4)
            } else {
                missing("02", "信息栏行内录音条", "点麦克风按钮没有展开行内录音条")
            }
        } else {
            missing("02", "信息栏行内录音条", "没有找到麦克风按钮")
        }

        if let infoScroll = app.scrollViews.allElementsBoundByIndex.max(by: { $0.frame.minX < $1.frame.minX }) {
            infoScroll.scroll(byDeltaX: 0, deltaY: -360)
            settle(0.4)
        }
        if let more = find("voice.strip.v14-seed-own.more", timeout: 4) {
            more.click()
            let deleteItem = app.menuItems.matching(NSPredicate(format: "identifier == 'voice.strip.v14-seed-own.menu.delete' OR title == '删除语音回忆' OR title == 'Delete voice memory' OR title == 'Spracherinnerung löschen'")).firstMatch
            if deleteItem.waitForExistence(timeout: 4) {
                deleteItem.click()
                settle(0.5)
                shot("03", "删除语音回忆确认框")
                escape()
                settle(0.4)
            } else {
                missing("03", "删除语音回忆确认框", "更多菜单没有出现删除项")
            }
        } else {
            missing("03", "删除语音回忆确认框", "没有找到本人语音条更多按钮")
        }
        finish()
    }

    /// Partner's private chapter name sheet and grey real-name line (PS-6-Mac).
    func test18PartnerPrivateChapterName() {
        begin("18", "对方只给自己改名", arguments: ["-MomentsUITestPartnerSharedChapter", "journeyA", "-moments.people.partnerName", "Lin"])
        guard let trips = find("sidebar.trips", timeout: 15) else {
            missing("01", "对方只给自己改名弹窗", "没有找到篇章侧栏入口")
            return finish()
        }
        trips.click()
        guard let card = find("trips.card.journeyA", timeout: 25) else {
            missing("01", "对方只给自己改名弹窗", "没有找到收到的共享篇章卡片")
            return finish()
        }
        card.rightClick()
        let renameItem = app.menuItems[localized("Rename for me…")].firstMatch
        if renameItem.waitForExistence(timeout: 6) {
            renameItem.click()
            if find("privateChapterName.sheet", timeout: 6) != nil {
                settle(0.5)
                shot("01", "对方只给自己改名弹窗")
                if let field = find("privateChapterName.field", timeout: 3),
                   let save = find("privateChapterName.save", timeout: 3) {
                    field.click()
                    field.typeKey("a", modifierFlags: .command)
                    field.typeText("Autumn Escape")
                    save.click()
                    waitForNoSheet()
                    settle(0.6)
                    shot("02", "篇章卡显示私人备注名与灰字真名")
                } else {
                    escape()
                    waitForNoSheet()
                    missing("02", "篇章卡显示私人备注名与灰字真名", "弹窗缺少输入框或保存按钮")
                }
            } else {
                missing("01", "对方只给自己改名弹窗", "点菜单项没有打开改名弹窗")
            }
        } else {
            missing("01", "对方只给自己改名弹窗", "右键菜单没有出现只给自己改名项")
        }
        finish()
    }

    /// A line written on a notification that was not sent, with each reason.
    func test19UnsentReply() {
        begin("19", "没发出去的回复", arguments: ["-MomentsUITestUnsentReply", "targetGone"])
        shootUnsentReply("01", "没发出去：原来那条不在了")
        app.terminate()
        launch(["-MomentsUITestUnsentReply", "notSaved"])
        shootUnsentReply("02", "没发出去：没能存进来")
        finish()
    }

    private func shootUnsentReply(_ id: String, _ title: String) {
        guard find("unsentReply.words", timeout: 20) != nil else { return missing(id, title, "面板没有打开") }
        settle(0.6)
        shot(id, title)
    }

    /// The system asks for Photos access over the sheet. Left open, the
    /// question stays on screen over the next language's first shots, so
    /// the tour says no (the workflow also closes it between languages).
    private func declinePhotosAccess() {
        let center = XCUIApplication(bundleIdentifier: "com.apple.UserNotificationCenter")
        let labels: [String] = ["Don’t Allow", "Don't Allow", "不允许"]
        let deny: XCUIElement = center.buttons.matching(NSPredicate(format: "label IN %@", labels)).firstMatch
        if deny.waitForExistence(timeout: 4) {
            deny.click()
            settle(0.5)
        } else {
            print("TOUR-NOTE no Photos access question to answer")
        }
    }

    // MARK: Recording

    private var language: String {
        let asked = ProcessInfo.processInfo.environment["MOMENTS_TOUR_LANGUAGE"] ?? ""
        return asked.isEmpty ? "en" : asked
    }

    /// The slideshow's own music: menu, list, removal, a song that cannot come in.
    func test20SlideshowOwnMusic() {
        begin("20", "篇章放映：自己的音乐", arguments: ["-MomentsUITestSharedChapter", "journeyA", "-MomentsUITestSlideshowSongs", "-MomentsUITestSlideshowMusicFails"])
        find("sidebar.trips")?.click()
        find("trips.card.journeyA", timeout: 20)?.click()
        find("trips.slideshow")?.click()
        guard let music = control("slideshow.music") else {
            missing("01", "音乐菜单", "没有打开放映")
            missing("02", "我的音乐", "没有打开放映")
            missing("03", "移除前确认", "没有打开放映")
            missing("04", "这首歌没能导入", "没有打开放映")
            missing("05", "正在导入", "没有打开放映")
            return finish()
        }
        let window: XCUIElement = app.windows.matching(identifier: "slideshow.window").firstMatch
        let base: XCUIElement? = window.exists ? window : nil
        control("slideshow.playPause")?.click()
        music.click()
        if app.menuItems["slideshow.music.import"].firstMatch.waitForExistence(timeout: timeout) {
            settle(0.3)
            shot("01", "音乐菜单", base: base)
        } else {
            missing("01", "音乐菜单", "点音乐没有出菜单")
        }
        escape()
        if openMenuItem(music, identifier: "slideshow.music.manage", title: "Manage My Music…"), let menu = control("slideshow.songs.menu") {
            settle(0.6)
            shot("02", "我的音乐", base: base)
            if openMenuItem(menu, identifier: "slideshow.songs.remove", title: "Remove") {
                settle(0.8)
                shot("03", "移除前确认", base: base)
                escape()
            } else {
                missing("03", "移除前确认", "「···」里没有「移除」")
            }
            control("slideshow.songs.done", timeout: 3)?.click()
            waitForNoSheet()
        } else {
            missing("02", "我的音乐", "菜单里没有「管理我的音乐」")
            missing("03", "移除前确认", "菜单里没有「管理我的音乐」")
        }
        if openMenuItem(music, identifier: "slideshow.music.import", title: "Import Music…") {
            settle(0.8)
            shot("05", "正在导入", base: base)
            if app.sheets.firstMatch.waitForExistence(timeout: timeout) {
                settle(0.8)
                shot("04", "这首歌没能导入", base: base)
                escape()
            } else {
                missing("04", "这首歌没能导入", "没有出提示")
            }
        } else {
            missing("04", "这首歌没能导入", "菜单里没有「导入音乐」")
            missing("05", "正在导入", "菜单里没有「导入音乐」")
        }
        finish()
    }

    /// Chapters with friends, on made-up chapters: the list and the join page.
    func test21FriendChapters() {
        begin("21", "和朋友的篇章", arguments: ["-MomentsFriendDemo", "empty"])
        friendShelf("01", "和朋友的篇章（还没有）", when: "friends.none")
        if let join = control("friends.join") {
            join.click()
            settle(0.6)
            shot("02", "用链接加入")
        } else {
            missing("02", "用链接加入", "右上角没有「用链接加入…」")
        }
        for (id, title, state, wait) in [
            ("03", "和朋友的篇章（有一个）", "list", "friends.card"), ("04", "申请之后", "asked", "friends.asked"),
            ("05", "没有读完", "incomplete", "friends.incomplete"),
        ] {
            app.terminate()
            launch(["-MomentsFriendDemo", state])
            friendShelf(id, title, when: wait)
        }
        app.terminate()
        launch(["-MomentsFriendDemo", "empty", "-MomentsFriendDemoLink", "https://www.icloud.com/share/demo-yes"])
        if find("friends.join.before", timeout: 20) != nil {
            settle(0.6)
            shot("06", "加入之前")
        } else {
            missing("06", "加入之前", "打开已同意的链接后没有出现说明")
        }
        app.terminate()
        launch(["-MomentsFriendDemo", "oldSystem"])
        find("sidebar.trips")?.click()
        if let shelf = find("trips.shelf", timeout: 20) {
            for _ in 0 ..< 12 where find("friends.join.needsNewerSystem", timeout: 0.5) == nil { shelf.scroll(byDeltaX: 0, deltaY: -600) }
        }
        if find("friends.join.needsNewerSystem") != nil {
            settle(0.6)
            shot("39", "macOS 15 不能用链接加入")
        } else {
            missing("39", "macOS 15 不能用链接加入", "没有写要 macOS 26")
        }
        startChapterWithFriends()
        readChapterWithFriends()
        finish()
    }

    /// One chapter and one photo of it.
    private func readChapterWithFriends() {
        openRead("whole")
        if find("friends.read.range", timeout: 20) != nil {
            settle(1)
            shot("15", "打开朋友的篇章")
            control("friends.read.photo", timeout: 5)?.click()
        } else {
            missing("15", "打开朋友的篇章", "点了卡片没有打开篇章")
        }
        if find("friends.photo.close", timeout: 10) != nil {
            settle(1)
            shot("16", "看一张照片")
        } else {
            missing("16", "看一张照片", "点了照片没有打开")
        }
        openRead("missing")
        if find("friends.read.note", timeout: 20) != nil {
            settle(1)
            shot("17", "朋友的篇章没读完")
        } else {
            missing("17", "朋友的篇章没读完", "没有写可能不全")
        }
        openRead("closed")
        if app.buttons[language == "zh-Hans" ? "好" : "OK"].firstMatch.waitForExistence(timeout: 20) {
            settle(0.6)
            shot("18", "朋友的篇章打不开了")
        } else {
            missing("18", "朋友的篇章打不开了", "篇章关了以后没有说明")
        }
        writeInChapterWithFriends()
    }

    /// Writing in it, and taking out one's own photo.
    private func writeInChapterWithFriends() {
        openRead("whole")
        control("friends.write.chapter", timeout: 20)?.click()
        if let field = find("friends.write.field", timeout: 10) {
            field.typeText("Red wherever we walked.")
            settle(0.6)
            shot("19", "在朋友的篇章里写几句")
        } else {
            missing("19", "在朋友的篇章里写几句", "点了「写几句…」没有出现格子")
        }
        openRead("changed")
        downInChapter(to: "friends.words.edit")
        control("friends.words.edit", timeout: 5)?.click()
        find("friends.write.field", timeout: 10)?.typeText(" Really.")
        settle(0.6)
        shot("20", "改自己的字")
        control("friends.write.send", timeout: 5)?.click()
        if find("friends.compare.useMine", timeout: 10) != nil {
            settle(0.6)
            shot("21", "同一段字在别处改过")
        } else {
            missing("21", "同一段字在别处改过", "没有让人选用哪个")
        }
        openRead("offline")
        control("friends.write.chapter", timeout: 20)?.click()
        find("friends.write.field", timeout: 10)?.typeText("Red wherever we walked.")
        control("friends.write.send", timeout: 5)?.click()
        if find("friends.unsent.again", timeout: 10) != nil {
            settle(0.6)
            shot("22", "字没有加进去")
        } else {
            missing("22", "字没有加进去", "没有写没加进去")
        }
        openRead("whole")
        let mine: XCUIElement = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND (label CONTAINS %@ OR label CONTAINS %@)", "friends.read.photo", "15:20", "3:20")
        ).firstMatch
        for _ in 0 ..< 14 where !mine.exists { find("friends.read", timeout: 5)?.scroll(byDeltaX: 0, deltaY: -300) }
        if mine.exists { mine.click() }
        if let remove = control("friends.photo.remove", timeout: 10) {
            settle(0.6)
            shot("23", "自己加的照片")
            remove.click()
            settle(0.6)
            shot("24", "移除照片前")
        } else {
            missing("23", "自己加的照片", "自己的照片右边没有「移除…」")
        }
        openRead("full")
        control("friends.write.chapter", timeout: 20)?.click()
        find("friends.write.field", timeout: 10)?.typeText("Red wherever we walked.")
        control("friends.write.send", timeout: 5)?.click()
        settle(2)
        shot("46", "写字时，开始的人 iCloud 满了")
        addToChapterWithFriends()
    }

    /// Photos of one's own, from the picked ones to what became of them.
    private func addToChapterWithFriends() {
        openRead("whole", more: ["-MomentsFriendAddDemo", "plain"])
        control("friends.add", timeout: 20)?.click()
        if find("friends.add.send", timeout: 20) != nil {
            settle(0.6)
            shot("25", "加照片前")
        } else {
            missing("25", "加照片前", "点了「加照片…」没有出现选中的照片")
        }
        openRead("whole", more: ["-MomentsFriendAddDemo", "slow"])
        control("friends.add", timeout: 20)?.click()
        if find("friends.add.preparing", timeout: 10) != nil {
            settle(0.6)
            shot("26", "加照片：正在准备")
        } else {
            missing("26", "加照片：正在准备", "没有写正在准备")
        }
        openRead("full", more: ["-MomentsFriendAddDemo", "plain"])
        control("friends.add", timeout: 20)?.click()
        control("friends.add.send", timeout: 20)?.click()
        if find("friends.add.trouble", timeout: 20) != nil {
            settle(0.6)
            shot("27", "照片没有加进去，iCloud 满了")
        } else {
            missing("27", "照片没有加进去，iCloud 满了", "没有写空间满了")
        }
        openRead("lost", more: ["-MomentsFriendAddDemo", "plain"])
        control("friends.add", timeout: 20)?.click()
        control("friends.add.send", timeout: 20)?.click()
        control("friends.add.notNow", timeout: 20)?.click()
        if find("friends.interrupted", timeout: 20) != nil {
            settle(0.6)
            shot("28", "不知道照片有没有加进去")
        } else {
            missing("28", "不知道照片有没有加进去", "篇章里没有写不确定的照片")
        }
        peopleOfChapterWithFriends()
    }

    /// Who asks and who is in, in the chapter that I started.
    private func peopleOfChapterWithFriends() {
        openRead("whole", list: "asks")
        control("friends.people", timeout: 20)?.click()
        if find("friends.people.asker", timeout: 20) != nil {
            settle(0.6)
            shot("29", "有人想加入")
        } else {
            missing("29", "有人想加入", "没有写谁想加入")
        }
        control("friends.people.remove", timeout: 10)?.click()
        if app.sheets.firstMatch.waitForExistence(timeout: 10) {
            settle(0.6)
            shot("30", "移出一个人前")
        } else {
            missing("30", "移出一个人前", "点了「移出…」没有问")
        }
        openRead("whole", more: ["-MomentsFriendPeopleDemo", "gone"], list: "asks")
        if find("friends.people.card", timeout: 20) != nil {
            settle(0.6)
            shot("31", "名单里少了人")
        } else {
            missing("31", "名单里少了人", "篇章上面没有这张卡片")
        }
        endOfChapterWithFriends()
    }

    /// Stopping the chapter that I started, and leaving somebody else's.
    private func endOfChapterWithFriends() {
        openRead("whole", more: ["-MomentsFriendEndDemo", "stopLost"], list: "asks")
        control("friends.people", timeout: 20)?.click()
        control("friends.people.stop", timeout: 20)?.click()
        if app.sheets.firstMatch.waitForExistence(timeout: 10) {
            settle(0.6)
            shot("32", "停止共享前")
            // By its name: in German the buttons stand in another order.
            let stop: String = ["zh-Hans": "停止共享", "de": "Nicht mehr teilen"][language] ?? "Stop sharing"
            app.sheets.buttons[stop].firstMatch.click()
        } else {
            missing("32", "停止共享前", "点了「停止共享…」没有问")
        }
        if find("friends.stop.card", timeout: 20) != nil {
            settle(0.6)
            shot("33", "不确定共享停止了没有")
        } else {
            missing("33", "不确定共享停止了没有", "篇章上面没有这张卡片")
        }
        openRead("whole")
        control("friends.people", timeout: 20)?.click()
        control("friends.people.leave", timeout: 20)?.click()
        if find("friends.stay.leave", timeout: 20) != nil {
            settle(0.6)
            shot("34", "退出前")
        } else {
            missing("34", "退出前", "点了「退出」没有问")
        }
        openRead("whole", more: ["-MomentsFriendWordsDemo", "some"])
        control("friends.people", timeout: 20)?.click()
        control("friends.mine.open", timeout: 20)?.click()
        if find("friends.mine.footnote", timeout: 20) != nil {
            settle(0.6)
            shot("35", "我写过的字")
        } else {
            missing("35", "我写过的字", "没有打开")
        }
        bringToChapterWithFriends()
    }

    /// Words and photos from a chapter of one's own.
    private func bringToChapterWithFriends() {
        openRead("whole", more: ["-MomentsFriendBringDemo", "plain"])
        control("friends.bring", timeout: 20)?.click()
        if find("friends.bring.chapter", timeout: 20) != nil {
            settle(0.6)
            shot("36", "从我的篇章里带：选篇章")
        } else {
            missing("36", "从我的篇章里带：选篇章", "没有列出自己的篇章")
        }
        control("friends.bring.chapter", timeout: 5)?.click()
        if find("friends.bring.choose", timeout: 20) != nil {
            settle(1)
            shot("37", "从我的篇章里带：看一遍")
        } else {
            missing("37", "从我的篇章里带：看一遍", "选了篇章没有出现字和照片")
        }
        control("friends.bring.place", timeout: 5)?.click()
        if find("friends.bring.candidate", timeout: 20) != nil {
            settle(1)
            shot("38", "从我的篇章里带：换一张照片")
        } else {
            missing("38", "从我的篇章里带：换一张照片", "没有篇章里的照片可选")
        }
    }

    private func downInChapter(to identifier: String) {
        for _ in 0 ..< 14 where find(identifier, timeout: 0.5) == nil { find("friends.read", timeout: 5)?.scroll(byDeltaX: 0, deltaY: -300) }
    }

    private func openRead(_ state: String, more: [String] = [], list: String = "list") {
        app.terminate()
        launch(["-MomentsFriendDemo", list, "-MomentsFriendReadDemo", state] + more)
        find("sidebar.trips")?.click()
        if let shelf = find("trips.shelf", timeout: 20) {
            for _ in 0 ..< 12 where find("friends.card", timeout: 0.5) == nil { shelf.scroll(byDeltaX: 0, deltaY: -600) }
        }
        control("friends.card", timeout: 5)?.click()
    }

    /// "Share with friends…" on a sample chapter, page after page.
    private func startChapterWithFriends() {
        openStart("plain")
        if find("friends.start", timeout: 20) != nil {
            settle(0.6)
            shot("07", "和朋友共享：入口")
        } else {
            missing("07", "和朋友共享：入口", "自己的篇章右上角没有「和朋友共享…」")
        }
        control("friends.start")?.click()
        if find("friends.start.photo", timeout: 20) != nil {
            settle(1)
            shot("08", "和朋友共享：挑照片和字")
        } else {
            missing("08", "和朋友共享：挑照片和字", "点了「和朋友共享…」没有出现照片")
        }
        control("friends.start.next")?.click()
        if find("friends.start.name", timeout: 20) != nil {
            settle(0.6)
            shot("10", "和朋友共享：朋友会看到什么")
        } else {
            missing("10", "和朋友共享：朋友会看到什么", "点「下一步」没有出现名字")
        }
        control("friends.start.create")?.click()
        if find("friends.start.link", timeout: 20) != nil {
            settle(0.6)
            shot("11", "和朋友共享：篇章做好了")
        } else {
            missing("11", "和朋友共享：篇章做好了", "没有出现链接")
        }
        // A chapter of its own state: the others show no such line.
        openStart("leftOut")
        control("friends.start")?.click()
        if let link = control("friends.start.omissions", timeout: 20) {
            link.click()
            settle(0.6)
            shot("09", "和朋友共享：没带进来的")
        } else {
            missing("09", "和朋友共享：没带进来的", "加了一段视频，也没有「看看哪些没带进来…」")
        }
        openStart("asks")
        control("friends.start")?.click()
        settle(1)
        shot("12", "和朋友共享：这里的字都是你写的吗")
        openStart("slow")
        control("friends.start")?.click()
        control("friends.start.next", timeout: 20)?.click()
        if find("friends.start.preparing", timeout: 20) != nil {
            settle(0.6)
            shot("13", "和朋友共享：正在准备照片")
        } else {
            missing("13", "和朋友共享：正在准备照片", "点「下一步」没有出现进度")
        }
        openStart("unknown")
        control("friends.start")?.click()
        control("friends.start.next", timeout: 20)?.click()
        control("friends.start.create", timeout: 20)?.click()
        if find("friends.start.trouble", timeout: 20) != nil {
            settle(0.6)
            shot("14", "和朋友共享：不知道有没有加进去")
        } else {
            missing("14", "和朋友共享：不知道有没有加进去", "没有出现说明")
        }
        startChapterWithTrouble()
    }

    /// The states of 29-m1 to m5.
    private func startChapterWithTrouble() {
        openStart("restored")
        control("friends.start")?.click()
        settle(1)
        shot("40", "和朋友共享：从备份恢复以后先问一声")
        openStart("rounds")
        control("friends.start")?.click()
        control("friends.start.next", timeout: 20)?.click()
        if find("friends.start.fact.what", timeout: 20) != nil {
            settle(0.6)
            shot("41", "和朋友共享：一次加不完")
        } else {
            missing("41", "和朋友共享：一次加不完", "点「下一步」没有出现说明")
        }
        control("friends.start.create")?.click()
        if find("friends.start.left", timeout: 20) != nil {
            settle(0.6)
            shot("42", "和朋友共享：做好了，还有照片没加")
        } else {
            missing("42", "和朋友共享：做好了，还有照片没加", "没有写还有几张")
        }
        openStart("full")
        control("friends.start")?.click()
        control("friends.start.next", timeout: 20)?.click()
        control("friends.start.create", timeout: 20)?.click()
        if find("friends.start.fact.reason", timeout: 20) != nil {
            settle(0.6)
            shot("43", "和朋友共享：自己的 iCloud 满了")
        } else {
            missing("43", "和朋友共享：自己的 iCloud 满了", "没有出现说明")
        }
        openStart("missing")
        control("friends.start")?.click()
        control("friends.start.next", timeout: 20)?.click()
        if find("friends.start.fact.failed", timeout: 20) != nil {
            settle(0.6)
            shot("44", "和朋友共享：有照片加载不了")
        } else {
            missing("44", "和朋友共享：有照片加载不了", "没有写几张加载不了")
        }
        app.terminate()
        launch(["-MomentsFriendDemo", "empty", "-MomentsFriendStartDemo", "interrupted"])
        find("sidebar.trips")?.click()
        if let shelf = find("trips.shelf", timeout: 20) {
            for _ in 0 ..< 12 where find("friends.start.unknown", timeout: 0.5) == nil { shelf.scroll(byDeltaX: 0, deltaY: -600) }
        }
        if find("friends.start.unknown") != nil {
            settle(0.6)
            shot("45", "和朋友共享：没做完的两张卡")
        } else {
            missing("45", "和朋友共享：没做完的两张卡", "「和朋友的篇章」下面没有这两张卡")
        }
    }

    private func openStart(_ state: String) {
        app.terminate()
        launch(["-MomentsFriendDemo", "empty", "-MomentsFriendStartDemo", state])
        find("sidebar.trips")?.click()
        control("trips.card.journeyA", timeout: 20)?.click()
    }

    /// The section stands under the own chapters; the shelf builds only what
    /// is near the window.
    private func friendShelf(_ id: String, _ title: String, when identifier: String) {
        find("sidebar.trips")?.click()
        if let shelf = find("trips.shelf", timeout: 20) {
            for _ in 0 ..< 12 where find(identifier, timeout: 0.5) == nil { shelf.scroll(byDeltaX: 0, deltaY: -600) }
        }
        if find(identifier, timeout: 2) != nil {
            settle(0.6)
            shot(id, title)
        } else {
            missing(id, title, "「篇章」下面没有出现「和朋友的篇章」的这个状态")
        }
    }

    private func begin(_ group: String, _ title: String, arguments: [String]) {
        self.group = group
        groupTitle = title
        launch(arguments)
    }

    private func launch(_ arguments: [String]) {
        let locale: String = language == "zh-Hans" ? "zh_CN" : language
        app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-AppleLanguages", "(\(language))", "-AppleLocale", locale] + arguments
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments opened no window")
        // A wide window, as most people use it, so side columns show.
        zoomWindow()
    }

    /// Ends a group: every stop that could not be reached fails it, now that
    /// all the others were taken.
    private func finish() {
        let gone: [String] = shots.filter { $0["status"] == "missing" }.map { "\($0["id"] ?? "") \($0["title"] ?? ""): \($0["note"] ?? "")" }
        finishing = true
        XCTAssertTrue(gone.isEmpty, "The tour could not reach: \(gone.joined(separator: "; "))")
    }

    private func missing(_ id: String, _ title: String, _ reason: String) {
        print("TOUR-MISSING \(language) \(group)-\(id) \(title): \(reason)")
        shots.append(["id": "\(group)-\(id)", "group": groupTitle, "title": title, "status": "missing", "note": reason])
    }

    /// The part of the screen Moments covers: `base` (the main window unless
    /// given) and any sheet, popover, menu or alert open over it.
    private func shot(_ id: String, _ title: String, base: XCUIElement? = nil) {
        app.assertForeground()
        let name = "tour.\(language).\(group)-\(id)"
        let window: XCUIElement = base ?? app.windows.firstMatch
        var area: CGRect = window.frame
        let queries: [XCUIElementQuery] = [app.sheets, app.popovers, app.menus, app.dialogs]
        for query in queries {
            for element in query.allElementsBoundByIndex where element.exists {
                let frame: CGRect = element.frame
                if frame.width > 4 && frame.height > 4 { area = area.union(frame) }
            }
        }
        area = area.insetBy(dx: -6, dy: -6)
        // A tall window (Settings) runs under the Dock: keep to the part of
        // the screen apps use. NSScreen counts from the bottom, XCUITest
        // from the top.
        if let screen = NSScreen.main {
            let visible: CGRect = screen.visibleFrame
            let top: CGRect = CGRect(x: visible.minX, y: screen.frame.maxY - visible.maxY, width: visible.width, height: visible.height)
            let inside: CGRect = area.intersection(top)
            if !inside.isNull, inside.width > 10, inside.height > 10 { area = inside }
        }
        let data: Data? = crop(XCUIScreen.main.screenshot(), to: area)
        let attachment: XCTAttachment
        if let data {
            attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        } else {
            attachment = XCTAttachment(screenshot: window.screenshot())
        }
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        shots.append(["id": "\(group)-\(id)", "group": groupTitle, "title": title, "status": "ok", "name": name])
    }

    private func crop(_ screenshot: XCUIScreenshot, to area: CGRect) -> Data? {
        let image: NSImage = screenshot.image
        let screenWidth: CGFloat = NSScreen.main?.frame.width ?? image.size.width
        guard screenWidth > 0, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale: CGFloat = CGFloat(cgImage.width) / screenWidth
        let wanted = CGRect(x: area.minX * scale, y: area.minY * scale, width: area.width * scale, height: area.height * scale)
        let bounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        let pixels: CGRect = wanted.integral.intersection(bounds)
        guard !pixels.isNull, pixels.width > 10, pixels.height > 10, let part = cgImage.cropping(to: pixels) else { return nil }
        return NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:])
    }

    // MARK: Moving around

    private func find(_ identifier: String, timeout wait: TimeInterval? = nil) -> XCUIElement? {
        app.assertForeground()
        let element: XCUIElement = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        return element.waitForExistence(timeout: wait ?? timeout) ? element : nil
    }

    /// A control by its identifier, never the scroll view around it: SwiftUI
    /// lets a scrolling column answer to its children's identifiers too.
    private func control(_ identifier: String, timeout wait: TimeInterval? = nil) -> XCUIElement? {
        app.assertForeground()
        let notColumn = NSPredicate(format: "identifier == %@ AND elementType != %@", identifier, NSNumber(value: XCUIElement.ElementType.scrollView.rawValue))
        let element: XCUIElement = app.descendants(matching: .any).matching(notColumn).firstMatch
        return element.waitForExistence(timeout: wait ?? timeout) ? element : nil
    }

    /// Clicks a control where it shows. In a scrolling column SwiftUI can
    /// report a control XCUITest thinks is out of view; its own click then
    /// tries to scroll the column, finds no point to scroll at and ends the
    /// whole group. A click at the control's own point does neither.
    private func press(_ element: XCUIElement) {
        let hittable: Bool = element.isHittable
        print("TOUR-FRAME \(element.identifier) \(element.frame) hittable \(hittable)")
        if hittable {
            element.click()
        } else {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        }
    }

    private func findPrefix(_ prefix: String, timeout wait: TimeInterval? = nil) -> XCUIElement? {
        app.assertForeground()
        let element: XCUIElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
            .firstMatch
        return element.waitForExistence(timeout: wait ?? timeout) ? element : nil
    }

    private func firstPhoto() -> XCUIElement? {
        if findPrefix("library.photo.", timeout: 2) == nil {
            find("sidebar.library")?.click()
        }
        guard let photo = findPrefix("library.photo.", timeout: 30) else {
            missing("00", "时刻", "「时刻」里没有照片")
            return nil
        }
        settle(1.0)
        return photo
    }

    /// The photo's context menu, then one of its items by its title in the
    /// tour's language.
    private func openPhotoMenuItem(_ photo: XCUIElement, _ key: String) -> Bool {
        photo.rightClick()
        let item: XCUIElement = app.menuItems[localized(key)].firstMatch
        guard item.waitForExistence(timeout: timeout) else {
            escape()
            return false
        }
        item.click()
        return true
    }

    /// A menu button's item, by its identifier or its title.
    private func openMenuItem(_ button: XCUIElement, identifier: String, title: String) -> Bool {
        button.click()
        let match = NSPredicate(format: "identifier == %@ OR title == %@", identifier, localized(title))
        let item: XCUIElement = app.menuItems.matching(match).firstMatch
        guard item.waitForExistence(timeout: timeout) else {
            escape()
            return false
        }
        item.click()
        return true
    }

    private func openSettings() -> XCUIElement? {
        guard find("sidebar.library", timeout: 20) != nil else { return nil }
        app.typeKey(",", modifierFlags: .command)
        guard find("settings.page", timeout: 20) != nil else {
            missing("01", "设置", "⌘, 没有打开设置")
            return nil
        }
        return app.windows.containing(.any, identifier: "settings.page").firstMatch
    }

    /// Shows one of the Settings window's four tabs (`SettingsTab`): a row
    /// on a tab that is not shown is not there at all. Always true, so it
    /// can sit in a condition before the row is looked for.
    @discardableResult
    private func showSettingsTab(_ tab: XCUIApplication.SettingsTabName) -> Bool {
        app.assertForeground()
        app.showSettingsTab(tab)
        settle(0.8)
        return true
    }

    private func back() {
        if let back = find("window.back", timeout: 3) { back.click() }
        settle(0.6)
    }

    private func escape() {
        app.typeKey(.escape, modifierFlags: [])
        settle(0.3)
    }

    /// Esc until no popover, menu or sheet is left (at most three times).
    private func escapeAll() {
        for _ in 0..<3 {
            let open: Bool = app.popovers.firstMatch.exists || app.menus.firstMatch.exists
                || app.sheets.firstMatch.exists || app.dialogs.firstMatch.exists
            if !open { return }
            escape()
        }
    }

    private func waitForNoSheet() {
        _ = app.sheets.firstMatch.waitForNonExistence(timeout: timeout)
        settle(0.3)
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Window > Zoom, so the window fills the CI Mac's small screen.
    private func zoomWindow() {
        let bar: XCUIElementQuery = app.menuBars.menuBarItems
        let titles: [String] = [localized("Window"), "Window", "窗口"]
        guard let menu = titles.map({ (title: String) -> XCUIElement in bar[title] }).first(where: { (item: XCUIElement) -> Bool in item.exists }) else { return }
        menu.click()
        let zooms: [String] = [localized("Zoom"), "Zoom", "缩放"]
        guard let zoom = zooms.map({ (title: String) -> XCUIElement in menu.menuItems[title] }).first(where: { (item: XCUIElement) -> Bool in item.exists }) else {
            escape()
            return
        }
        zoom.click()
        settle(1.2)
    }

    // MARK: The app's own words

    /// A string as the app shows it in the tour's language: read from the
    /// built app's string tables (beside this test bundle), else the English
    /// key itself.
    private func localized(_ key: String) -> String {
        Self.table(for: language)[key] ?? key
    }

    private static var tables: [String: [String: String]] = [:]

    private func modeSegment(in mode: XCUIElement, id: String, titleKey: String, index: Int) -> XCUIElement? {
        let byIdentifier = mode.radioButtons.matching(identifier: id).firstMatch
        if byIdentifier.waitForExistence(timeout: 1.5) { return byIdentifier }
        let byTitle = mode.radioButtons[localized(titleKey)]
        if byTitle.waitForExistence(timeout: 1.5) { return byTitle }
        let byIndex = mode.radioButtons.element(boundBy: index)
        return byIndex.waitForExistence(timeout: 1.5) ? byIndex : nil
    }

    private static func table(for language: String) -> [String: String] {
        if let table = tables[language] { return table }
        // …/Debug/MomentsUITests-Runner.app/Contents/PlugIns/MomentsUITests.xctest
        var products: URL = Bundle(for: MomentsVisualTourUITests.self).bundleURL
        for _ in 0..<4 { products = products.deletingLastPathComponent() }
        let folder: URL = products.appendingPathComponent("Moments.app/Contents/Resources/\(language).lproj", isDirectory: true)
        var table: [String: String] = [:]
        for name in ["Localizable.strings", "Review.strings", "MainWindow.strings"] {
            let url: URL = folder.appendingPathComponent(name)
            if let entries = NSDictionary(contentsOf: url) as? [String: String] {
                table.merge(entries) { (_: String, new: String) -> String in new }
            }
        }
        print("TOUR strings for \(language): \(table.count) from \(folder.path)")
        tables[language] = table
        return table
    }
}
