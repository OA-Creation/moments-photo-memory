import XCTest

extension XCTestCase {
    /// A folder no run has used before, inside the one named by `variable`,
    /// for the app's report on this test; nil without the variable.
    ///
    /// It is new instead of emptied: Xcode runs the tests in the App Sandbox,
    /// where deleting an older report can fail, and that report was then read
    /// as this test's. The app makes the folder.
    func newReportFolderIfAsked(in variable: String) -> URL? {
        guard let parent = ProcessInfo.processInfo.environment[variable], parent.hasPrefix("/") else { return nil }
        let test: String = name.filter { (character: Character) -> Bool in character.isLetter || character.isNumber }
        return URL(fileURLWithPath: parent, isDirectory: true).appending(path: "\(test)-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    /// The same for a test that is nothing without its report: skipped then.
    func newReportFolder(in variable: String) throws -> URL {
        guard let folder = newReportFolderIfAsked(in: variable) else { throw XCTSkip("\(variable) was not supplied") }
        return folder
    }
}
