//
//  Views.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

/// `value` as an `Int`, or `Int.max` if it doesn't fit (only possible where `Int` is 32 bits). Sector numbers
/// and entry IDs read from a file are converted with this before they are range-checked, so that a huge value
/// fails the check instead of trapping.
@inline(__always)
internal func clampedInt(_ value: UInt32) -> Int {
    return Int(exactly: value) ?? Int.max
}

/// How many units of `unit` bytes hold `size` bytes. A damaged version 4 file can give any 64-bit size, so this
/// doesn't add to `size`, which could overflow.
internal func unitCount(size: UInt64, unit: Int) -> Int {
    let (quotient, remainder) = size.quotientAndRemainder(dividingBy: UInt64(unit))
    return Int(clamping: quotient + (remainder == 0 ? 0 : 1))
}

// Read-only views of a compound file's structures, straight over the file's bytes. None of them copies
// or allocates: they are created for the length of one operation inside `Data.withUnsafeBytes`.

/// The file's bytes, addressed by sector. Bytes past the end of the file read as zero, as if the last
/// sector were padded.
internal struct FileBytes {
    let bytes: UnsafeRawBufferPointer
    let sectorShift: Int
    let sectorCount: Int
    let isVersion3: Bool

    init(bytes: UnsafeRawBufferPointer, sectorSize: Int, sectorCount: Int, majorVersion: UInt16) {
        self.bytes = bytes
        self.sectorShift = sectorSize.trailingZeroBitCount
        self.sectorCount = sectorCount
        self.isVersion3 = majorVersion == 3
    }

    var sectorSize: Int { 1 << sectorShift }

    /// Whether `sector` is a regular sector number that is in the file.
    @inline(__always)
    func isSector(_ sector: UInt32) -> Bool {
        return sector <= CompoundFileSector.MAXREGSECT && clampedInt(sector) < sectorCount
    }

    @inline(__always)
    func sectorOffset(_ sector: UInt32) -> Int {
        return (Int(sector) + 1) << sectorShift
    }

    @inline(__always)
    func uint8(at offset: Int) -> UInt8 {
        return offset >= 0 && offset < bytes.count ? bytes[offset] : 0
    }

    @inline(__always)
    func uint16(at offset: Int) -> UInt16 {
        if offset >= 0 && offset + 2 <= bytes.count {
            return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
        }
        return UInt16(uint8(at: offset)) | UInt16(uint8(at: offset + 1)) << 8
    }

    @inline(__always)
    func uint32(at offset: Int) -> UInt32 {
        if offset >= 0 && offset + 4 <= bytes.count {
#if compiler(>=5.7)
            return UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
#else
            return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 |
                UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
#endif
        }
        return UInt32(uint16(at: offset)) | UInt32(uint16(at: offset + 2)) << 16
    }

    @inline(__always)
    func uint64(at offset: Int) -> UInt64 {
        return UInt64(uint32(at: offset)) | UInt64(uint32(at: offset + 4)) << 32
    }
}

/// A table of next-sector pointers: the FAT or the Mini FAT.
internal protocol SectorTable {
    /// The number of sectors chains in this table can use.
    var limit: Int { get }

    /// The next sector after `sector`, or a special value. FREESECT for sectors the table doesn't cover.
    func entry(_ sector: UInt32) -> UInt32
}

/// [MS-CFB] 2.3 The FAT, read from its sectors in place.
internal struct FATView: SectorTable {
    let file: FileBytes
    let locations: [UInt32]

    var limit: Int { file.sectorCount }

    @inline(__always)
    func entry(_ sector: UInt32) -> UInt32 {
        let entriesShift = file.sectorShift - 2
        let index = clampedInt(sector) >> entriesShift
        guard index < locations.count else {
            return CompoundFileSector.FREESECT
        }
        let location = locations[index]
        guard file.isSector(location) else {
            return CompoundFileSector.FREESECT
        }
        return file.uint32(at: file.sectorOffset(location) + (Int(sector) & ((1 << entriesShift) - 1)) << 2)
    }
}

