import AppKit
import Foundation
import MomentsCore
import QuartzCore
import SwiftData
import SwiftUI
import XCTest
@testable import Moments

/// Headless regression guards and micro-benchmarks for lazy-mounting
/// `MemoryEditor` on the Library grid (`GridMemoryLine`): scrolling cells must
/// stay lightweight static views with zero `NSTextField` allocations until
/// clicked to edit.
@MainActor
final class MemoryLineLazyMountTests: XCTestCase {
    func testGridMemoryLineDisplaysStoredAndDraftTextAndActivatesFloatingEditor() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let first = MediaItem(id: "lazy-1", captureDate: Date(timeIntervalSince1970: 1_700_000_000), kind: .photo)
        let second = MediaItem(id: "lazy-2", captureDate: Date(timeIntervalSince1970: 1_700_000_100), kind: .photo)
        let memory = Memory(text: "Morning coffee by the river", author: .me, authorAccountID: MomentsAccount.localID, updatedBy: MomentsAccount.localID, mediaItem: second)
        context.insert(first)
        context.insert(second)
        context.insert(memory)
        try context.save()

        let state = LibraryViewState()

        // Empty photo shows empty value; stored memory shows stored text.
        XCTAssertEqual(GridMemoryLine.displayedText(itemID: first.id, storedText: first.ownMemory?.text, drafts: state.memoryDrafts), "")
        XCTAssertEqual(GridMemoryLine.displayedText(itemID: second.id, storedText: second.ownMemory?.text, drafts: state.memoryDrafts), "Morning coffee by the river")

        // Unsaved draft overrides stored text (for example after a failed save).
        state.setDraft("Unsaved draft words", for: second)
        XCTAssertEqual(GridMemoryLine.displayedText(itemID: second.id, storedText: second.ownMemory?.text, drafts: state.memoryDrafts), "Unsaved draft words")

        // Clicking a line activates the floating MemoryEditor for that photo and
        // returns the frozen layout text that holds the row height steady.
        let frozenFirst = GridMemoryLine.activateEditing(for: first, in: state)
        XCTAssertEqual(frozenFirst, "")
        XCTAssertEqual(state.floatingMemoryItemID, first.id)
        XCTAssertEqual(state.focusedMemoryItemID, first.id)
        XCTAssertEqual(state.memoryLineFocusedID, first.id)

        let frozenSecond = GridMemoryLine.activateEditing(for: second, in: state)
        XCTAssertEqual(frozenSecond, "Unsaved draft words")
        XCTAssertEqual(state.floatingMemoryItemID, second.id)
        XCTAssertEqual(state.focusedMemoryItemID, second.id)
        XCTAssertEqual(state.memoryLineFocusedID, second.id)
    }

    func testBuilding350StaticGridMemoryLinesAvoidsNSTextFieldsAndBeatsEagerMemoryEditor() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let count = 350
        var items: [MediaItem] = []
        items.reserveCapacity(count)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<count {
            let item = MediaItem(id: "grid-bench-\(index)", captureDate: baseDate.addingTimeInterval(Double(index) * 60), kind: .photo)
            context.insert(item)
            if index % 4 == 0 {
                context.insert(Memory(
                    text: "Synthetic memory line \(index) at the harbour with two lines of text to measure layout",
                    author: .me,
                    authorAccountID: MomentsAccount.localID,
                    updatedBy: MomentsAccount.localID,
                    mediaItem: item
                ))
            }
            items.append(item)
        }
        try context.save()

        let state = LibraryViewState()
        let service = PhotoNoteService()

        // Measure lazy static grid lines (PhotoMemories in grid mode).
        let lazyStart = CACurrentMediaTime()
        let lazyRoot = VStack(alignment: .leading, spacing: 4) {
            ForEach(items, id: \.id) { item in
                PhotoMemories(item: item, state: state, isLarge: false)
                    .frame(width: 240, alignment: .leading)
            }
        }
        .environment(service)
        .modelContainer(container)
        let lazyHost = NSHostingView(rootView: lazyRoot)
        let lazySize = lazyHost.fittingSize
        lazyHost.frame = NSRect(origin: .zero, size: lazySize)
        lazyHost.layoutSubtreeIfNeeded()
        let lazyMs = (CACurrentMediaTime() - lazyStart) * 1_000
        let lazyTextFields = Self.countTextFields(in: lazyHost)

        // Measure eager MemoryEditor grid lines for direct comparison.
        let eagerStart = CACurrentMediaTime()
        let eagerRoot = VStack(alignment: .leading, spacing: 4) {
            ForEach(items, id: \.id) { item in
                MemoryEditor(item: item, state: state, isLarge: false)
                    .frame(width: 240, alignment: .leading)
            }
        }
        .environment(service)
        .modelContainer(container)
        let eagerHost = NSHostingView(rootView: eagerRoot)
        let eagerSize = eagerHost.fittingSize
        eagerHost.frame = NSRect(origin: .zero, size: eagerSize)
        eagerHost.layoutSubtreeIfNeeded()
        let eagerMs = (CACurrentMediaTime() - eagerStart) * 1_000
        let eagerTextFields = Self.countTextFields(in: eagerHost)

        print(String(
            format: "MEMORY-LINE-BENCH (%d cells): lazy PhotoMemories=%.1f ms (NSTextFields=%d, height=%.0f) vs eager MemoryEditor=%.1f ms (NSTextFields=%d, height=%.0f), speedup=%.2fx",
            count, lazyMs, lazyTextFields, lazySize.height, eagerMs, eagerTextFields, eagerSize.height, eagerMs / max(lazyMs, 0.001)
        ))

        XCTAssertGreaterThan(lazySize.height, 1_000, "Static grid memory lines must lay out with real row height")
        XCTAssertEqual(lazyTextFields, 0, "Idle grid cells must mount zero NSTextField instances")
        XCTAssertEqual(eagerTextFields, count, "Baseline eager MemoryEditor mounts one NSTextField per cell")
        XCTAssertLessThan(lazyMs, eagerMs, "Lazy static grid lines should build and lay out faster than eager MemoryEditor")
    }

    private static func countTextFields(in view: NSView) -> Int {
        var total = (view is NSTextField || view is NSTextView) ? 1 : 0
        for subview in view.subviews {
            total += countTextFields(in: subview)
        }
        return total
    }
}
