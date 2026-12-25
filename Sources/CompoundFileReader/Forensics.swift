//
//  Forensics.swift
//  CompoundFileReader
//
//  What a compound file still holds about streams and storages that were deleted or changed: the bytes that no
//  stream or structure uses, and directory entries that are no longer in the directory tree.
//

import DataStream
import Foundation

/// Bytes in a compound file that no stream or structure uses. When a stream is deleted or made shorter, its
/// sectors are freed but not always cleared, so these bytes can hold parts of earlier streams. Make a list with
/// `CompoundFile.unusedBytes(includingZeros:)`.
public struct CompoundFileUnusedBytes: Hashable, Sendable {
    public enum Kind: Hashable, Sendable, CaseIterable {
        /// The bytes after the end of a stream in its last sector.
        case afterStreamEnd
        /// The bytes after the end of a stream in its last mini sector.
        case afterMiniStreamEnd
        /// Sectors that the FAT marks as free.
        case freeSectors
        /// Sectors that the FAT marks as in use, but that no stream or structure reaches.
        case orphanedSectors
        /// Mini sectors that the Mini FAT marks as free, or that it doesn't cover.
        case freeMiniSectors
        /// Mini sectors that the Mini FAT marks as in use, but that no stream reaches.
        case orphanedMiniSectors
        /// In a version 4 file, the bytes of the first sector after the 512-byte header.
        case afterHeader
    }

    public let kind: Kind
    /// For `afterStreamEnd` and `afterMiniStreamEnd`, the stream's directory entry.
    public let entryID: UInt32?
    /// The first sector, or mini sector for the mini kinds. Nil for `afterHeader`.
    public let firstSector: UInt32?
    /// How many neighbouring sectors (or mini sectors) of the same kind the range covers.
    public let sectorCount: Int
    /// Where the bytes are in the file.
    public let fileRange: Range<UInt64>
    /// The bytes, as stored.
    public let bytes: Data

    /// How many of the bytes aren't zero.
    public var nonZeroCount: Int {
        return bytes.reduce(0) { $0 + ($1 == 0 ? 0 : 1) }
    }

    /// The text in the bytes. See `TextRun.runs(in:minimumLength:)`.
    public func text(minimumLength: Int = 4) -> [TextRun] {
        return TextRun.runs(in: bytes, minimumLength: minimumLength)
    }
}

/// A directory entry that isn't in the directory tree but still describes a stream or storage. Make a list with
/// `CompoundFile.formerEntries()`.
public struct CompoundFileFormerEntry: Sendable {
    public enum State: Hashable, Sendable {
        /// The entry is marked unallocated, but its name, start sector or size are still set. Deleting a stream
        /// or storage leaves its entry like this in some writers.
        case unallocated
        /// The entry is a valid stream or storage, but no storage's tree of children leads to it.
        case unreachable
    }

    public let entryID: UInt32
    public let entry: CompoundFileDirectoryEntry
    public let state: State

    /// Whether the entry describes stream data: a stream, or an unallocated entry with a size.
    public var mayHaveData: Bool {
        return entry.streamSize > 0 && entry.objectType != .storageObject && entry.objectType != .rootStorageObject
    }
}

/// The data a former directory entry points to, as far as it can still be read. Make one with
/// `CompoundFile.recoverData(of:)`.
public struct CompoundFileRecoveredData: Hashable, Sendable {
    public enum Method: Hashable, Sendable {
        /// Read by following the entry's chain in the FAT or Mini FAT, which is still intact.
        case chain
        /// The chain is gone, so the sectors after the start sector were read in order. A stream written in
        /// one go usually has its sectors in order, but this can't be checked.
        case consecutiveSectors
    }

    public let method: Method
    /// Whether the data was read from mini sectors.
    public let mini: Bool
    /// The sectors (or mini sectors) read, in order.
    public let sectors: [UInt32]
    /// The sectors read that a stream or structure in the directory tree now uses. Their bytes were probably
    /// written over, so the data there isn't the former entry's.
    public let sectorsInUse: [UInt32]
    /// The bytes read, up to the entry's size. Shorter than the size if the file or mini stream ended first.
    public let data: Data
}

