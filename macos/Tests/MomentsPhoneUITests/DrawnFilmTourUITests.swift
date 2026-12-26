import XCTest

/// Release tour, films drawn with the person's own AI, on the stand-in
/// maker and player (nothing reaches an AI or a network).
final class DrawnFilmTourUITests: PhoneTourCase {
    func test12DrawnFilm() {
        begin("12", "画篇章动画", open: "chapter/journeyA", more: film("fresh"))
        guard let button = find("chapter.drawnFilm") else {
            missing("01", "开始前说明", "篇章封面没有「动画」按钮")
            return
        }
        button.tap()
        shot("01", "开始前说明", when: "drawnFilm.start", else: "点「动画」后没有说明页")
        find("drawnFilm.start")?.tap()
        shot("02", "边画边看", when: "drawnFilm.part.s02", else: "开始画以后没有一段一段出来")
        shot("03", "画好了", when: "drawnFilm.save", else: "画完没有「存成视频」")

        stop("04", "先连一次 AI", scene: "first", shows: "drawnFilm.settings")
        stop("05", "模型不会看照片", scene: "blind", shows: "drawnFilm.settings")
        stop("06", "没有网络", scene: "stopped-offline", shows: "drawnFilm.resume")
        stop("07", "额度用完", scene: "stopped-outOfCredit", shows: "drawnFilm.settings")
        stop("08", "AI 不肯画", scene: "stopped-refused", shows: "drawnFilm.resume")
        stop("09", "有一段没画好", scene: "broken", shows: "drawnFilm.part.s04")
        stop("10", "字体放大", scene: "done", shows: "drawnFilm.save",
             more: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        stop("11", "没能取到照片", scene: "away", shows: "drawnFilm.obstacle")
    }

    private func stop(_ id: String, _ title: String, scene: String, shows identifier: String, more: [String] = []) {
        relaunch(open: "chapter/journeyA", more: film(scene) + more)
        find("chapter.drawnFilm")?.tap()
        shot(id, title, when: identifier, else: "这个状态没有出现（\(scene)）")
    }

    private func film(_ scene: String) -> [String] {
        ["-MomentsDrawnFilm", "YES", "-MomentsDrawnFilmStandIn", scene]
    }
}
