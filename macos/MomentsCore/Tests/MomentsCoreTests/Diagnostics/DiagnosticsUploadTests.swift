import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

/// "Send Diagnostics…": what goes into the report's sync section, the
/// request to the relay, and how its answers are read.
final class DiagnosticsUploadTests: XCTestCase {
    private let marker = "ZZSECRET"

    // MARK: Sync section

    func testTheSyncSectionShowsStatesCountsAndCodes() {
        let sync = SyncDiagnostics(
            state: .sharedPartner,
            sharedChapters: 4,
            partnerJoined: true,
            changesWaiting: 12,
            isSyncing: false,
            lastSync: Date(timeIntervalSince1970: 1_796_331_764),
            lastSyncError: "CKErrorDomain/2 > CKErrorDomain/14"
        )
        let report = DiagnosticsReport(
            appVersion: "1.4.0", buildNumber: "52", systemVersion: "Version 15.6 (Build 24G84)",
            architecture: "arm64", language: "zh-Hans", sync: sync, counts: [], events: []
        )
        let text = report.text
        XCTAssertTrue(text.contains("macOS: Version 15.6 (Build 24G84)"), text)
        XCTAssertTrue(text.contains("language: zh-Hans"), text)
        XCTAssertTrue(text.contains("sync:\n  state: shared (partner side)\n  shared chapters: 4\n  partner joined: yes\n  changes waiting: 12\n  syncing now: no\n"), text)
        XCTAssertTrue(text.contains("  last sync: 2026-12-03T"), text)
        XCTAssertTrue(text.contains("  last sync error: CKErrorDomain/2 > CKErrorDomain/14\n  last sharing error: none\n"), text)
    }

    func testAReportWithoutSyncHasNoSyncSection() {
        let report = DiagnosticsReport(appVersion: "1", buildNumber: "1", systemVersion: "15.6", architecture: "arm64", counts: [], events: [])
        XCTAssertFalse(report.text.contains("sync:"))
        XCTAssertFalse(report.text.contains("language:"))
    }

    func testTheSystemLineCanSayIOS() {
        let report = DiagnosticsReport(appVersion: "1", buildNumber: "1", systemVersion: "26.1", systemName: "iOS", architecture: "arm64", counts: [], events: [])
        XCTAssertTrue(report.text.contains("\niOS: 26.1\n"))
    }

    func testASystemVersionInChineseKeepsItsNumbersApart() {
        XCTAssertEqual(DiagnosticsReport.version("版本26.7.2（版本号25G332）"), "26.7.2 25G332")
        XCTAssertEqual(DiagnosticsReport.version("Version 15.6 (Build 24G84)"), "Version 15.6 (Build 24G84)")
    }

    func testAnErrorMessageCannotBePassedAsASyncError() {
        let sync = SyncDiagnostics(
            state: .sharedOwner,
            lastSyncError: "Couldn't sync “\(marker)” at /Volumes/Synthetic",
            lastSharingError: "CKErrorDomain/9 > /Volumes/\(marker)/0"
        )
        XCTAssertNil(sync.lastSyncError)
        XCTAssertEqual(sync.lastSharingError, "CKErrorDomain/9")
        let text = DiagnosticsReport(appVersion: "1", buildNumber: "1", systemVersion: "15", architecture: "arm64", sync: sync, counts: [], events: []).text
        XCTAssertFalse(text.contains(marker))
        XCTAssertFalse(text.contains("/Volumes"))
    }

    // MARK: CloudKit's own words (maple, 2026-12-08)