extension CompoundFile {
    /// The bytes in the file that no stream or structure uses: the end of each stream's last sector or mini
    /// sector, free and orphaned sectors and mini sectors, and the rest of the header's sector in a version 4
    /// file. Neighbouring free or orphaned sectors are given as one range. Ranges whose bytes are all zero are
    /// left out unless `includingZeros` is true.
    public func unusedBytes(includingZeros: Bool = false) -> [CompoundFileUnusedBytes] {
        let usage = sectorUsage()
        var result = [CompoundFileUnusedBytes]()

        func add(_ kind: CompoundFileUnusedBytes.Kind, entryID: UInt32?, firstSector: UInt32?, sectorCount: Int, fileOffset: Int, count: Int) {
            guard count > 0, fileOffset < fileData.count else {
                return
            }
            let bytes = fileData.subdata(in: fileOffset ..< min(fileOffset + count, fileData.count))
            guard includingZeros || bytes.contains(where: { $0 != 0 }) else {
                return
            }
            result.append(CompoundFileUnusedBytes(kind: kind, entryID: entryID, firstSector: firstSector, sectorCount: sectorCount,
                                                  fileRange: UInt64(fileOffset) ..< UInt64(fileOffset + bytes.count), bytes: bytes))
        }

        if sectorSize > 512 {
            add(.afterHeader, entryID: nil, firstSector: nil, sectorCount: 0, fileOffset: 512, count: sectorSize - 512)
        }

        // The end of each stream's last unit.
        for tail in usage.tails {
            let unit = tail.mini ? miniSectorSize : sectorSize
            let used = Int(tail.size % UInt64(unit))
            let offset = tail.mini ? miniSectorOffset(tail.lastSector) : (Int(tail.lastSector) + 1) * sectorSize
            add(tail.mini ? .afterMiniStreamEnd : .afterStreamEnd, entryID: tail.entryID, firstSector: tail.lastSector,
                sectorCount: 1, fileOffset: offset + used, count: unit - used)
        }

        // Free and orphaned sectors, with neighbours of one kind together.
        withFAT { fat in
            var start: UInt32?
            var startKind = CompoundFileUnusedBytes.Kind.freeSectors
            var count = 0
            func finish() {
                if let first = start {
                    add(startKind, entryID: nil, firstSector: first, sectorCount: count,
                        fileOffset: (Int(first) + 1) * sectorSize, count: count * sectorSize)
                }
                start = nil
                count = 0
            }
            for sector in 0 ..< sectorCount {
                let kind: CompoundFileUnusedBytes.Kind?
                if usage.sectors[sector] {
                    kind = nil
                } else {
                    kind = fat.entry(UInt32(sector)) == CompoundFileSector.FREESECT ? .freeSectors : .orphanedSectors
                }
                if kind != startKind || kind == nil {
                    finish()
                }
                if let kind {
                    if start == nil {
                        start = UInt32(sector)
                        startKind = kind
                    }
                    count += 1
                }
            }
            finish()
        }

        // Free and orphaned mini sectors. Neighbours are together only where they are neighbours in the file.
        withMiniFAT { miniFAT in
            var start: UInt32?
            var startKind = CompoundFileUnusedBytes.Kind.freeMiniSectors
            var count = 0
            func finish() {
                if let first = start {
                    add(startKind, entryID: nil, firstSector: first, sectorCount: count,
                        fileOffset: miniSectorOffset(first), count: count * miniSectorSize)
                }
                start = nil
                count = 0
            }
            for miniSector in 0 ..< miniSectorCapacity {
                let kind: CompoundFileUnusedBytes.Kind?
                if usage.miniSectors[miniSector] {
                    kind = nil
                } else {
                    let value = miniSector < miniFAT.count ? miniFAT.entry(UInt32(miniSector)) : CompoundFileSector.FREESECT
                    kind = value == CompoundFileSector.FREESECT ? .freeMiniSectors : .orphanedMiniSectors
                }
                let continues = start.map { miniSectorOffset($0) + count * miniSectorSize == miniSectorOffset(UInt32(miniSector)) } ?? false
                if kind != startKind || kind == nil || !continues {
                    finish()
                }
                if let kind {
                    if start == nil {
                        start = UInt32(miniSector)
                        startKind = kind
                    }
                    count += 1
                }
            }
            finish()
        }

        return result.sorted { $0.fileRange.lowerBound < $1.fileRange.lowerBound }
    }

    /// The directory entries that aren't in the directory tree but still describe a stream or storage: entries
    /// marked unallocated whose name, start sector or size are set, and valid entries that no storage leads to.
    public func formerEntries() -> [CompoundFileFormerEntry] {
        let reachable = reachableEntries()
        var result = [CompoundFileFormerEntry]()
        for id in 1 ..< UInt32(directoryEntryCount) where !reachable[Int(id)] {
            guard let entry = try? directoryEntry(id) else {
                continue
            }
            switch entry.objectType {
            case .storageObject, .streamObject:
                result.append(CompoundFileFormerEntry(entryID: id, entry: entry, state: .unreachable))
            case .unknownOrUnallocated, nil:
                let hasName = entry.rawName.contains { $0 != 0 }
                let start = entry.startSectorLocation
                let hasStart = start != 0 && start <= CompoundFileSector.MAXREGSECT
                if hasName || hasStart || entry.streamSize > 0 {
                    result.append(CompoundFileFormerEntry(entryID: id, entry: entry, state: .unallocated))
                }
            case .rootStorageObject:
                continue
            }
        }
        return result
    }

