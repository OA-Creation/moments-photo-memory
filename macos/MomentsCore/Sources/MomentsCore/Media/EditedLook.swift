import Foundation

/// A photo edited in Apple Photos after Moments made its small copy. A new
/// copy is owed until one of the edited picture was made, and the copies of
/// earlier looks are remembered: another device may bring one back.
public struct EditedLook: Codable, Equatable, Sendable {
    /// How often a returned earlier copy is replaced per edit: two Macs that
    /// take each other's copy for an earlier look must come to an end.
    public static let mostReturns = 3

    public let mediaID: String
    /// The photo's size in Photos after the edit; 0 when unknown.
    public private(set) var width: Int
    public private(set) var height: Int
    public private(set) var owed = true
    /// Checksums of the copies that showed another look.
    private var earlier: Set<String> = []
    private var returns = 0
    /// The edit gave the photo another shape, so the shape tells its pictures
    /// from the earlier ones.
    private var isNewShape = false
    /// A copy made while there was none, perhaps from before the edit.
    private var unsure: String?
    /// The copy the person's own zone got since the edit.
    public private(set) var inOwnZone: String?

    public init(mediaID: String, width: Int, height: Int) {
        self.mediaID = mediaID
        self.width = width
        self.height = height
    }

    /// - Parameter isNewShape: the copy made before has another shape.
    public mutating func edited(width: Int, height: Int, isNewShape: Bool) {
        self.isNewShape = isNewShape || (owed && self.isNewShape && Self.sameShape(self.width, self.height, width, height))
        self.width = width
        self.height = height
        owed = true
        returns = 0
    }

    /// Whether the copy with this checksum is to be made again.
    public func isOld(_ checksum: String) -> Bool {
        owed || (returns < Self.mostReturns && earlier.contains(checksum))
    }

    public func owesOwnZone(_ checksum: String) -> Bool { !isOld(checksum) && inOwnZone != checksum }
    public mutating func ownZoneHas(_ checksum: String) { inOwnZone = checksum }

    /// A copy just made, and the one it would replace. False when it may still
    /// be the picture from before the edit: then it is made again later. Only
    /// where there is no copy such a picture is taken, and a new one stays
    /// owed: it may fill a gap in iCloud, never replace a copy there.
    /// - Parameters:
    ///   - isCurrent: made from the picture Photos shows now. The small version
    ///     Photos keeps of a picture that is in iCloud may be out of date.
    ///   - differs: it shows something else than the copy it replaces; nil
    ///     when there is none.
    public mutating func takes(_ checksum: String, width: Int, height: Int, isCurrent: Bool, replacing old: String?, differs: Bool?) -> Bool {
        guard Self.sameShape(self.width, self.height, width, height) else { return false }
        guard isCurrent || isNewShape else {
            guard old == nil || old == unsure else { return false }
            unsure = checksum
            return true
        }
        if let old, old != checksum, differs == true { earlier.insert(old) }
        earlier.remove(checksum)
        if !owed { returns += 1 }
        owed = false
        unsure = nil
        return true
    }

    /// The same shape, up to the rounding of a smaller copy, or unknown.
    public static func sameShape(_ width: Int, _ height: Int, _ otherWidth: Int, _ otherHeight: Int) -> Bool {
        guard min(width, height, otherWidth, otherHeight) > 0 else { return true }
        let ratio = (Double(width) / Double(height)) / (Double(otherWidth) / Double(otherHeight))
        let rounding = 1.5 / Double(min(width, height, otherWidth, otherHeight))
        return abs(ratio - 1) <= max(0.01, rounding)
    }

    /// The side of the two square RGBA sketches `showsAnother` compares.
    public static let sketchSide = 256

    /// Whether two sketches show different pictures. Blocks are compared by
    /// their average: another size or compression of one picture stays below
    /// the limit, a covered or brightened part does not.
    public static func showsAnother(_ first: [UInt8], _ second: [UInt8]) -> Bool {
        let side = sketchSide, block = 4, limit = 16 * block * block
        guard first.count == side * side * 4, second.count == first.count else { return true }
        for top in stride(from: 0, to: side, by: block) {
            for left in stride(from: 0, to: side, by: block) {
                for channel in 0..<3 {
                    var sum = 0
                    for y in top..<(top + block) {
                        for x in left..<(left + block) {
                            let at = (y * side + x) * 4 + channel
                            sum += Int(first[at]) - Int(second[at])
                        }
                    }
                    if abs(sum) > limit { return true }
                }
            }
        }
        return false
    }
}