    func testCloudKitsWordsGoInWithWhatCouldTellWhoOrWhereTakenOut() {
        let said = """
        Error saving record <CKRecordID: 0x600003c2c000; recordName=memory-\(marker), zoneID=Moments:_0123456789abcdef0123456789abcdef> \
        to server: see https://p42-ckdatabasews.icloud.com/api/\(marker) for \(marker.lowercased())@example.com, \
        request 3F2A1B4C-5D6E-4F70-8192-A3B4C5D6E7F8, token AbCdEf0123456789XyZ, call +1 408 555 0100; \
        asset at /Volumes/\(marker)/Library/Containers/x/photo.jpg not found
        """
        let error = NSError(domain: "CKErrorDomain", code: 15, userInfo: [NSLocalizedDescriptionKey: said])
        let words = try! XCTUnwrap(DiagnosticSanitizer.errorMessages(of: error))
        XCTAssertFalse(words.contains(marker), words)
        XCTAssertFalse(words.contains(marker.lowercased()), words)
        for gone in ["/Volumes", "icloud.com", "@", "3F2A1B4C", "0123456789abcdef", "AbCdEf0123456789XyZ", "408"] {
            XCTAssertFalse(words.contains(gone), "\(gone) is still in: \(words)")
        }
        XCTAssertEqual(words, "Error saving record <CKRecordID: 0x600003c2c000; recordName=<name>, zoneID=Moments:<id>> to server: " +
                       "see <address> for <email>, request <id>, token <id>, call <number>; asset at <path>", "a path goes to the end: there is no telling where it ends")
        XCTAssertFalse(words.contains("\n"))
        XCTAssertEqual(DiagnosticSanitizer.message(words, limit: DiagnosticSanitizer.messagesLimit), words, "taken through again, nothing changes")

        let participant = "Participant <CKUserIdentity: 0x6000; nameComponents=Jane Q Synthetic; givenName = Jane, familyName = Synthetic> not found"
        XCTAssertEqual(DiagnosticSanitizer.message(participant),
                       "Participant <CKUserIdentity: 0x6000; nameComponents=<name>; givenName = <name>> not found")
    }

    func testAPathWithSpacesInItIsTakenOutWhole() {
        let cases: [(said: String, kept: String)] = [
            ("Could not read /Users/Jane \(marker)/Pictures/Trip to Rome/a b.jpg, try again", "Could not read <path>"),
            ("Could not read /Users/Jane Doe/Pictures/Rome, \(marker)/IMG_0001.jpg, try again", "Could not read <path>"),
            ("Couldn't open /Volumes/Jane/Pictures/Rome, \(marker).jpg", "Couldn't open <path>"),
            ("Asset at /Users/Jane \(marker)/Pictures/Trip; Rome/IMG_1.jpg not found", "Asset at <path>"),
            ("Upload of ~/Library/Application Support/Moments/\(marker).jpg failed; retry", "Upload of <path>"),
            ("Folder /opt/Jane \(marker) (2024)/a.jpg", "Folder <path>"),
            ("Missing Volumes/Jane \(marker)/x and Users/a/b", "Missing <path>"),
            ("Missing Pictures/Trip to \(marker)/a b.jpg", "Missing <path>"),
            ("Opening file:///Volumes/Jane \(marker)/a.jpg failed", "Opening <path>"),
            ("Could not open \"file:///Volumes/Jane/a.jpg\" for \"Jane \(marker)\"", "Could not open \"<text>\" for \"<text>\""),
            ("Failed to fetch \"https://www.icloud.com/share/0aBcDeF#Our_Trip\" shared by \"Jane \(marker)\" (owner)",
             "Failed to fetch \"<text>\" shared by \"<text>\" (owner)"),
            ("Asset \(marker)/IMG_1.jpg, and/or 503/Service Unavailable", "Asset <path>, <path> <path> Unavailable"),
            ("asset 3F2A1B4C-5D6E-4F70-8192-A3B4C5D6E7F8/Jane \(marker).jpg missing", "asset <path> <file> missing"),
            ("token abcdefghij0123456/Jane, call 4085550100/Jane now", "token <path>, call <path> now"),
            ("recordName=memory-synthetic-1 could not be uploaded from /Volumes/Synthetic Disk/Library/photo.jpg",
             "recordName=<name> could not be uploaded from <path>"),
        ]
        for (said, kept) in cases {
            XCTAssertEqual(DiagnosticSanitizer.message(said), kept, said)
            XCTAssertEqual(DiagnosticSanitizer.message(kept), kept, "taken through again, nothing changes")
        }
    }