    /// The data that `former` points to, as far as it can still be read, or nil if it has no size, or its start
    /// sector isn't in the file or mini stream. The entry's chain in the FAT or Mini FAT is followed if it is
    /// still intact. Otherwise the sectors from its start sector are read in order.
    public func recoverData(of former: CompoundFileFormerEntry) -> CompoundFileRecoveredData? {
        guard former.mayHaveData else {
            return nil
        }
        let size = former.entry.streamSize
        let start = former.entry.startSectorLocation
        let mini = size < UInt64(miniStreamCutoffSize)
        let unit = mini ? miniSectorSize : sectorSize
        let units = unitCount(size: size, unit: unit)
        let limit = mini ? miniSectorCapacity : sectorCount
        guard start <= CompoundFileSector.MAXREGSECT, clampedInt(start) < limit else {
            return nil
        }

        var sectors = [UInt32]()
        var method = CompoundFileRecoveredData.Method.chain
        let followed: Bool = withChains { chains in
            do {
                try chains.walk(start: start, mini: mini, units: units, streamSize: size) { _, sector in
                    sectors.append(sector)
                }
                return true
            } catch {
                return false
            }
        }
        if !followed {
            method = .consecutiveSectors
            let end = Int(start) + min(units, limit - Int(start))
            sectors = (Int(start) ..< end).map { UInt32($0) }
        }

        let usage = sectorUsage()
        let inUse = sectors.filter { mini ? usage.miniSectors[Int($0)] : usage.sectors[Int($0)] }
        var data = Data()
        data.reserveCapacity(Int(min(size, UInt64(sectors.count * unit))))
        // A sector past the end of the file isn't read: the data stops where the file does.
        for sector in sectors {
            let offset = mini ? miniSectorOffset(sector) : (Int(sector) + 1) * sectorSize
            let wanted = Int(min(UInt64(unit), size - UInt64(data.count)))
            let inFile = max(0, min(wanted, fileData.count - offset))
            data.append(copy(fileOffset: offset, count: inFile))
            if inFile < wanted {
                break
            }
        }
        return CompoundFileRecoveredData(method: method, mini: mini, sectors: sectors, sectorsInUse: inUse, data: data)
    }

    // MARK: - Sector usage

    /// The end of a stream in the directory tree: its last sector or mini sector and its size.
    struct StreamTail {
        let entryID: UInt32
        let mini: Bool
        let lastSector: UInt32
        let size: UInt64
    }

    /// Which sectors and mini sectors the file's structures and the streams in its directory tree use, and the
    /// last sector of each stream whose size doesn't fill it.
    struct SectorUsage {
        var sectors: BitSet
        var miniSectors: BitSet
        var tails: [StreamTail]
    }

    /// Marks `sector` as used in `used`, and in `shared` if it was already used.
    private static func claim(_ sector: UInt32, in used: inout BitSet, shared: inout BitSet) {
        if !used.insert(Int(sector)) {
            _ = shared.insert(Int(sector))
        }
    }

    func sectorUsage() -> SectorUsage {
        let reachable = reachableEntries()
        return withChains { chains in
            var usage = SectorUsage(sectors: BitSet(count: sectorCount), miniSectors: BitSet(count: miniSectorCapacity), tails: [])
            // Sectors in more than one chain or structure. In a damaged file, the end of a stream's last sector
            // can be another stream's data, so it isn't unused.
            var sharedSectors = BitSet(count: sectorCount)
            var sharedMiniSectors = BitSet(count: miniSectorCapacity)
            for sector in fatSectorLocations + difatSectorLocations + directorySectorLocations + miniFATSectorLocations + miniStreamSectorLocations
            where clampedInt(sector) < sectorCount {
                CompoundFile.claim(sector, in: &usage.sectors, shared: &sharedSectors)
            }
            let directory = chains.directory
            for index in 1 ..< directory.count where reachable[index] {
                let id = UInt32(index)
                let size = directory.streamSize(id)
                guard directory.isStream(id), size > 0 else {
                    continue
                }
                let mini = directory.usesMiniStream(id, cutoff: miniStreamCutoffSize)
                let unit = UInt64(mini ? miniSectorSize : sectorSize)
                var last: UInt32?
                // A broken chain still claims the sectors before the break.
                try? chains.walk(start: directory.startSector(id), mini: mini, units: unitCount(size: size, unit: Int(unit)), streamSize: size) { _, sector in
                    if mini {
                        CompoundFile.claim(sector, in: &usage.miniSectors, shared: &sharedMiniSectors)
                    } else {
                        CompoundFile.claim(sector, in: &usage.sectors, shared: &sharedSectors)
                    }
                    last = sector
                }
                if let last, size % unit != 0 {
                    usage.tails.append(StreamTail(entryID: id, mini: mini, lastSector: last, size: size))
                }
            }
            usage.tails.removeAll { tail in
                tail.mini ? sharedMiniSectors[Int(tail.lastSector)] : sharedSectors[Int(tail.lastSector)]
            }
            return usage
        }
    }

    /// Which directory entries the directory tree reaches from the root.
    func reachableEntries() -> BitSet {
        return withDirectory { directory in
            var reachable = BitSet(count: directory.count)
            reachable[0] = true
            var queue: [UInt32] = [0]
            while let storageID = queue.popLast() {
                for id in CompoundFile.childIDs(of: storageID, in: directory) where reachable.insert(Int(id)) {
                    if directory.isStorage(id) {
                        queue.append(id)
                    }
                }
            }
            return reachable
        }
    }
}
