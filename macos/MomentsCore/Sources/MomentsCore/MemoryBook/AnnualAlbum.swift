import Foundation

public enum AnnualAlbum {
    /// Only use an alternative name for the same place. A nearby town alone is
    /// not evidence that the photograph was taken there.
    public static func place(_ original: String?, alternative: String?) -> String? {
        let name = original?.trimmingCharacters(in: .whitespacesAndNewlines)
        let other = alternative?.trimmingCharacters(in: .whitespacesAndNewlines)
        func hasHan(_ text: String?) -> Bool {
            text?.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) } == true
        }
        if !hasHan(name), hasHan(other) { return other }
        return name?.isEmpty == false ? name : other
    }

    public static func caption(date: Date?, timeZone: TimeZone, placeName: String?, locale: Locale) -> String {
        let day = date.map { value in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            if locale.language.languageCode?.identifier == "zh" {
                return "\(calendar.component(.month, from: value)) 月 \(calendar.component(.day, from: value)) 日"
            }
            var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
            style.calendar = calendar
            style.timeZone = timeZone
            style.locale = locale
            return value.formatted(style)
        }
        return [day, placeName?.trimmingCharacters(in: .whitespacesAndNewlines)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

extension MemoryBookLayout {
    /// Annual sections are already filtered and ordered. Keep the chapter
    /// cover and front matter, then lay out whole photo pages in reading order.
    public static func annualPages(_ input: Input, metrics m: MemoryBookLayoutMetrics = .a4, measure: Measure) -> [MemoryBookPage] {
        var front = input
        front.document.days = []
        let width = m.usableContentWidth
        let gap = m.blockSpacing
        let height = m.contentHeight

        func fitted(_ text: MemoryBookText, limit: Double) -> MemoryBookText {
            guard measure(text, width) > limit else { return text }
            let value = text.string
            func shortened(_ count: Int) -> MemoryBookText {
                MemoryBookText([.plain(String(value.prefix(count)) + "…")], style: text.style)
            }
            var low = 0, high = value.count
            while low < high {
                let mid = (low + high + 1) / 2
                if measure(shortened(mid), width) <= limit { low = mid } else { high = mid - 1 }
            }
            return shortened(low)
        }

        // The complete place remains in the caption. Avoid repeating a
        // multi-line essay in the cover details or the month heading.
        func shortList(_ names: [String]) -> Bool {
            let label = MemoryBookText([.plain(names.joined(separator: " · "))], style: .coverDetail)
            return measure(label, width) <= height * 0.15
        }
        if !shortList(front.document.placeNames) { front.document.placeNames = [] }
        var result = pages(front, metrics: m, measure: measure)
        var planned: [Block] = []
        func append(_ block: Block) {
            if block.height == m.pageHeight {
                result.append(MemoryBookPage(pieces: block.pieces, footer: ("", ""), contentX: 0, contentWidth: m.pageWidth))
                return
            }
            let x = m.pageOriginX(forPageIndex: result.count)
            let y = m.margin + max(0, height - block.height) * 0.42
            let number = String(result.count + 1)
            let title = input.document.title
            result.append(MemoryBookPage(
                pieces: block.pieces.map { MemoryBookPiece(content: $0.content, frame: $0.frame.offsetBy(dx: x, dy: y)) },
                footer: result.count.isMultiple(of: 2) ? (title, number) : (number, title),
                contentX: x, contentWidth: width
            ))
        }

        func stack(_ blocks: [Block], spacing: Double) -> Block {
            var combined = Block(height: 0, pieces: [])
            for block in blocks where !block.pieces.isEmpty {
                if !combined.pieces.isEmpty { combined.height += spacing }
                for piece in block.pieces {
                    combined.pieces.append(MemoryBookPiece(content: piece.content, frame: piece.frame.offsetBy(dy: combined.height)))
                }
                combined.height += block.height
            }
            return combined
        }

        func portrait(_ photo: MemoryBookPhoto) -> Bool { aspect(photo.id, input) < 1 }

        func writing(_ photo: MemoryBookPhoto, width: Double) -> [Block] {
            var label = caption(photo, input)
            label.style = .albumCaption
            return [textBlock(label, x: 0, width: width, measure: measure)]
                + photoNotes(photo, input: input, metrics: m, width: width, measure: measure)
        }

        func row(_ photos: [MemoryBookPhoto], budget: Double, aligned: Bool = false) -> Block? {
            let ratios = photos.map { aspect($0.id, input) }
            let pair = photos.count == 2
            let available = width - (pair ? m.columnGap : 0)
            let widths = pair ? [available / 2, available / 2] : [width]
            var notes = photos.indices.map { stack(writing(photos[$0], width: widths[$0]), spacing: m.innerSpacing) }
            var noteHeight = (notes.map(\.height).max() ?? 0) + m.innerSpacing
            let ideal = available / ratios.reduce(0, +)
            var h = min(ideal, budget - noteHeight)
            var noteX = 0.0
            let smallest = min(ideal * 0.67, height * 0.30)
            if !pair, !aligned, h < ideal, h * ratios[0] >= width * 0.5 {
                // Wrap the words to the photo's own width. Taller words leave
                // a smaller photo, so repeat until the two agree.
                let column = (notes: notes[0], noteHeight: noteHeight, h: h)
                var passes = 0
                while true {
                    let noteWidth = h * ratios[0]
                    notes[0] = stack(writing(photos[0], width: noteWidth), spacing: m.innerSpacing)
                    noteX = (width - noteWidth) / 2
                    noteHeight = notes[0].height + m.innerSpacing
                    let next = min(h, budget - noteHeight)
                    if next == h { break }
                    h = next
                    passes += 1
                    guard h < smallest else { continue }
                    guard passes > 1 else { return nil }
                    // The words outgrew the photo: give them the column.
                    (notes[0], noteHeight, h) = column
                    noteX = 0
                    break
                }
            }
            guard h >= smallest else { return nil }
            var pieces: [MemoryBookPiece] = []
            for i in photos.indices {
                let w = pair || aligned ? widths[i] : min(width, h * ratios[i])
                let x = pair ? (i == 0 ? 0 : widths[0] + m.columnGap) : (width - w) / 2
                let frame = MemoryBookRect(x: x, y: 0, width: w, height: h)
                pieces.append(MemoryBookPiece(content: .photo(id: photos[i].id, fills: pair || aligned), frame: frame))
                for piece in notes[i].pieces {
                    pieces.append(MemoryBookPiece(content: piece.content, frame: piece.frame.offsetBy(dx: pair ? x : noteX, dy: h + m.innerSpacing)))
                }
            }
            return Block(height: h + noteHeight, pieces: pieces)
        }

        func group(_ photos: [MemoryBookPhoto], budget: Double) -> Block? {
            if photos.count == 1 { return row(photos, budget: budget) }
            let a = photos[0], b = photos[1]
            if photos.count == 2 {
                guard portrait(a) == portrait(b) else { return nil }
                if !portrait(a) {
                    // Reserve the actual writing in both rows before sharing
                    // the remaining picture area. Try columns if that fails.
                    let notes = photos.map { stack(writing($0, width: width), spacing: m.innerSpacing).height }
                    let topBudget = (budget - gap + notes[0] - notes[1]) / 2
                    if let top = row([a], budget: topBudget, aligned: true),
                       let bottom = row([b], budget: budget - gap - top.height, aligned: true) {
                        return stack([top, bottom], spacing: gap)
                    }
                }
                return row(photos, budget: budget)
            }
            guard !portrait(a), portrait(b) == portrait(photos[2]),
                  let top = row([a], budget: (budget - gap) * 0.59, aligned: true),
                  let bottom = row([b, photos[2]], budget: budget - gap - top.height) else { return nil }
            return stack([top, bottom], spacing: gap)
        }

        // A long memory may need pages of its own. Keep author runs and
        // comments in order, including when a single paragraph exceeds a page.
        func continued(_ photo: MemoryBookPhoto, heading: Block) {
            let ratio = aspect(photo.id, input)
            let h = min(height * 0.52, width / ratio, height - heading.height - gap)
            let w = h * ratio
            let frame = MemoryBookRect(x: (width - w) / 2, y: 0, width: w, height: h)
            let picture = Block(height: h, pieces: [MemoryBookPiece(content: .photo(id: photo.id, fills: false), frame: frame)])
            var page = stack([heading, picture], spacing: gap)
            for block in writing(photo, width: width) {
                guard let piece = block.pieces.first, case let .text(text) = piece.content else { continue }
                let box = piece.frame
                func line(_ runs: [MemoryBookRun]) -> Block {
                    textBlock(MemoryBookText(runs, style: text.style), x: box.x, width: box.width, measure: measure)
                }
                var pending = text.runs
                while !pending.isEmpty {
                    let whole = line(pending)
                    if page.height + gap + whole.height <= height {
                        page = stack([page, whole], spacing: gap)
                        break
                    }
                    if whole.height <= height {
                        planned.append(page)
                        page = whole
                        break
                    }
                    // Bisect at Character boundaries and retain the attribution
                    // on whichever side of the break contains the author's name.
                    let count = pending.reduce(0) { $0 + $1.string.count }
                    func split(at limit: Int) -> ([MemoryBookRun], [MemoryBookRun]) {
                        var left: [MemoryBookRun] = [], right: [MemoryBookRun] = []
                        var n = limit
                        for run in pending {
                            func part(_ s: Substring) -> MemoryBookRun {
                                switch run {
                                case .plain: return .plain(String(s))
                                case .bold: return .bold(String(s))
                                case let .author(_, own): return .author(String(s), isOwn: own)
                                }
                            }
                            if n > 0 { left.append(part(run.string.prefix(n))) }
                            if n < run.string.count { right.append(part(run.string.dropFirst(n))) }
                            n = max(0, n - run.string.count)
                        }
                        return (left, right)
                    }
                    var low = page.pieces.isEmpty ? 1 : 0, high = count
                    while low < high {
                        let mid = (low + high + 1) / 2
                        if line(split(at: mid).0).height + page.height + gap <= height { low = mid } else { high = mid - 1 }
                    }
                    let (prefix, suffix) = split(at: low)
                    if !prefix.isEmpty { page = stack([page, line(prefix)], spacing: gap) }
                    planned.append(page)
                    page = Block(height: 0, pieces: [])
                    pending = suffix
                }
            }
            if !page.pieces.isEmpty { planned.append(page) }
        }

        let sections = input.document.days.filter { !$0.photos.isEmpty }
        func headerFor(_ section: MemoryBookDay) -> Block {
            let month = section.id.hasPrefix("month-")
            let title = input.strings.heading(for: section)
            var header = Stack(x: 0, width: width, spacing: m.innerSpacing)
            let label = MemoryBookText([.plain(title)], style: month ? .coverTitle : .dayHeading)
            header.text(fitted(label, limit: height / 4), measure)
            if month {
                var seen = Set<String>()
                let places = section.photos.compactMap(\.placeName).filter { seen.insert($0).inserted }
                if !places.isEmpty, shortList(Array(places.prefix(5))) {
                    header.text(MemoryBookText([.plain(places.prefix(5).joined(separator: " · "))], style: .coverDetail), measure)
                }
            }
            return header.block()
        }

        // Pair only months whose photos AND writing fit together on one
        // page each. A mixed pair always needs separate singles.
        let headers = sections.map(headerFor)
        let light: [Block?] = sections.indices.map { i in
            let section = sections[i], header = headers[i]
            guard section.id.hasPrefix("month-"), section.photos.count <= 2,
                  let content = group(section.photos, budget: height - header.height - gap) else { return nil }
            return stack([header, content], spacing: gap)
        }
        func startsSpread(_ i: Int) -> Bool {
            i + 1 < light.count && light[i] != nil && light[i + 1] != nil
        }
        // The last front page may contain either a map and summary or just
        // the summary. Split at a block boundary to start on the next verso.
        if startsSpread(0), result.count.isMultiple(of: 2), let last = result.last, last.pieces.count > 1 {
            result.removeLast()
            let cut = input.includesRouteMap ? 1 : max(1, last.pieces.count / 2)
            for group in [last.pieces.prefix(cut), last.pieces.dropFirst(cut)] {
                guard let first = group.first, let end = group.last else { continue }
                append(Block(height: end.frame.maxY - first.frame.y, pieces: group.map {
                    MemoryBookPiece(content: $0.content, frame: $0.frame.offsetBy(dx: -last.contentX, dy: -first.frame.y))
                }))
            }
        }
        for (index, section) in sections.enumerated() {
            if let page = light[index] { append(page); continue }
            let month = section.id.hasPrefix("month-")
            let precedesPair = startsSpread(index + 1)
            let header = headers[index]
            planned.removeAll(keepingCapacity: true)
            var heading = header
            var photos = section.photos[...]
            let empty = Block(height: 0, pieces: [])
            // Verso opener faces a portrait on the recto. No text over the photograph.
            if month, section.photos.count > 2, !result.count.isMultiple(of: 2), let first = photos.first,
               (0.55...0.90).contains(aspect(first.id, input)) {
                let opener = stack([heading] + writing(first, width: width), spacing: gap)
                if opener.height <= height {
                    planned.append(opener)
                    let frame = MemoryBookRect(x: 0, y: 0, width: m.pageWidth, height: m.pageHeight)
                    planned.append(Block(height: m.pageHeight, pieces: [MemoryBookPiece(content: .photo(id: first.id, fills: true), frame: frame)]))
                    photos = photos.dropFirst()
                    heading = empty
                }
            }
            var previous = 0
            while let first = photos.first {
                let budget = height - (heading.pieces.isEmpty ? 0 : heading.height + gap)
                let sizes = (1...min(3, photos.count)).reversed()
                var placed = 0
                for size in sizes where size != previous || size == 1 {
                    // Four portraits after a bleed read as single, pair,
                    // single, keeping the paired template off adjacent pages.
                    if size == 2, photos.count == 4, photos.allSatisfy(portrait) { continue }
                    // Leave a left-hand page for the next two small months.
                    if precedesPair, size == photos.count, size > 1, !(result.count + planned.count).isMultiple(of: 2) { continue }
                    if let block = group(Array(photos.prefix(size)), budget: budget) {
                        planned.append(stack([heading, block], spacing: gap))
                        placed = size
                        break
                    }
                }
                if placed == 0 { continued(first, heading: heading); placed = 1 }
                heading = empty
                photos = photos.dropFirst(placed)
                previous = placed
            }
            // Alternating orientations can leave only singles. Change the
            // opener instead of inserting a blank or reordering the photos.
            if precedesPair, (result.count + planned.count).isMultiple(of: 2) {
                if planned.count >= 2, planned[1].height == m.pageHeight {
                    if let single = row([section.photos[0]], budget: height - header.height - gap) {
                        planned.replaceSubrange(0...1, with: [stack([header, single], spacing: gap)])
                    } else if section.photos.count == 5, planned.count == 5,
                              let left = group(Array(section.photos[1...2]), budget: height),
                              let right = group(Array(section.photos[3...4]), budget: height) {
                        // Keep a long opening story opposite the bleed. Two
                        // measured pairs leave the next verso for the spread.
                        planned.replaceSubrange(2..., with: [left, right])
                    } else {
                        // No compact alternative fits. Keep the caption facing
                        // the bleed and move the writing onto its own page.
                        let pieces = planned[0].pieces
                        let notes = pieces.dropFirst(min(header.pieces.count + 1, pieces.count - 1))
                        if let first = notes.first, let last = notes.last {
                            planned[0].pieces.removeLast(notes.count)
                            planned[0].height = planned[0].pieces.last?.frame.maxY ?? header.height
                            planned.insert(Block(height: last.frame.maxY - first.frame.y, pieces: notes.map {
                                MemoryBookPiece(content: $0.content, frame: $0.frame.offsetBy(dy: -first.frame.y))
                            }), at: 2)
                        }
                    }
                } else {
                    let dy = header.height + gap
                    planned[0].pieces.removeFirst(header.pieces.count)
                    planned[0].height -= dy
                    for i in planned[0].pieces.indices { planned[0].pieces[i].frame.y -= dy }
                    append(header)
                }
            }
            for page in planned { append(page) }
        }
        // Check every page, including the shared cover and front matter.
        // Only an intentional bleed may leave the column. Reflow an invalid
        // page in place so subsequent facing pages keep their parity.
        for index in result.indices {
            let page = result[index]
            if page.pieces.count == 1, case .photo(_, true) = page.pieces[0].content,
               page.pieces[0].frame == MemoryBookRect(x: 0, y: 0, width: m.pageWidth, height: m.pageHeight) { continue }
            let x = m.pageOriginX(forPageIndex: index)
            let bounds = MemoryBookRect(x: x, y: m.margin, width: width, height: height)
            guard page.pieces.contains(where: {
                !bounds.contains($0.frame) || $0.frame.width <= 0 || $0.frame.height <= 0
            }) else { continue }
            let slot = height / Double(page.pieces.count)
            let limit = slot - min(gap, slot / 4)
            result[index].pieces = page.pieces.enumerated().map { position, piece in
                let y = m.margin + Double(position) * slot
                var frame = MemoryBookRect(x: x, y: y, width: width, height: limit)
                if case let .text(text) = piece.content {
                    let label = fitted(text, limit: limit)
                    frame.height = min(limit, measure(label, width).rounded(.up))
                    return MemoryBookPiece(content: .text(label), frame: frame)
                }
                if case let .photo(id, false) = piece.content {
                    let ratio = aspect(id, input)
                    frame.height = min(limit, width / ratio)
                    frame.width = frame.height * ratio
                    frame.x += (width - frame.width) / 2
                }
                return MemoryBookPiece(content: piece.content, frame: frame)
            }
        }
        return result
    }
}