    func testQuotedTextAndPhoneNumbersAreTakenOutButSizesAndFieldNamesStay() {
        let cases: [(said: String, kept: String)] = [
            ("The file “Jane’s \(marker).jpg” couldn’t be opened.", "The file “<text>” couldn’t be opened."),
            ("Record \"Jane \(marker)\" not found", "Record \"<text>\" not found"),
            ("Share ‘Jane \(marker)’ and 「\(marker) 的照片」 and 『\(marker)』", "Share ‘<text>’ and 「<text>」 and 『<text>』"),
            ("Le fichier « Jane \(marker).jpg » est introuvable.", "Le fichier «<text>» est introuvable."),
            ("Die Datei „\(marker).jpg“ fehlt, Filen ”\(marker).jpg” saknas", "Die Datei „<text>“ fehlt, Filen ”<text>” saknas"),
            ("Share ‘Jane’s \(marker)’ failed; 共享《\(marker) 之旅》失败", "Share ‘<text>’ failed; 共享《<text>》失败"),
            ("Field 'title' is not marked queryable", "Field 'title' is not marked queryable"),
            ("call +1 (408) 555-0100 now", "call <number> now"),
            ("call 408.555.0100 or (408) 555 0100 or +86 138 0013 8000", "call <number> or <number> or <number>"),
            ("call +33\u{00A0}6\u{00A0}12\u{00A0}34\u{00A0}56\u{00A0}78, +1 408–555–0100, +1 (408) 555 - 0100 or １３８００１３８０００",
             "call <number>, <number>, <number> or <number>"),
            ("Quota exceeded: 1073741824 bytes, 2097152 KB, 2097152 KiB, 12345678 octets left",
             "Quota exceeded: 1073741824 bytes, 2097152 KB, 2097152 KiB, 12345678 octets left"),
            ("Retry after 2026-12-08 07:52:13 +0000", "Retry after 2026-12-08 07:52:13 +0000"),
            ("call 0144-22-1234, ０９０－１２３４－５６７８ or （０３）１２３４－５６７８", "call <number>, <number> or <number>"),
            ("at <+41.90288000,+12.49633000>, latitude=41.9, longitude = 12.49", "at <<place>>, latitude=<number>, longitude = <number>"),
            ("<CKError 0x6000012345ab: \"Zone busy\" (23)>", "<CKError 0x6000012345ab: \"<text>\" (23)>"),
            (#"server message = "Invalid value \"Jane \#(marker)\" for field 'name'"; op = 1"#, #"server message = "<text>"; op = 1"#),
            (#"values={ text = "We wrote \"Rome :-}\" on the cake"; title = Jane \#(marker) birthday; }, recordType=Memory"#,
             "values={<values>}, recordType=Memory"),
            ("email=sean.o'\(marker)@example.com, jane&\(marker)@example.com", "email=<email>, <email>"),
        ]
        for (said, kept) in cases {
            XCTAssertEqual(DiagnosticSanitizer.message(said), kept, said)
            XCTAssertEqual(DiagnosticSanitizer.message(kept), kept, "taken through again, nothing changes")
        }
    }

    func testPeoplesNamesAreTakenOutOnceAndTheAppsOwnZoneNamesStay() {
        let cases: [(said: String, kept: String)] = [
            ("{givenName = Jane Q, familyName = \(marker), middleName = (null), nickname = (null) phoneticRepresentation = (null) }",
             "{givenName = <name> }"),
            ("{givenName = (null), familyName = \(marker)}", "{givenName = (null), familyName = <name>}"),
            ("phoneNumber = +1 408 555 0100; displayName = \"Jane \(marker)\"", "phoneNumber = <name>; displayName = \"<text>\""),
            ("name=Jane (Jay) \(marker), role=owner", "name=<name>"),
            ("nameComponents=\(marker), Jane; nickname = (JJ); Name: Jane \(marker)", "nameComponents=<name>; nickname = <name>; Name: <name>"),
            ("firstName=Jane; lastName=\(marker); userName=jz; ownerDisplayName=Jane", "firstName=<name>; lastName=<name>; userName=<name>; ownerDisplayName=<name>"),
            ("lookupInfo=<CKUserIdentityLookupInfo: 0x6000; email=josé.\(marker)@example.com>", "lookupInfo=<CKUserIdentityLookupInfo: 0x6000; email=<email>>"),
            ("email=jose\u{0301}.\(marker)@example.com", "email=<email>"),
            ("values={ text = \"Day one :-} at Rome with \(marker)\"; data = {length = 12, bytes = 0x0102}; title = \(marker); }, recordType=Memory",
             "values={<values>}, recordType=Memory"),
            ("values={ title = \(marker) {", "values={<values>}"),
            ("<CKRecord: 0x7f9b; recordID=Trip-\(marker)-2024:(moments-shared:__defaultOwner__), values={ title = \(marker); latitude = 41.9; }, recordType=Trip>",
             "<CKRecord: 0x7f9b; recordID=<name>(moments-shared:__defaultOwner__), values={<values>}, recordType=Trip>"),
            ("recordName='Jane \(marker)' not found; recordName=cloudkit.zoneshare", "recordName=<name> not found; recordName=cloudkit.zoneshare"),
            ("<CKRecordZoneID: 0x6000; zoneName=moments-shared, ownerName=__defaultOwner__>", "<CKRecordZoneID: 0x6000; zoneName=moments-shared, ownerName=__defaultOwner__>"),
            ("zoneName=_defaultZone, zoneName=moments-shared-\(marker), ownerName=_0123456789abcdef0123456789abcdef",
             "zoneName=_defaultZone, zoneName=<name>, ownerName=<name>"),
            ("recordName='\(marker)', userRecordName = \(marker)", "recordName=<name>, userRecordName = <name>"),
        ]
        for (said, kept) in cases {
            XCTAssertEqual(DiagnosticSanitizer.message(said), kept, said)
            XCTAssertEqual(DiagnosticSanitizer.message(kept), kept, "taken through again, nothing changes")
        }

        // Each item's words go through once, then all of them together.
        let item = NSError(domain: "CKErrorDomain", code: 14, userInfo: [
            NSLocalizedDescriptionKey: "Participant <CKUserIdentity: 0x6000; nameComponents=Jane \(marker); givenName = Jane, nickname = (null)> at /Users/Jane \(marker)/x",
        ])
        let partial = NSError(domain: "CKErrorDomain", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Failed to share “\(marker)” with \(marker.lowercased())@example.com",
            "CKPartialErrors": ["recordA": item],
        ])
        let words = try! XCTUnwrap(DiagnosticSanitizer.errorMessages(of: partial))
        XCTAssertEqual(words, "Failed to share “<text>” with <email> > Participant <CKUserIdentity: 0x6000; nameComponents=<name>; givenName = <name>> at <path>")
        XCTAssertEqual(DiagnosticSanitizer.message(words, limit: DiagnosticSanitizer.messagesLimit), words, "taken through again, nothing changes")
        XCTAssertFalse(words.contains(marker), words)
    }