/// [MS-CFB] 2.4 The Mini FAT, read from its sectors in place. Covers only the mini sectors that the mini
/// stream's sectors can hold.
internal struct MiniFATView: SectorTable {
    let file: FileBytes
    let locations: [UInt32]
    let capacity: Int

    var limit: Int { capacity }

    /// The number of Mini FAT entries that describe mini sectors in the mini stream.
    var count: Int { min(capacity, locations.count << (file.sectorShift - 2)) }

    @inline(__always)
    func entry(_ miniSector: UInt32) -> UInt32 {
        guard clampedInt(miniSector) < capacity else {
            return CompoundFileSector.FREESECT
        }
        let entriesShift = file.sectorShift - 2
        let index = Int(miniSector) >> entriesShift
        guard index < locations.count else {
            return CompoundFileSector.FREESECT
        }
        return file.uint32(at: file.sectorOffset(locations[index]) + (Int(miniSector) & ((1 << entriesShift) - 1)) << 2)
    }
}

/// [MS-CFB] 2.6 The directory, read from its sectors in place.
internal struct DirectoryView {
    let file: FileBytes
    let sectors: [UInt32]

    private var entriesShift: Int { file.sectorShift - 7 }

    /// The number of entries in the directory sectors, including unallocated ones.
    var count: Int { sectors.count << entriesShift }

    @inline(__always)
    func contains(_ id: UInt32) -> Bool {
        return clampedInt(id) < count
    }

    @inline(__always)
    private func offset(_ id: UInt32) -> Int {
        let index = Int(id)
        return file.sectorOffset(sectors[index >> entriesShift]) + (index & ((1 << entriesShift) - 1)) << 7
    }

    func nameLength(_ id: UInt32) -> UInt16 { file.uint16(at: offset(id) + 64) }
    func objectType(_ id: UInt32) -> UInt8 { file.uint8(at: offset(id) + 66) }
    func leftSibling(_ id: UInt32) -> UInt32 { file.uint32(at: offset(id) + 68) }
    func rightSibling(_ id: UInt32) -> UInt32 { file.uint32(at: offset(id) + 72) }
    func child(_ id: UInt32) -> UInt32 { file.uint32(at: offset(id) + 76) }
    func startSector(_ id: UInt32) -> UInt32 { file.uint32(at: offset(id) + 116) }

    /// The stream size, with the high 32 bits ignored in a version 3 file, as [MS-CFB] requires.
    func streamSize(_ id: UInt32) -> UInt64 {
        let raw = file.uint64(at: offset(id) + 120)
        return file.isVersion3 ? raw & 0xFFFFFFFF : raw
    }

    func isStream(_ id: UInt32) -> Bool {
        return objectType(id) == CompoundFileObjectType.streamObject.rawValue
    }

    func isStorage(_ id: UInt32) -> Bool {
        return objectType(id) == CompoundFileObjectType.storageObject.rawValue
    }

    func usesMiniStream(_ id: UInt32, cutoff: UInt32) -> Bool {
        return isStream(id) && streamSize(id) < UInt64(cutoff)
    }

    /// Why entry `id` is not a valid entry, or nil if it is.
    func validationError(_ id: UInt32) -> CompoundFileError? {
        let type = objectType(id)
        guard let objectType = CompoundFileObjectType(rawValue: type), objectType != .unknownOrUnallocated else {
            return .invalidEntryObjectType(objectType: type)
        }
        let nameLength = nameLength(id)
        if nameLength % 2 != 0 || nameLength > 64 {
            return .invalidEntryNameLength(entryNameLength: nameLength)
        }
        return nil
    }

    /// Whether entry `id` can be a child in the directory tree: a valid storage or stream.
    func isValidChild(_ id: UInt32) -> Bool {
        let type = objectType(id)
        guard type == CompoundFileObjectType.storageObject.rawValue || type == CompoundFileObjectType.streamObject.rawValue else {
            return false
        }
        let nameLength = nameLength(id)
        return nameLength % 2 == 0 && nameLength <= 64
    }

