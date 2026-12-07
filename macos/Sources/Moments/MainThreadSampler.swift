#if DEBUG
import Darwin
import Foundation

/// UI-test-only profiler for ScrollProbe: while running, a background thread
/// pauses the main thread every 2 ms, reads its registers and walks its
/// frame pointers, then lets it go. `sample` cannot read the app's stacks
/// on the CI Mac, so the app samples itself.
///
/// No signal is sent. It used to interrupt the main thread with SIGUSR2 and
/// record in the handler, but a signal every few milliseconds froze MapKit:
/// its renderer waits on the main thread for its own queue
/// (`geo::TaskQueue::barrierSync` → `_dispatch_async_and_wait_f`), and with
/// the signals that wait now and then never ended. 50k page probes on the
/// GitHub Macs froze on the Map page in 8 of 15 runs with the signals and in
/// 0 of 6 without them (PR #318). A paused thread's system call is not
/// interrupted, so pausing cannot do that. The report lists the functions
/// seen most often anywhere on the stack (inclusive) and at its top (self).
enum MainThreadSampler {
    private static let maxSamples = 12_000
    private static let maxDepth = 96
    private static let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: maxSamples * maxDepth)
    private static let depths = UnsafeMutablePointer<Int32>.allocate(capacity: maxSamples)
    /// When each sample was taken (uptime in ns, the clock `CACurrentMediaTime`
    /// counts), so a report can single out the samples inside one stall.
    private static let times = UnsafeMutablePointer<UInt64>.allocate(capacity: maxSamples)
    /// The counters the sampler thread and the main thread both change live
    /// in raw memory: the sampler changes them while the main thread is
    /// paused, so neither side's read-modify-write is checked or torn.
    /// Allocated and zeroed once, before the first sample.
    private static let shared: UnsafeMutablePointer<Int> = {
        let pointer = UnsafeMutablePointer<Int>.allocate(capacity: 6)
        pointer.initialize(repeating: 0, count: 6)
        return pointer
    }()
    private static var count: Int {
        get { shared[0] }
        set { shared[0] = newValue }
    }
    private static var recording: Bool {
        get { shared[1] != 0 }
        set { shared[1] = newValue ? 1 : 0 }
    }
    /// The main thread's Mach port and stack bounds, for `walkPausedMainThread`.
    private nonisolated(unsafe) static var mainPort: thread_act_t = 0
    private nonisolated(unsafe) static var stackLow: UInt = 0
    private nonisolated(unsafe) static var stackHigh: UInt = 0
    /// The running sampler thread's run; `start` and `stopAndReport` stop it.
    private nonisolated(unsafe) static var current: Run?
    private nonisolated(unsafe) static var interval: UInt32 = 2_000
    private nonisolated(unsafe) static var startedAt: UInt64 = 0
    /// When the buffer filled up (uptime in ns, 0 if it did not); the report
    /// says so.
    private static var fullAt: UInt64 {
        get { UInt64(bitPattern: Int64(shared[2])) }
        set { shared[2] = Int(Int64(bitPattern: newValue)) }
    }
    /// One stack taken on request from another thread while the main thread
    /// does not answer (see `stuckStacks`), apart from the profile buffers.
    private static let stuckMaxDepth = 128
    private static let stuckFrames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: stuckMaxDepth)
    private nonisolated(unsafe) static var stuckDepth: Int32 = 0
    /// With a threshold (seconds), only the samples of main-thread stretches
    /// at least that long are kept: a long phase (an import) can then be
    /// sampled densely and the buffer still holds every stall in it. The
    /// probe's run-loop observer reports each stretch (`stretchBegan`,
    /// `stretchEnded`); samples taken while the main thread slept or worked
    /// only briefly are dropped. 0 keeps every sample.
    private nonisolated(unsafe) static var keepThreshold: Double = 0
    /// Samples up to here belong to stretches that were kept.
    private static var keptCount: Int {
        get { shared[3] }
        set { shared[3] = newValue }
    }
    /// Samples the full buffer refused: in the current stretch, and in the
    /// stretches that were kept.
    private static var refusedInStretch: Int {
        get { shared[4] }
        set { shared[4] = newValue }
    }
    private static var refusedKept: Int {
        get { shared[5] }
        set { shared[5] = newValue }
    }

    /// Call on the main thread before `stuckStacks` may be used.
    static func prepareForStuckStacks() {
        rememberMainThread()
        // Allocate and initialise here: nothing may malloc or run a lazy
        // initialiser while the main thread is paused (it may hold the
        // malloc lock).
        _ = stuckFrames
        _ = shared
        prepareWalk()
        stuckDepth = 0
    }

    /// Call on the main thread.
    private static func rememberMainThread() {
        let thread = pthread_self()
        mainPort = pthread_mach_thread_np(thread)
        stackHigh = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        stackLow = stackHigh &- UInt(pthread_get_stacksize_np(thread))
    }

    /// Call on the main thread. Every `interval` microseconds, or less often
    /// when the buffer could not hold `covering` seconds at that rate: the
    /// profile then spans the whole phase instead of only its start.
    ///
    /// With `threshold` above 0 the interval is kept as given and only the
    /// stretches of at least `threshold` seconds keep their samples (see
    /// `keepThreshold`).
    static func start(interval: UInt32 = 2_000, covering seconds: Double = 0, keepingOnlyStretchesOf threshold: Double = 0) {
        rememberMainThread()
        _ = shared
        count = 0
        keptCount = 0
        refusedInStretch = 0
        refusedKept = 0
        keepThreshold = threshold
        startedAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        fullAt = 0
        let needed: Double = threshold > 0 ? 0 : seconds * 1_000_000 / Double(maxSamples)
        self.interval = max(interval, UInt32(min(needed.rounded(.up), 1_000_000)))
        // Allocate the buffers here: nothing may malloc while the main
        // thread is paused.
        _ = frames
        _ = depths
        _ = times
        prepareWalk()
        current?.stop()
        let run = Run(interval: self.interval)
        current = run
        recording = true
        // At the main thread's own priority: the sampler holds it paused
        // between suspend and resume, and a sampler thread preempted there
        // would stretch the very stalls the probes measure.
        let sampler = Thread {
            while !run.isStopped {
                MainThreadSampler.record()
                usleep(run.interval)
            }
        }
        sampler.qualityOfService = .userInteractive
        sampler.start()
    }

    /// The main run loop woke up. Call on the main thread (the probe's
    /// run-loop observer). With a threshold, what was sampled since the last
    /// kept stretch (the main thread asleep, or a short stretch) is dropped.
    static func stretchBegan() {
        guard keepThreshold > 0 else { return }
        if count > keptCount { count = keptCount }
        refusedInStretch = 0
    }

    /// The main run loop is about to sleep after `length` seconds of work
    /// (including the screen commit). Call on the main thread, after the
    /// commit. A stretch shorter than the threshold loses its samples.
    static func stretchEnded(length: Double) {
        guard keepThreshold > 0 else { return }
        if length >= keepThreshold {
            keptCount = count
            refusedKept += refusedInStretch
        } else if count > keptCount {
            count = keptCount
        }
        refusedInStretch = 0
    }

    /// One sampler thread's run. The thread reads its stop flag behind a
    /// lock. It used to read plain globals, which an optimised build may load
    /// once, before the loop: the -O probes sampled "after import" every
    /// 12-14 ms although its interval was 50 ms, which fits the import
    /// phase's 10 ms thread never stopping. The extra samples filled the
    /// buffer early, so the 50k probe lost its worst stall.
    private final class Run: @unchecked Sendable {
        let interval: UInt32
        private let lock = NSLock()
        private var stopped = false

        init(interval: UInt32) {
            self.interval = interval
        }

        var isStopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped
        }

        func stop() {
            lock.lock()
            stopped = true
            lock.unlock()
        }
    }

    /// One sample, from the sampler thread. The counters are changed while
    /// the main thread is paused, so they never change under its feet (it
    /// rewinds them in `stretchBegan` and `stretchEnded`); a rewind it was
    /// half-way through when paused at worst drops this sample.
    private static func record() {
        guard recording, mainPort != 0 else { return }
        guard thread_suspend(mainPort) == KERN_SUCCESS else { return }
        defer { thread_resume(mainPort) }
        guard recording else { return }
        guard count < maxSamples else {
            if fullAt == 0 { fullAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
            refusedInStretch += 1
            return
        }
        let depth = walkPausedMainThread(into: frames + count * maxDepth, maxDepth: maxDepth)
        guard depth > 0 else { return }
        depths[count] = depth
        times[count] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        count += 1
    }

    #if arch(arm64)
    /// Where `walkPausedMainThread` reads the registers; allocated once,
    /// before the main thread is ever paused.
    private static let threadState: UnsafeMutablePointer<arm_thread_state64_t> = {
        let pointer = UnsafeMutablePointer<arm_thread_state64_t>.allocate(capacity: 1)
        pointer.initialize(to: arm_thread_state64_t())
        return pointer
    }()
    #endif

    /// Allocates what `walkPausedMainThread` uses. Call before any pause.
    private static func prepareWalk() {
        #if arch(arm64)
        _ = threadState
        #endif
    }

    /// The paused main thread's return addresses, innermost first, as
    /// `backtrace` gives them: its program counter, then each frame's saved
    /// return address up the frame-pointer chain. Only reads memory inside
    /// the main thread's stack. Allocates nothing and calls no closure: the
    /// paused thread may hold the malloc lock. Call only while it is paused.
    private static func walkPausedMainThread(into buffer: UnsafeMutablePointer<UnsafeMutableRawPointer?>, maxDepth: Int) -> Int32 {
        #if arch(arm64)
        return walkPaused(mainPort, low: stackLow, high: stackHigh, state: threadState, into: buffer, maxDepth: maxDepth)
        #else
        return 0
        #endif
    }

    #if arch(arm64)
    /// `walkPausedMainThread` for any paused thread whose stack runs from
    /// `low` to `high`, reading its registers into `state`.
    private static func walkPaused(_ port: thread_act_t, low: UInt, high: UInt, state statePointer: UnsafeMutablePointer<arm_thread_state64_t>, into buffer: UnsafeMutablePointer<UnsafeMutableRawPointer?>, maxDepth: Int) -> Int32 {
        var stateCount = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let words: UnsafeMutablePointer<natural_t> = UnsafeMutableRawPointer(statePointer).assumingMemoryBound(to: natural_t.self)
        guard thread_get_state(port, thread_state_flavor_t(ARM_THREAD_STATE64), words, &stateCount) == KERN_SUCCESS else { return 0 }
        let state: arm_thread_state64_t = statePointer.pointee
        // System libraries are arm64e: saved return addresses carry a
        // pointer signature in their top bits.
        let addressMask: UInt = 0x0000_7FFF_FFFF_FFFF
        var depth = 0
        let programCounter: UInt = UInt(state.__pc) & addressMask
        if programCounter != 0, depth < maxDepth {
            buffer[depth] = UnsafeMutableRawPointer(bitPattern: programCounter)
            depth += 1
        }
        var framePointer: UInt = UInt(state.__fp) & addressMask
        let link: UInt = UInt(state.__lr) & addressMask
        // A function that saved no frame of its own (a system call stub) is
        // only in the link register; one that did has it in its frame too.
        var linkInFrame = false
        if framePointer >= low, framePointer + 16 <= high, framePointer % 8 == 0 {
            let saved: UInt = UInt(UnsafePointer<UInt64>(bitPattern: framePointer + 8)!.pointee) & addressMask
            linkInFrame = saved == link
        }
        if !linkInFrame, link != 0, depth < maxDepth {
            buffer[depth] = UnsafeMutableRawPointer(bitPattern: link)
            depth += 1
        }
        while depth < maxDepth, framePointer >= low, framePointer + 16 <= high, framePointer % 8 == 0 {
            let frame: UnsafePointer<UInt64> = UnsafePointer<UInt64>(bitPattern: framePointer)!
            let next: UInt = UInt(frame[0]) & addressMask
            let returnAddress: UInt = UInt(frame[1]) & addressMask
            if returnAddress == 0 { break }
            buffer[depth] = UnsafeMutableRawPointer(bitPattern: returnAddress)
            depth += 1
            // The chain runs towards the stack's high end; anything else is
            // not a frame.
            guard next > framePointer else { break }
            framePointer = next
        }
        return Int32(depth)
    }
    #endif

    /// DIAGNOSTIC (not for merging): every thread's stack but the caller's,
    /// each paused only while its frames are read. Threads with the same
    /// stack are listed once. Call off the main thread.
    static func allThreadStacks(top: Int = 30) -> String {
        #if arch(arm64)
        let depthLimit = 128
        // Allocated before any thread is paused: a paused thread may hold
        // the malloc lock.
        let buffer = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: depthLimit)
        let state = UnsafeMutablePointer<arm_thread_state64_t>.allocate(capacity: 1)
        state.initialize(to: arm_thread_state64_t())
        defer {
            buffer.deallocate()
            state.deallocate()
        }
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return "threads: could not be listed\n" }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride)) }
        let caller: thread_act_t = pthread_mach_thread_np(pthread_self())
        var groups: [(stack: [UInt], names: [String])] = []
        for index in 0..<Int(count) {
            let port: thread_act_t = list[index]
            defer { mach_port_deallocate(mach_task_self_, port) }
            guard port != caller, let thread = pthread_from_mach_thread_np(port) else { continue }
            let high = UInt(bitPattern: pthread_get_stackaddr_np(thread))
            let low: UInt = high &- UInt(pthread_get_stacksize_np(thread))
            var nameBytes = [CChar](repeating: 0, count: 64)
            pthread_getname_np(thread, &nameBytes, 64)
            let name: String = String(cString: nameBytes)
            let label: String = port == mainPort ? "main" : (name.isEmpty ? "#\(index)" : "#\(index) \(name)")
            guard thread_suspend(port) == KERN_SUCCESS else { continue }
            let depth: Int32 = walkPaused(port, low: low, high: high, state: state, into: buffer, maxDepth: depthLimit)
            thread_resume(port)
            let stack: [UInt] = (0..<Int(depth)).compactMap { buffer[$0].map { UInt(bitPattern: $0) } }
            if let at = groups.firstIndex(where: { $0.stack == stack }) {
                groups[at].names.append(label)
            } else {
                groups.append((stack, [label]))
            }
        }
        var text = "\(count) threads\n"
        for group in groups {
            text += "threads \(group.names.joined(separator: ", ")) (\(group.stack.count) frames):\n"
            for address in group.stack.prefix(top) {
                text += "  " + String(symbolName(UnsafeMutableRawPointer(bitPattern: address)!).prefix(200)) + "\n"
            }
        }
        return text
        #else
        return "threads: arm64 only\n"
        #endif
    }

    /// What one stall's samples showed.
    private struct StallTally {
        var count = 0
        var inclusive: [String: Int] = [:]
        /// The top of each stack.
        var selfCounts: [String: Int] = [:]
        /// The call out of the app's own code each sample was in (the frame
        /// just above the innermost Moments frame): what system work an app
        /// function waited on.
        var callsOut: [String: Int] = [:]
        /// Samples with each area (SwiftUI, SQLite, Moments, ...) anywhere
        /// on the stack.
        var areas: [String: Int] = [:]
        /// The area of the top of each stack.
        var topAreas: [String: Int] = [:]
        /// The same two, for the samples without any Moments frame: the work
        /// no app function is named in (a page being built, drawn, committed).
        var withoutMoments = 0
        var areasWithoutMoments: [String: Int] = [:]
        var topAreasWithoutMoments: [String: Int] = [:]
        /// The innermost few named framework calls of each sample (SwiftUI
        /// functions and AppKit methods, leaf first): where in the view
        /// graph a stall without app code spent its time.
        var frameworkChains: [String: Int] = [:]
    }

    /// A framework frame that says what the work was (a SwiftUI function, an
    /// AppKit or Foundation method), not the generic machinery around every
    /// update (attribute closures, thunks).
    private static func namesFrameworkWork(_ symbol: String) -> Bool {
        let isSwiftUI: Bool = symbol.contains("SwiftUI.")
        let isObjC: Bool = symbol.hasPrefix("-[NS") || symbol.hasPrefix("+[NS") || symbol.hasPrefix("-[_NS") || symbol.hasPrefix("+[_NS")
        guard isSwiftUI || isObjC else { return false }
        let machinery: [String] = ["AGAttribute", "AGGraph", "reabstraction thunk", "implicit closure"]
        return !machinery.contains { (part: String) -> Bool in symbol.contains(part) }
    }

    /// A demangled name without the specialization prefixes in front of the
    /// function it names, cut to `limit` characters.
    private static func shortName(_ symbol: String, limit: Int = 90) -> String {
        var name: Substring = Substring(symbol)
        let prefixes: [String] = ["merged ", "partial apply forwarder for ", "generic specialization ", "function signature specialization "]
        var changed = true
        while changed {
            changed = false
            for prefix in prefixes where name.hasPrefix(prefix) {
                name = name.dropFirst(prefix.count)
                changed = true
                // A specialization's parameters: "<...> of ".
                if name.hasPrefix("<") {
                    var depth = 0
                    var previous: Character = " "
                    var index: Substring.Index = name.startIndex
                    while index < name.endIndex {
                        let character: Character = name[index]
                        if character == "<" { depth += 1 }
                        // The arrow of a function type ("->") closes nothing.
                        if character == ">", previous != "-" {
                            depth -= 1
                            if depth == 0 { break }
                        }
                        previous = character
                        index = name.index(after: index)
                    }
                    if index < name.endIndex { name = name[name.index(after: index)...] }
                    if name.hasPrefix(" of ") { name = name.dropFirst(4) }
                }
            }
        }
        return name.count > limit ? String(name.prefix(limit)) + "…" : String(name)
    }

    /// Stops sampling and returns the report. Call on the main thread.
    /// With `stalls` (start and end in `CACurrentMediaTime` seconds, the
    /// worst first), the report also lists what ran inside each of those
    /// stretches alone, so a freeze shows its own cause apart from the
    /// phase's other work: the worst in full, the others briefly.
    static func stopAndReport(top: Int = 45, ownTop: Int = 60, selfTop: Int = 30, stalls: [(start: Double, end: Double)] = []) -> String {
        recording = false
        current?.stop()
        current = nil
        var stallTallies: [StallTally] = Array(repeating: StallTally(), count: stalls.count)
        var inclusive: [String: Int] = [:]
        var selfCounts: [String: Int] = [:]
        var names: [UInt: String] = [:]
        var images: [UInt: String] = [:]
        func name(_ address: UnsafeMutableRawPointer) -> String {
            let key = UInt(bitPattern: address)
            if let known = names[key] { return known }
            var info = Dl_info()
            var result = "?"
            if dladdr(address, &info) != 0, let symbol = info.dli_sname {
                result = demangle(String(cString: symbol))
            } else if dladdr(address, &info) != 0, let image = info.dli_fname {
                result = "(\(URL(fileURLWithPath: String(cString: image)).lastPathComponent))"
            }
            names[key] = result
            return result
        }
        func area(_ address: UnsafeMutableRawPointer) -> String {
            let key = UInt(bitPattern: address)
            if let known = images[key] { return known }
            var info = Dl_info()
            var result = "?"
            if dladdr(address, &info) != 0, let image = info.dli_fname {
                result = Self.areaName(ofImage: URL(fileURLWithPath: String(cString: image)).lastPathComponent)
            }
            images[key] = result
            return result
        }
        var spacingSum: Double = 0
        var spacingCount = 0
        for sample in 0..<count {
            if sample > 0 {
                // Spacing inside one stretch; a gap (dropped samples, a
                // stretch that was not kept) says nothing about the rate.
                let gap: Double = Double(times[sample] &- times[sample - 1]) / 1e6
                if gap > 0, gap < 50 {
                    spacingSum += gap
                    spacingCount += 1
                }
            }
            let depth = Int(depths[sample])
            let skip = 0
            guard depth > skip else { continue }
            let at: Double = Double(times[sample]) / 1e9
            let stallIndex: Int? = stalls.firstIndex { (window: (start: Double, end: Double)) -> Bool in at >= window.start && at <= window.end }
            var seen = Set<String>()
            var areasSeen = Set<String>()
            var hasMoments = false
            var callOut: String?
            var chain: [String] = []
            for index in skip..<depth {
                guard let address = frames[sample * maxDepth + index] else { continue }
                let symbol = name(address)
                if stallIndex != nil, chain.count < 4, namesFrameworkWork(symbol) {
                    let short: String = shortName(symbol)
                    if chain.last != short { chain.append(short) }
                }
                if index == skip { selfCounts[symbol, default: 0] += 1 }
                if seen.insert(symbol).inserted {
                    inclusive[symbol, default: 0] += 1
                }
                areasSeen.insert(area(address))
                if !hasMoments, symbol.contains("Moments."), !symbol.contains("$main") {
                    hasMoments = true
                    if index > skip, let callee = frames[sample * maxDepth + index - 1] {
                        callOut = String(name(callee).prefix(110)) + "  <-  " + String(symbol.prefix(110))
                    }
                }
            }
            guard let stallIndex else { continue }
            var tally: StallTally = stallTallies[stallIndex]
            tally.count += 1
            let topAddress: UnsafeMutableRawPointer? = frames[sample * maxDepth + skip]
            let topArea: String = topAddress.map { (address: UnsafeMutableRawPointer) -> String in area(address) } ?? "?"
            if let topAddress { tally.selfCounts[name(topAddress), default: 0] += 1 }
            tally.topAreas[topArea, default: 0] += 1
            for symbol in seen { tally.inclusive[symbol, default: 0] += 1 }
            for found in areasSeen { tally.areas[found, default: 0] += 1 }
            if let callOut { tally.callsOut[callOut, default: 0] += 1 }
            tally.frameworkChains[chain.isEmpty ? "(no named framework call)" : chain.joined(separator: "  <  "), default: 0] += 1
            if !hasMoments {
                tally.withoutMoments += 1
                tally.topAreasWithoutMoments[topArea, default: 0] += 1
                for found in areasSeen { tally.areasWithoutMoments[found, default: 0] += 1 }
            }
            stallTallies[stallIndex] = tally
        }
        var text = "main thread samples: \(count) (every \(Double(interval) / 1_000) ms"
        // The spacing the samples actually had, which shows a second thread
        // or a slow sampler at once.
        if spacingCount > 0 {
            text += String(format: "; measured %.1f ms", spacingSum / Double(spacingCount))
        }
        if keepThreshold > 0 {
            text += String(format: "; only stretches of %.0f ms or more kept", keepThreshold * 1000)
        }
        text += ")"
        if keepThreshold > 0 {
            if refusedKept > 0 {
                text += ", buffer full: \(refusedKept) samples of long stretches did not fit, later stalls are missing from this profile"
            }
        } else if fullAt > startedAt {
            text += String(format: ", buffer full after %.1f s: the rest of the phase is not in this profile", Double(fullAt - startedAt) / 1e9)
        }
        text += "\n"
        text += "inclusive (on the stack):\n"
        for (symbol, hits) in inclusive.sorted(by: { $0.value > $1.value }).prefix(top) {
            text += String(format: "  %5.1f%% %@\n", Double(hits) * 100 / Double(max(count, 1)), String(symbol.prefix(200)))
        }
        // The app's own frames, which the framework lines above hide.
        text += "inclusive, Moments code only:\n"
        for (symbol, hits) in inclusive.filter({ $0.key.contains("Moments.") && !$0.key.contains("$main") }).sorted(by: { $0.value > $1.value }).prefix(ownTop) {
            text += String(format: "  %5.1f%% %@\n", Double(hits) * 100 / Double(max(count, 1)), String(symbol.prefix(240)))
        }
        let byHits = { (left: (key: String, value: Int), right: (key: String, value: Int)) -> Bool in
            left.value != right.value ? left.value > right.value : left.key < right.key
        }
        for (index, stall) in stalls.enumerated() {
            let tally: StallTally = stallTallies[index]
            let milliseconds: Double = (stall.end - stall.start) * 1000
            let own = tally.inclusive.filter { (entry: (key: String, value: Int)) -> Bool in entry.key.contains("Moments.") && !entry.key.contains("$main") }
            let ranked = own.sorted(by: byHits)
            if index == 0 {
                text += String(format: "inside the worst stall (%.0f ms, %d samples), Moments code only:\n", milliseconds, tally.count)
                for (symbol, hits) in ranked.prefix(ownTop) {
                    text += String(format: "  %5.1f%% %@\n", Double(hits) * 100 / Double(max(tally.count, 1)), String(symbol.prefix(240)))
                }
            } else {
                text += String(format: "inside long stall #%d (%.0f ms, %d samples), Moments code only:\n", index + 1, milliseconds, tally.count)
                for (symbol, hits) in ranked.prefix(8) {
                    text += String(format: "  %5.1f%% %@\n", Double(hits) * 100 / Double(max(tally.count, 1)), String(symbol.prefix(240)))
                }
            }
            // A stall that began before sampling did, or after the buffer
            // filled, has no samples; one with only a few says little.
            if tally.count == 0 {
                text += "  (no samples: it began before sampling started or after the sample buffer filled)\n"
                continue
            } else if tally.count < 5 {
                text += "  (too few samples to rely on)\n"
            }
            text += "  areas on the stack: " + areaLine(tally.areas, of: tally.count) + "\n"
            text += "  top of stack by area: " + areaLine(tally.topAreas, of: tally.count) + "\n"
            text += String(format: "  samples without Moments code: %.0f%%", Double(tally.withoutMoments) * 100 / Double(tally.count))
            if tally.withoutMoments > 0 {
                text += "; there, on the stack: " + areaLine(tally.areasWithoutMoments, of: tally.withoutMoments)
                text += "; top of stack: " + areaLine(tally.topAreasWithoutMoments, of: tally.withoutMoments)
            }
            text += "\n"
            if index == 0 {
                text += "inside the worst stall, calls out of Moments code (callee  <-  innermost Moments frame):\n"
                for (symbol, hits) in tally.callsOut.sorted(by: byHits).prefix(20) {
                    text += String(format: "  %5.1f%% %@\n", Double(hits) * 100 / Double(tally.count), symbol)
                }
                text += "inside the worst stall, top of stack:\n"
                for (symbol, hits) in tally.selfCounts.sorted(by: byHits).prefix(selfTop) {
                    text += String(format: "  %5.1f%% %@\n", Double(hits) * 100 / Double(tally.count), String(symbol.prefix(200)))
                }
                // Mostly framework code: every frame under it, which says
                // what kind of work it was (the view graph, layout, drawing,
                // accessibility) and often for which view.
                if tally.withoutMoments * 2 >= tally.count {
                    // Down to frames on 3% of its samples, where the names of
                    // the views and modifiers being updated show.
                    text += "inside the worst stall, every frame on 3% of its samples or more (inclusive):\n"
                    let common = tally.inclusive.filter { (entry: (key: String, value: Int)) -> Bool in entry.value * 100 >= tally.count * 3 }
                    for (symbol, hits) in common.sorted(by: byHits).prefix(160) {
                        text += String(format: "  %5.1f%% %@\n", Double(hits) * 100 / Double(tally.count), String(symbol.prefix(220)))
                    }
                    text += "inside the worst stall, the innermost named framework calls (leaf first):\n"
                    for (chain, hits) in tally.frameworkChains.sorted(by: byHits).prefix(20) {
                        text += String(format: "  %5.1f%% %@\n", Double(hits) * 100 / Double(tally.count), chain)
                    }
                }
            } else {
                text += "  calls out of Moments code:\n"
                for (symbol, hits) in tally.callsOut.sorted(by: byHits).prefix(5) {
                    text += String(format: "  %5.1f%% %@\n", Double(hits) * 100 / Double(tally.count), symbol)
                }
            }
        }
        text += "self (top of stack):\n"
        for (symbol, hits) in selfCounts.sorted(by: { $0.value > $1.value }).prefix(selfTop) {
            text += String(format: "  %5.1f%% %@\n", Double(hits) * 100 / Double(max(count, 1)), String(symbol.prefix(200)))
        }
        return text
    }

    /// "SwiftUI 62%, SQLite 20%, ..." for the areas seen in `total` samples.
    private static func areaLine(_ counts: [String: Int], of total: Int) -> String {
        let ranked: [(key: String, value: Int)] = counts.sorted { (left: (key: String, value: Int), right: (key: String, value: Int)) -> Bool in
            left.value != right.value ? left.value > right.value : left.key < right.key
        }
        let parts: [String] = ranked.prefix(10).map { (entry: (key: String, value: Int)) -> String in
            String(format: "%@ %.0f%%", entry.key, Double(entry.value) * 100 / Double(max(total, 1)))
        }
        return parts.joined(separator: ", ")
    }

    /// The kind of work a library does, from its file name, so a stall's
    /// system frames read as "SwiftUI", "SQLite", "Core Animation" rather
    /// than as a list of symbols.
    static func areaName(ofImage image: String) -> String {
        if image.hasPrefix("Moments") { return "Moments" }
        switch image {
        case "SwiftUI", "SwiftUICore", "AttributeGraph":
            return "SwiftUI"
        case "AppKit", "UIFoundation":
            return "AppKit"
        case "QuartzCore", "CoreAnimation":
            return "Core Animation"
        case "CoreData", "SwiftData":
            return "SwiftData/Core Data"
        case "libsqlite3.dylib":
            return "SQLite"
        case "Foundation", "CoreFoundation":
            return "Foundation"
        case "libswiftCore.dylib":
            return "Swift runtime"
        case "libobjc.A.dylib":
            return "ObjC runtime"
        case "libsystem_malloc.dylib":
            return "malloc"
        case "libsystem_kernel.dylib", "libsystem_pthread.dylib", "libsystem_platform.dylib", "libdispatch.dylib", "libsystem_c.dylib":
            return "system"
        default:
            return image
        }
    }

    /// The main thread's stack, `samples` times, from another thread: for a
    /// main thread that stopped answering, where a profile report (which runs
    /// on the main thread) can never be written. Call off the main thread.
    static func stuckStacks(samples: Int = 4, gap: UInt32 = 500_000, top: Int = 70) -> String {
        guard mainPort != 0 else { return "main thread stack: unknown thread\n" }
        var text = ""
        var previous: [UInt] = []
        for index in 1...max(1, samples) {
            stuckDepth = 0
            if thread_suspend(mainPort) == KERN_SUCCESS {
                stuckDepth = walkPausedMainThread(into: stuckFrames, maxDepth: stuckMaxDepth)
                thread_resume(mainPort)
            }
            if stuckDepth == 0 {
                text += "main thread stack \(index): could not be read\n"
            } else {
                var addresses: [UInt] = (0..<Int(stuckDepth)).compactMap { stuckFrames[$0].map { UInt(bitPattern: $0) } }
                // The second entry is the link register, which is stale (in
                // the same function) when the top function already made a
                // call; list that function once.
                if addresses.count > 1,
                   let first = UnsafeMutableRawPointer(bitPattern: addresses[0]),
                   let second = UnsafeMutableRawPointer(bitPattern: addresses[1]),
                   symbolName(first) == symbolName(second) {
                    addresses.remove(at: 1)
                }
                if addresses == previous {
                    text += "main thread stack \(index): same as the one before\n"
                } else {
                    text += "main thread stack \(index) (\(addresses.count) frames):\n"
                    for address in addresses.prefix(top) {
                        text += "  " + String(symbolName(UnsafeMutableRawPointer(bitPattern: address)!).prefix(240)) + "\n"
                    }
                }
                previous = addresses
            }
            if index < samples { usleep(gap) }
        }
        return text
    }

    private static func symbolName(_ address: UnsafeMutableRawPointer) -> String {
        var info = Dl_info()
        if dladdr(address, &info) != 0, let symbol = info.dli_sname {
            return demangle(String(cString: symbol))
        }
        if dladdr(address, &info) != 0, let image = info.dli_fname {
            return "(\(URL(fileURLWithPath: String(cString: image)).lastPathComponent))"
        }
        return "?"
    }

    private typealias Demangle = @convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?
    private static let swiftDemangle: Demangle? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return nil }
        return unsafeBitCast(symbol, to: Demangle.self)
    }()

    private static func demangle(_ symbol: String) -> String {
        guard symbol.hasPrefix("$s") || symbol.hasPrefix("_$s"), let swiftDemangle else { return symbol }
        return symbol.withCString { pointer in
            guard let output = swiftDemangle(pointer, strlen(pointer), nil, nil, 0) else { return symbol }
            defer { free(output) }
            return String(cString: output)
        }
    }
}
#endif