    func testOnlyCloudKitsAndTheNetworksWordsGoIn() {
        let offline = NSError(domain: "NSURLErrorDomain", code: -1009, userInfo: [NSLocalizedDescriptionKey: "似乎已断开与互联网的连接。"])
        XCTAssertEqual(DiagnosticSanitizer.errorMessages(of: offline), "似乎已断开与互联网的连接。", "a message in the Mac's language stays as it is")
        let library = NSError(domain: "NSCocoaErrorDomain", code: 1570, userInfo: [NSLocalizedDescriptionKey: "“\(marker)” is too long"])
        XCTAssertNil(DiagnosticSanitizer.errorMessages(of: library), "this Mac's library can quote what it holds")
        XCTAssertNil(DiagnosticSanitizer.errorMessages(of: NSError(domain: "CKErrorDomain", code: 4)), "words that only say the code again")
        XCTAssertNil(DiagnosticSanitizer.errorMessages(of: CancellationError()))
    }

    func testAPartialFailureSaysItsItemsWordsAndWhatIsUnderneath() {
        let busy = NSError(domain: "CKErrorDomain", code: 23, userInfo: [NSLocalizedDescriptionKey: "Zone busy"])
        let changed = NSError(domain: "CKErrorDomain", code: 14, userInfo: [NSLocalizedDescriptionKey: "Server record changed"])
        let partial = NSError(domain: "CKErrorDomain", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Failed to modify some records",
            "CKPartialErrors": ["recordA": busy, "recordB": changed, "recordC": busy],
            NSUnderlyingErrorKey: NSError(domain: "NSURLErrorDomain", code: -1001, userInfo: [NSLocalizedDescriptionKey: "The request timed out."]),
        ])
        XCTAssertEqual(DiagnosticSanitizer.errorMessages(of: partial),
                       "Failed to modify some records > Server record changed > Zone busy", "three at most, each once")
        let wrapped = NSError(domain: "CKErrorDomain", code: 4, userInfo: [
            NSLocalizedDescriptionKey: "Network failure",
            NSUnderlyingErrorKey: NSError(domain: "NSURLErrorDomain", code: -1001, userInfo: [NSLocalizedDescriptionKey: "The request timed out."]),
        ])
        XCTAssertEqual(DiagnosticSanitizer.errorMessages(of: wrapped), "Network failure > The request timed out.")
    }

    func testCloudKitsWordsAreKeptShort() {
        let long = String(repeating: "Server says no. ", count: 60)
        let error = NSError(domain: "CKErrorDomain", code: 12, userInfo: [NSLocalizedDescriptionKey: long])
        let words = try! XCTUnwrap(DiagnosticSanitizer.errorMessages(of: error))
        XCTAssertEqual(words.count, 200)
        XCTAssertTrue(words.hasSuffix("…"))
        XCTAssertEqual(DiagnosticSanitizer.message("Service Unavailable at ~/Library/x"), "Service Unavailable at <path>")

        // Only the first 2,000 characters are read, without the word cut in
        // two there: half an address would get past the rules.
        let cut = String(repeating: "x ", count: 995) + "\(marker.lowercased()).person@example.com and more"
        let cutWords = try! XCTUnwrap(DiagnosticSanitizer.errorMessages(of: NSError(domain: "CKErrorDomain", code: 12, userInfo: [NSLocalizedDescriptionKey: cut])))
        XCTAssertFalse(cutWords.lowercased().contains(marker.lowercased()), cutWords)
        XCTAssertEqual(DiagnosticSanitizer.readable(cut).count, 1989)
        XCTAssertEqual(DiagnosticSanitizer.readable(String(repeating: "x", count: 3000)), "")
        // A quote the cut left open goes to the end.
        let open = "Couldn’t save “" + String(repeating: "Dinner with \(marker) at Roma. ", count: 80) + "”"
        let openWords = try! XCTUnwrap(DiagnosticSanitizer.errorMessages(of: NSError(domain: "CKErrorDomain", code: 12, userInfo: [NSLocalizedDescriptionKey: open])))
        XCTAssertEqual(openWords, "Couldn’t save “<text>")
        XCTAssertNil(DiagnosticSanitizer.message("  \n "))
        XCTAssertEqual(DiagnosticSanitizer.scrubs.count, DiagnosticSanitizer.scrubRules.count, "a rule that does not compile would be left out")
    }

    func testTheSyncSectionShowsCloudKitsWordsTakenThroughTheSanitizerAgain() {
        let sync = SyncDiagnostics(
            state: .sharedOwner,
            lastSyncError: "CKErrorDomain/6",
            lastSyncErrorMessage: "Service unavailable for /Volumes/\(marker)/x"
        )
        XCTAssertEqual(sync.lastSyncErrorMessage, "Service unavailable for <path>")
        let text = DiagnosticsReport(appVersion: "1", buildNumber: "1", systemVersion: "15", architecture: "arm64", sync: sync, counts: [], events: []).text
        XCTAssertTrue(text.contains("  last sync error: CKErrorDomain/6\n  last sync error message: Service unavailable for <path>\n  last sharing error: none\n"), text)
        XCTAssertFalse(text.contains(marker))
    }

    func testErrorChainsKeepCodesFromPartialFailuresAndUnderlyingErrors() {
        let item = NSError(domain: "CKErrorDomain", code: 14, userInfo: [NSLocalizedDescriptionKey: "record \(marker) changed"])
        let other = NSError(domain: "CKErrorDomain", code: 11)
        let partial = NSError(domain: "CKErrorDomain", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Failed to modify some records in \(marker)",
            "CKPartialErrors": ["recordA": item, "recordB": other, "recordC": item],
        ])
        XCTAssertEqual(DiagnosticSanitizer.errorChain(of: partial), "CKErrorDomain/2 > CKErrorDomain/11 > CKErrorDomain/14")

        let wrapped = NSError(domain: "CKErrorDomain", code: 4, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: "NSURLErrorDomain", code: -1009),
        ])
        XCTAssertEqual(DiagnosticSanitizer.errorChain(of: wrapped), "CKErrorDomain/4 > NSURLErrorDomain/-1009")
        XCTAssertEqual(DiagnosticSanitizer.errorChain(of: NSError(domain: "A", code: 1)), "A/1")
    }

    // MARK: Endpoint

    func testTheEndpointIsBuiltOnlyFromAPlainHost() {
        XCTAssertEqual(DiagnosticsUpload.endpoint(host: " relay.example.workers.dev ")?.absoluteString, "https://relay.example.workers.dev/v1/feedback")
        XCTAssertEqual(DiagnosticsUpload.endpoint(host: "Relay.Example.dev")?.absoluteString, "https://relay.example.dev/v1/feedback")
        XCTAssertNil(DiagnosticsUpload.endpoint(host: nil))
        XCTAssertNil(DiagnosticsUpload.endpoint(host: ""))
        XCTAssertNil(DiagnosticsUpload.endpoint(host: "$(MOMENTS_FEEDBACK_HOST)"))
        XCTAssertNil(DiagnosticsUpload.endpoint(host: "https://relay.example.dev"))
        XCTAssertNil(DiagnosticsUpload.endpoint(host: "relay.example.dev/path"))
        XCTAssertNil(DiagnosticsUpload.endpoint(host: "localhost"))
        XCTAssertNil(DiagnosticsUpload.endpoint(host: "user@relay.example.dev"))
    }

    // MARK: Request

    func testTheRequestCarriesTheReportAndTheAppTagAndNothingElse() throws {
        let endpoint = try XCTUnwrap(DiagnosticsUpload.endpoint(host: "relay.example.dev"))
        let report = "Moments diagnostics\nsync:\n  state: invited\n"
        let request = DiagnosticsUpload.request(
            to: endpoint,
            report: report,
            details: .init(appVersion: "1.4.0 (52)", platform: "macOS 15.6 · arm64", language: "zh-Hans"),
            boundary: "BOUNDARY"
        )
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url, endpoint)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=BOUNDARY")
        let body = try XCTUnwrap(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
        let parts = body.components(separatedBy: "--BOUNDARY")
        // Preamble, meta, diagnostics, closing "--".
        XCTAssertEqual(parts.count, 4, body)
        XCTAssertTrue(parts[1].contains("name=\"meta\""))
        XCTAssertTrue(parts[2].contains("name=\"diagnostics\""))
        XCTAssertTrue(parts[2].hasSuffix("\r\n\r\n\(report)\r\n"), parts[2])
        XCTAssertEqual(parts[3], "--\r\n")

        let metaJSON = try XCTUnwrap(parts[1].components(separatedBy: "\r\n\r\n").last?.trimmingCharacters(in: .whitespacesAndNewlines))
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(metaJSON.utf8)) as? [String: Any])
        XCTAssertEqual(meta["app"] as? String, "moments")
        XCTAssertEqual(meta["category"] as? String, "problem")
        XCTAssertEqual(meta["description"] as? String, "")
        XCTAssertEqual(meta["contact"] as? String, "")
        XCTAssertEqual(meta["app_version"] as? String, "1.4.0 (52)")
        XCTAssertEqual(meta["platform"] as? String, "macOS 15.6 · arm64")
        XCTAssertEqual(meta["ui_language"] as? String, "zh-Hans")
        XCTAssertEqual(Set(meta.keys), ["app", "category", "description", "contact", "app_version", "platform", "ui_language", "includes"])
    }

    func testAnOverlongReportIsCutToWhatTheRelayTakes() throws {
        let endpoint = try XCTUnwrap(DiagnosticsUpload.endpoint(host: "relay.example.dev"))
        let report = String(repeating: "x", count: DiagnosticsUpload.maxReportCharacters + 500)
        let request = DiagnosticsUpload.request(to: endpoint, report: report, details: .init(appVersion: "1", platform: "macOS", language: "en"), boundary: "B")
        let body = try XCTUnwrap(request.httpBody)
        // Byte counts: substring searches over 60,000 characters are slow on Linux.
        let empty = try XCTUnwrap(DiagnosticsUpload.request(to: endpoint, report: "", details: .init(appVersion: "1", platform: "macOS", language: "en"), boundary: "B").httpBody)
        XCTAssertEqual(body.count - empty.count, DiagnosticsUpload.maxReportCharacters)
        XCTAssertTrue(body.suffix(10).elementsEqual(Data("x\r\n--B--\r\n".utf8)))
    }

    // MARK: Answers

    func testTheRelaysAnswersAreReadSafely() {
        let ok = Data(#"{"ok":true,"id":"FB-20261203-K7Q2XM"}"#.utf8)
        XCTAssertEqual(DiagnosticsUpload.outcome(status: 200, body: ok), .success("FB-20261203-K7Q2XM"))
        XCTAssertEqual(DiagnosticsUpload.outcome(status: 429, body: Data(#"{"error":"rate_limited"}"#.utf8)), .failure(.tooMany))
        XCTAssertEqual(DiagnosticsUpload.outcome(status: 502, body: Data(#"{"error":"upstream"}"#.utf8)), .failure(.server(status: 502)))
        XCTAssertEqual(DiagnosticsUpload.outcome(status: 200, body: Data("<html>".utf8)), .failure(.server(status: 200)))
        // An id that isn't the relay's shape is never shown.
        let odd = Data(#"{"ok":true,"id":"FB-2026-<b>x</b>"}"#.utf8)
        XCTAssertEqual(DiagnosticsUpload.outcome(status: 200, body: odd), .failure(.server(status: 200)))
    }
}
