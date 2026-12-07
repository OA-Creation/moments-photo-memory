import XCTest

/// Release tour, reading a chapter (package U2).
final class ChapterReadTourUITests: PhoneTourCase {
    func test04ChapterRead() {
        begin("04", "读篇章", open: "chapter/journeyA")
        shot("01", "打开一个篇章", when: "chapter.photo", else: "打开篇章后没有照片")
        finish()
    }
}