#if DEBUG
/// UI tests, `-MomentsUITestStuckLog <file>`: from launch on, a background
/// thread asks the main thread to answer once a second. When it has not
/// answered for three seconds, the main thread's stack goes to the file (up
/// to three times), so a test whose UI queries time out can say where the
/// app was stuck. Without the argument, any UI-test launch
/// (`-MomentsUITesting`) writes to `/tmp/moments-stuck-auto-<pid>.log`, which
/// the UI-test workflow prints at the end, so a hang in any test leaves a
/// stack. The sharing lab's helper passes the argument too. Otherwise it
/// does nothing.
enum StuckWatchdog {
    private nonisolated(unsafe) static var started = false
    private nonisolated(unsafe) static var lastAnswer: UInt64 = 0

    /// Call on the main thread.
    static func startIfAsked() {
        let arguments = ProcessInfo.processInfo.arguments
        guard !started else { return }
        let path: String
        if let index = arguments.firstIndex(of: "-MomentsUITestStuckLog"), index + 1 < arguments.count {
            path = arguments[index + 1]
        } else if arguments.contains("-MomentsUITesting") {
            path = "/tmp/moments-stuck-auto-\(getpid()).log"
        } else {
            return
        }
        started = true
        let url = URL(fileURLWithPath: path)
        MainThreadSampler.prepareForStuckStacks()
        lastAnswer = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        Thread.detachNewThread {
            var written = 0
            var text = ""
            while written < 3 {
                DispatchQueue.main.async { StuckWatchdog.lastAnswer = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
                usleep(1_000_000)
                let now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let last: UInt64 = StuckWatchdog.lastAnswer
                guard now > last else { continue }
                let silent: Double = Double(now - last) / 1e9
                guard silent > 3 else { continue }
                written += 1
                text += String(format: "stuck %d: the main thread has not answered for %.1f s\n", written, silent)
                text += MainThreadSampler.stuckStacks()
                try? text.write(to: url, atomically: true, encoding: .utf8)
                usleep(4_000_000)
            }
        }
    }
}
/// DIAGNOSTIC (not for merging): a yes/no any thread can read.
final class DiagFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

/// DIAGNOSTIC (not for merging): `-MomentsDiagBusyLog <path>` writes, each
/// second, how long the main thread was busy and how often it woke, and
/// samples the main thread for 8 s the first two times a second is at least
/// half busy. `note` puts a line of the app's own in between.
@MainActor
enum BusyLog {
    private static var path: String?
    private static var observer: CFRunLoopObserver?
    private static var timer: Timer?
    private static var wokeAt: TimeInterval = 0
    private static var bucket: Int = -1
    private static var busy: TimeInterval = 0
    private static var wakes = 0
    private static var samplings = 0
    private static var sampling = false
    private static let began: TimeInterval = ProcessInfo.processInfo.systemUptime
    /// The file, for lines written from any thread.
    private nonisolated(unsafe) static var sharedPath: String?
    private nonisolated static let writeLock = NSLock()
    private nonisolated(unsafe) static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    static func startIfAsked() {
        let arguments: [String] = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-MomentsDiagBusyLog"), index + 1 < arguments.count else { return }
        path = arguments[index + 1]
        sharedPath = arguments[index + 1]
        write("busy log started")
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 1) { (_: CFRunLoopObserver?, activity: CFRunLoopActivity) in
            let now: TimeInterval = ProcessInfo.processInfo.systemUptime
            MainActor.assumeIsolated {
                if activity == .afterWaiting {
                    BusyLog.wokeAt = now
                } else if BusyLog.wokeAt > 0 {
                    BusyLog.roll(to: now)
                    BusyLog.busy += now - BusyLog.wokeAt
                    BusyLog.wakes += 1
                    BusyLog.wokeAt = 0
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        // A second with no wake-up still closes the one before.
        let timer = Timer(timeInterval: 1, repeats: true) { (_: Timer) in
            MainActor.assumeIsolated { BusyLog.roll(to: ProcessInfo.processInfo.systemUptime) }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    static func note(_ text: String) {
        guard path != nil else { return }
        write(text)
    }

    /// Whether the log is on, from any thread.
    nonisolated static var isOn: Bool { sharedPath != nil }

    /// `note` from any thread: written at once, even while the main thread
    /// is stuck.
    nonisolated static func noteAnywhere(_ text: String) {
        guard let sharedPath else { return }
        append(text, to: sharedPath)
    }

    /// Every thread's stack, `seconds` from now, unless `skip` says no by
    /// then. From a thread of its own, so a full Swift thread pool cannot
    /// hold it up.
    nonisolated static func dumpThreads(after seconds: Double, label: String, skip: @escaping @Sendable () -> Bool = { false }) {
        guard isOn else { return }
        Thread.detachNewThread {
            usleep(UInt32(seconds * 1_000_000))
            guard !skip() else { return }
            BusyLog.noteAnywhere("\(label); every thread:\n" + MainThreadSampler.allThreadStacks())
        }
    }

    private static func roll(to now: TimeInterval) {
        let current = Int(now - began)
        if bucket < 0 {
            bucket = current
            return
        }
        guard current != bucket else { return }
        let milliseconds: Double = busy * 1000
        write(String(format: "t=%lds busy %.0f ms, %ld wake-ups", bucket, milliseconds, wakes))
        if milliseconds >= 500, !sampling, samplings < 2 { beginSampling() }
        bucket = current
        busy = 0
        wakes = 0
    }

    private static func beginSampling() {
        sampling = true
        samplings += 1
        write("sampling the main thread for 8 s")
        MainThreadSampler.start(interval: 2_000, covering: 10)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            MainActor.assumeIsolated {
                let report: String = MainThreadSampler.stopAndReport(top: 40, ownTop: 40, selfTop: 20)
                BusyLog.write("main thread samples, 8 s:\n" + report)
                BusyLog.sampling = false
            }
        }
    }

    private static func write(_ text: String) {
        guard let path else { return }
        append(text, to: path)
    }

    private nonisolated static func append(_ text: String, to path: String) {
        writeLock.lock()
        defer { writeLock.unlock() }
        let line: String = clock.string(from: Date()) + " " + text + "\n"
        let data = Data(line.utf8)
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }
}
#endif