    /// Whether unallocated entry `id` holds nothing left over from an earlier entry: no name, CLSID, state
    /// bits, times, start sector or size. [MS-CFB] 2.6.3 says a free entry is all zeroes apart from NOSTREAM
    /// sibling and child IDs, but writers commonly leave the color flag black, the IDs zero and the start
    /// sector ENDOFCHAIN, so those are allowed.
    func isEmptyUnallocated(_ id: UInt32) -> Bool {
        let base = offset(id)
        for position in stride(from: 0, to: 64, by: 4) where file.uint32(at: base + position) != 0 {
            return false
        }
        guard nameLength(id) == 0 else {
            return false
        }
        for position in stride(from: 80, to: 116, by: 4) where file.uint32(at: base + position) != 0 {
            return false
        }
        let start = startSector(id)
        return (start == 0 || start == CompoundFileSector.ENDOFCHAIN || start == CompoundFileSector.FREESECT) &&
            file.uint64(at: base + 120) == 0
    }

    /// The number of UTF-16 code units in entry `id`'s name: from its name length if that is valid,
    /// otherwise up to the first NUL.
    func nameUnitCount(_ id: UInt32) -> Int {
        let nameLength = Int(nameLength(id))
        if nameLength % 2 == 0 && nameLength <= 64 {
            return max(0, nameLength / 2 - 1)
        }
        let base = offset(id)
        var count = 0
        while count < 32 && file.uint16(at: base + count * 2) != 0 {
            count += 1
        }
        return count
    }

    @inline(__always)
    func nameUnit(_ id: UInt32, _ index: Int) -> UInt16 {
        return file.uint16(at: offset(id) + index * 2)
    }

    func name(_ id: UInt32) -> String {
        let base = offset(id)
        let count = nameUnitCount(id)
#if compiler(>=5.6)
        // Most names are ASCII, which is much faster to make a string from as UTF-8.
        let ascii: String? = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 32) { characters in
            for i in 0..<count {
                let unit = file.uint16(at: base + i * 2)
                guard unit < 0x80 else {
                    return nil
                }
                characters[i] = UInt8(truncatingIfNeeded: unit)
            }
            return String(decoding: UnsafeBufferPointer(rebasing: characters[0..<count]), as: UTF8.self)
        }
        if let ascii = ascii {
            return ascii
        }
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 32) { units in
            for i in 0..<count {
                units[i] = file.uint16(at: base + i * 2)
            }
            return String(decoding: UnsafeBufferPointer(rebasing: units[0..<count]), as: UTF16.self)
        }
#else
        return String(decoding: (0..<count).lazy.map { self.file.uint16(at: base + $0 * 2) }, as: UTF16.self)
#endif
    }

    /// Compares `query` with entry `id`'s name in the directory's order ([MS-CFB] 2.6.4): shorter names
    /// first, then code unit by code unit, ignoring case. `exact` says whether the names are identical.
    func compareName(_ query: UnsafeBufferPointer<UInt16>, with id: UInt32) -> (order: Int, exact: Bool) {
        let count = nameUnitCount(id)
        if query.count != count {
            return (query.count < count ? -1 : 1, false)
        }
        let base = offset(id)
        var order = 0
        var exact = true
        var index = 0
        while index < count {
            let unit = query[index]
            let other = file.uint16(at: base + index * 2)
            if unit != other {
                exact = false
                let a = DirectoryView.uppercase(unit), b = DirectoryView.uppercase(other)
                if a != b {
                    order = a < b ? -1 : 1
                    break
                }
            }
            index += 1
        }
        return (order, exact)
    }

    /// A simple uppercase mapping for comparing names: ASCII and Latin-1 letters. Names whose order depends
    /// on other characters are still found, because lookups fall back to a full scan of the children.
    @inline(__always)
    static func uppercase(_ unit: UInt16) -> UInt16 {
        switch unit {
        case 0x61...0x7A, 0xE0...0xF6, 0xF8...0xFE:
            return unit - 0x20
        default:
            return unit
        }
    }

    /// Entry `id` with every field, or nil if there is no such entry.
    func entry(_ id: UInt32) -> CompoundFileDirectoryEntry? {
        guard contains(id) else {
            return nil
        }
        let start = offset(id)
        let size = Int(CompoundFileDirectoryEntry.size)
        if start + size <= file.bytes.count {
            return CompoundFileDirectoryEntry(id: id, bytes: UnsafeRawBufferPointer(rebasing: file.bytes[start..<(start + size)]),
                                              majorVersion: file.isVersion3 ? 3 : 4)
        }
        // The file ends part way through this entry: the rest reads as zeroes.
        let bytes = (0..<size).map { file.uint8(at: start + $0) }
        return bytes.withUnsafeBytes {
            CompoundFileDirectoryEntry(id: id, bytes: $0, majorVersion: file.isVersion3 ? 3 : 4)
        }
    }
}

/// Everything needed to follow a stream's sectors.
internal struct ChainView {
    let file: FileBytes
    let fat: FATView
    let miniFAT: MiniFATView
    let directory: DirectoryView
    let miniStreamSectors: [UInt32]

    @inline(__always)
    func miniSectorOffset(_ miniSector: UInt32) -> Int {
        let position = Int(miniSector) << 6
        return file.sectorOffset(miniStreamSectors[position >> file.sectorShift]) + position & (file.sectorSize - 1)
    }

    /// Follows the chain from `start` in the FAT (or the Mini FAT, if `mini`), calling `body` with each
    /// sector's index in the chain and its number. Stops after `units` sectors, or at ENDOFCHAIN if `units`
    /// is nil. Throws if, before then, the chain leaves the file, ends early, or repeats a sector.
    func walk(start: UInt32, mini: Bool, units: Int?, streamSize: UInt64 = 0, _ body: (Int, UInt32) throws -> Void) throws {
        if mini {
            try ChainView.walk(table: miniFAT, unitSize: 64, start: start, units: units, streamSize: streamSize, body)
        } else {
            try ChainView.walk(table: fat, unitSize: file.sectorSize, start: start, units: units, streamSize: streamSize, body)
        }
    }

    private static func walk<Table: SectorTable>(table: Table, unitSize: Int, start: UInt32, units: Int?, streamSize: UInt64,
                                                 _ body: (Int, UInt32) throws -> Void) throws {
        let limit = table.limit
        let stop = units ?? Int.max
        var sector = start
        var previous = start
        var index = 0
        // Chains are almost always in increasing order, and such a chain can't repeat a sector. Only a
        // chain that goes back on itself needs checking for a repeat, which is done once, in place.
        var highest = -1
        var checkedForRepeats = false
        while index < stop {
            if sector == CompoundFileSector.ENDOFCHAIN {
                if units == nil {
                    return
                }
                throw CompoundFileError.chainTooShort(streamSize: streamSize, available: UInt64(index) * UInt64(unitSize))
            }
            guard sector <= CompoundFileSector.MAXREGSECT else {
                throw CompoundFileError.unexpectedSectorValue(sector: previous, value: sector)
            }
            guard clampedInt(sector) < limit else {
                throw CompoundFileError.sectorOutOfRange(sector: sector)
            }
            if Int(sector) > highest {
                highest = Int(sector)
            } else if !checkedForRepeats {
                checkedForRepeats = true
                // A chain of distinct sectors can't be longer than the table, so a longer one repeats.
                if let repeated = CompoundFile.firstRepeat(start: start, limit: min(stop, limit + 1),
                                                           isNode: { $0 <= CompoundFileSector.MAXREGSECT && clampedInt($0) < limit },
                                                           next: table.entry) {
                    throw CompoundFileError.cycleInChain(sector: repeated.sector)
                }
            }

            try body(index, sector)

            previous = sector
            sector = table.entry(sector)
            index += 1
        }
    }
}
